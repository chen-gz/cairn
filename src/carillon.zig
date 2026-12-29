//! Embedded Carillon IMAP IDLE and Microsoft Graph delta watcher supervisor.
//! Runs `carillon watch --json` against Cairn's generated `carillon/cairn.toml`
//! (and optional base config.toml), triggering a pull-only inbox sync + SSE
//! refresh on connection or new messages.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const neverest = @import("neverest.zig");
const watcher = @import("watcher.zig");

const max_line_bytes: usize = 64 * 1024;

pub const Supervisor = struct {
    gpa: Allocator,
    store: neverest.Store,
    hub: *watcher.EventHub,
    reload_seq: *std.atomic.Value(u64),
};

/// Catch up after connecting/reconnecting, and when a watched mailbox gains
/// a message. Contact, calendar and flag events do not request a mail pull.
pub fn parseMailPullAccount(arena: Allocator, line: []const u8) ?[]const u8 {
    const trimmed = mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return null;
    const Collection = struct { name: []const u8 = "" };
    const Event = struct {
        event: []const u8 = "",
        account: []const u8 = "",
        collection: ?Collection = null,
        collections: []const Collection = &.{},
        change: ?struct {
            kind: []const u8 = "",
            domain: []const u8 = "",
        } = null,
    };
    const parsed = std.json.parseFromSliceLeaky(Event, arena, trimmed, .{ .ignore_unknown_fields = true }) catch return null;
    if (parsed.account.len == 0) return null;
    if (mem.eql(u8, parsed.event, "session-opened")) {
        for (parsed.collections) |collection| {
            if (mem.eql(u8, collection.name, "mailbox")) return parsed.account;
        }
        return null;
    }
    if (!mem.eql(u8, parsed.event, "changed")) return null;
    const collection = parsed.collection orelse return null;
    if (!mem.eql(u8, collection.name, "mailbox")) return null;
    const change = parsed.change orelse return null;
    if (!mem.eql(u8, change.kind, "item-added")) return null;
    if (!mem.eql(u8, change.domain, "message")) return null;
    return parsed.account;
}

const PullResult = enum { done, busy, retry };

fn triggerPull(gpa: Allocator, store: neverest.Store, hub: *watcher.EventHub, account: []const u8) !PullResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = store.sync(arena, account, .pull_only) catch |err| switch (err) {
        error.Canceled => return err,
        error.SyncInProgress => return .busy,
        else => {
            std.log.warn("carillon: inbox pull failed for '{s}': {s}", .{ account, @errorName(err) });
            return .retry;
        },
    };
    hub.notify(store.io);
    const report = try std.json.parseFromSliceLeaky(struct { exit_code: u8 }, arena, result, .{ .ignore_unknown_fields = true });
    // A retryable run may have downloaded only part of the mailbox. Keep the
    // request pending even though the watcher will not repeat the arrival.
    return if (report.exit_code == 4) .retry else .done;
}

const PendingPull = struct { account: []const u8, due: i64 };

fn requestPull(gpa: Allocator, pending: *std.ArrayList(PendingPull), account: []const u8, now: i64) !void {
    for (pending.items) |pull| {
        if (mem.eql(u8, pull.account, account)) return;
    }
    const owned = try gpa.dupe(u8, account);
    errdefer gpa.free(owned);
    try pending.append(gpa, .{ .account = owned, .due = now });
}

fn runPendingPull(sup: Supervisor, pending: *std.ArrayList(PendingPull)) !void {
    const now = Io.Clock.awake.now(sup.store.io).toSeconds();
    for (pending.items, 0..) |*pull, index| {
        if (pull.due > now) continue;
        const result = try triggerPull(sup.gpa, sup.store, sup.hub, pull.account);
        const finished = Io.Clock.awake.now(sup.store.io).toSeconds();
        switch (result) {
            .done => sup.gpa.free(pending.orderedRemove(index).account),
            .busy => pull.due = finished + 5,
            .retry => pull.due = finished + 30,
        }
        return;
    }
}

fn runOnce(sup: Supervisor, seen_reload: u64) !bool {
    var arena_state = std.heap.ArenaAllocator.init(sup.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const files = sup.store.configFiles(arena, "carillon") catch return false;
    if (files.base == null and files.managed == null) return false;
    if (files.base == null) {
        const bytes = try Io.Dir.cwd().readFileAlloc(sup.store.io, files.managed.?, arena, .limited(1024 * 1024));
        if (mem.find(u8, bytes, "[accounts.") == null) return false;
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ sup.store.carillon_bin, "--json", "--log-level", "off" });
    try files.appendArgs(arena, &argv);
    try argv.appendSlice(arena, &.{"watch"});

    var child = try std.process.spawn(sup.store.io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(sup.store.io);

    const stdout = child.stdout orelse return true;
    var read_buf: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(sup.gpa);
    var pending: std.ArrayList(PendingPull) = .empty;
    defer {
        for (pending.items) |pull| sup.gpa.free(pull.account);
        pending.deinit(sup.gpa);
    }

    std.log.info("carillon watcher started", .{});
    while (true) {
        if (sup.reload_seq.load(.acquire) != seen_reload) {
            std.log.info("carillon configuration changed; restarting watcher", .{});
            return true;
        }
        try runPendingPull(sup, &pending);
        var pfd = [_]std.posix.pollfd{.{
            .fd = stdout.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, 2000) catch |err| return err;
        if (ready == 0) continue;
        if ((pfd[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) break;
        const n = stdout.readStreaming(sup.store.io, &.{&read_buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        for (read_buf[0..n]) |c| {
            if (c == '\n') {
                if (line.items.len > 0) {
                    var ev_arena = std.heap.ArenaAllocator.init(sup.gpa);
                    defer ev_arena.deinit();
                    if (parseMailPullAccount(ev_arena.allocator(), line.items)) |account| {
                        try requestPull(sup.gpa, &pending, account, Io.Clock.awake.now(sup.store.io).toSeconds());
                    }
                    line.clearRetainingCapacity();
                }
            } else if (line.items.len < max_line_bytes) {
                try line.append(sup.gpa, c);
            }
        }
    }
    _ = child.wait(sup.store.io) catch {};
    return true;
}

pub fn run(sup: Supervisor) void {
    if (sup.store.carillon_bin.len == 0) return;
    var backoff_secs: i64 = 5;
    while (true) {
        const seen = sup.reload_seq.load(.acquire);
        const had_config = runOnce(sup, seen) catch |err| switch (err) {
            error.Canceled => return,
            else => blk: {
                std.log.warn("carillon watcher stopped: {s}", .{@errorName(err)});
                break :blk true;
            },
        };
        if (sup.reload_seq.load(.acquire) != seen) {
            backoff_secs = 5;
            Io.sleep(sup.store.io, .fromMilliseconds(250), .awake) catch return;
            continue;
        }
        if (!had_config) {
            Io.sleep(sup.store.io, .fromSeconds(10), .awake) catch return;
            continue;
        }
        Io.sleep(sup.store.io, .fromSeconds(backoff_secs), .awake) catch return;
        backoff_secs = @min(backoff_secs * 2, 60);
    }
}

test "mail watcher schedules a pull on mail arrival or reconnect for IMAP and Graph" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const added =
        \\{"event":"changed","account":"gmail","collection":{"name":"mailbox","value":"INBOX"},"change":{"kind":"item-added","domain":"message","id":"42"}}
    ;
    try std.testing.expectEqualStrings("gmail", parseMailPullAccount(arena, added).?);

    const flag_ev =
        \\{"event":"changed","account":"gmail","collection":{"name":"mailbox","value":"INBOX"},"change":{"kind":"flag-added","domain":"message","id":"42","flag":"\\Seen"}}
    ;
    try std.testing.expect(parseMailPullAccount(arena, flag_ev) == null);

    const opened =
        \\{"event":"session-opened","account":"icloud","backend":"imap","method":"idle","collections":[{"name":"mailbox","value":"INBOX"}]}
    ;
    try std.testing.expectEqualStrings("icloud", parseMailPullAccount(arena, opened).?);

    const graph_opened =
        \\{"event":"session-opened","account":"outlook","backend":"msgraph","method":"poll","collections":[{"name":"mailbox","value":"inbox"}]}
    ;
    try std.testing.expectEqualStrings("outlook", parseMailPullAccount(arena, graph_opened).?);
    const graph_added =
        \\{"event":"changed","account":"outlook","collection":{"name":"mailbox","value":"inbox"},"change":{"kind":"item-added","domain":"message","id":"AAMk"}}
    ;
    try std.testing.expectEqualStrings("outlook", parseMailPullAccount(arena, graph_added).?);
    const calendar_added =
        \\{"event":"changed","account":"outlook","collection":{"name":"calendar","value":"Calendar"},"change":{"kind":"item-added","domain":"event","id":"AAMk"}}
    ;
    try std.testing.expect(parseMailPullAccount(arena, calendar_added) == null);

    try std.testing.expect(parseMailPullAccount(arena, "not json") == null);
    try std.testing.expect(parseMailPullAccount(arena, "") == null);
}

test "mail watcher coalesces arrivals while retaining other accounts' pulls" {
    const gpa = std.testing.allocator;
    var pending: std.ArrayList(PendingPull) = .empty;
    defer {
        for (pending.items) |pull| gpa.free(pull.account);
        pending.deinit(gpa);
    }
    try requestPull(gpa, &pending, "outlook", 10);
    pending.items[0].due = 40; // A failed pull is waiting for its retry.
    try requestPull(gpa, &pending, "outlook", 12);
    try requestPull(gpa, &pending, "gmail", 13);
    try std.testing.expectEqual(@as(usize, 2), pending.items.len);
    try std.testing.expectEqual(@as(i64, 40), pending.items[0].due);
    try std.testing.expectEqualStrings("gmail", pending.items[1].account);
    try std.testing.expectEqual(@as(i64, 13), pending.items[1].due);
}

test "mail watcher retains an inbox pull when a foreground sync is running" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var sync_running: std.atomic.Value(bool) = .init(true);
    var reload: std.atomic.Value(u64) = .init(0);
    var hub: watcher.EventHub = .{};
    const sup: Supervisor = .{
        .gpa = gpa,
        .store = .{ .io = io, .store_root = "/unused", .sync_running = &sync_running },
        .hub = &hub,
        .reload_seq = &reload,
    };
    var pending: std.ArrayList(PendingPull) = .empty;
    defer {
        for (pending.items) |pull| gpa.free(pull.account);
        pending.deinit(gpa);
    }
    const now = Io.Clock.awake.now(io).toSeconds();
    try requestPull(gpa, &pending, "outlook", now);
    try runPendingPull(sup, &pending);
    try std.testing.expect(sync_running.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), pending.items.len);
    try std.testing.expect(pending.items[0].due >= now + 5);
    try std.testing.expectEqual(@as(u64, 1), hub.current(io));
}
