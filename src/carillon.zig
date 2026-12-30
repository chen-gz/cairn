//! In-process native Carillon watcher supervisor. Network watchers submit
//! arrival events; a separate scheduler runs inbox-only Neverest pulls.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const native = @import("carillon");
const neverest = @import("neverest.zig");
const watcher = @import("watcher.zig");

pub const Supervisor = struct {
    gpa: Allocator,
    store: neverest.Store,
    hub: *watcher.EventHub,
    reload_seq: *std.atomic.Value(u64),
};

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
    // A retryable run may have downloaded only part of the mailbox.
    return switch (report.exit_code) {
        0, 3 => .done,
        else => .retry,
    };
}

const PendingPull = struct {
    account: []const u8,
    due: i64,
    generation: u64 = 0,
};
const PullQueue = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    pending: std.ArrayList(PendingPull) = .empty,

    fn deinit(self: *PullQueue) void {
        for (self.pending.items) |pull| self.gpa.free(pull.account);
        self.pending.deinit(self.gpa);
    }

    fn receive(context: *anyopaque, event: native.event.Event) !void {
        const self: *PullQueue = @ptrCast(@alignCast(context));
        try self.request(event.account, Io.Clock.awake.now(self.io).toSeconds());
    }

    fn request(self: *PullQueue, account: []const u8, now: i64) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pending.items) |*pull| {
            if (mem.eql(u8, pull.account, account)) {
                // An arrival while a pull is in flight must schedule another
                // pass, without bypassing an existing retry backoff.
                pull.generation +%= 1;
                return;
            }
        }
        const owned = try self.gpa.dupe(u8, account);
        errdefer self.gpa.free(owned);
        try self.pending.append(self.gpa, .{ .account = owned, .due = now });
    }

    fn due(self: *PullQueue, now: i64) ?PendingPull {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pending.items) |pull| if (pull.due <= now) return pull;
        return null;
    }

    fn finish(self: *PullQueue, started: PendingPull, result: PullResult, now: i64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pending.items, 0..) |*pull, index| {
            if (!mem.eql(u8, pull.account, started.account)) continue;
            switch (result) {
                .done => if (pull.generation == started.generation) {
                    self.gpa.free(self.pending.orderedRemove(index).account);
                } else {
                    pull.due = now;
                },
                .busy => pull.due = now + 5,
                .retry => pull.due = now + 30,
            }
            return;
        }
    }

    /// Call only after the preceding group of watcher tasks has stopped.
    fn prune(self: *PullQueue, accounts: []const native.Account) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var index: usize = 0;
        while (index < self.pending.items.len) {
            const pull = self.pending.items[index];
            var keep = false;
            for (accounts) |account| if (mem.eql(u8, account.name, pull.account)) {
                keep = true;
                break;
            };
            if (keep) {
                index += 1;
            } else {
                self.gpa.free(self.pending.orderedRemove(index).account);
            }
        }
    }
};

fn runPendingPull(sup: Supervisor, queue: *PullQueue) !void {
    const now = Io.Clock.awake.now(sup.store.io).toSeconds();
    const pull = queue.due(now) orelse return;
    const result = try triggerPull(sup.gpa, sup.store, sup.hub, pull.account);
    queue.finish(pull, result, Io.Clock.awake.now(sup.store.io).toSeconds());
}

fn runOnce(sup: Supervisor, queue: *PullQueue, seen_reload: u64) !bool {
    var arena_state = std.heap.ArenaAllocator.init(sup.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = sup.store.io;
    const config = try native.config.Config.load(arena, io, &.{}, sup.store.home_dir, sup.store.xdg_config_home);
    var accounts: std.ArrayList(native.Account) = .empty;
    for (try config.names(arena)) |name| {
        const account = config.account(arena, name) catch |err| {
            std.log.warn("carillon configuration for '{s}': {s}", .{ name, @errorName(err) });
            continue;
        };
        try accounts.append(arena, account);
    }
    queue.prune(accounts.items);
    if (accounts.items.len == 0) return false;
    var watchers: Io.Group = .init;
    defer watchers.cancel(io);
    const listener: native.Listener = .{ .context = queue, .receive = PullQueue.receive };
    for (accounts.items) |account| {
        try watchers.concurrent(io, native.watch, .{ sup.gpa, io, account, listener });
    }
    std.log.info("carillon native watcher started for {d} account(s)", .{accounts.items.len});
    while (sup.reload_seq.load(.acquire) == seen_reload) {
        try runPendingPull(sup, queue);
        try Io.sleep(io, .fromSeconds(1), .awake);
    }
    return true;
}

pub fn run(sup: Supervisor) void {
    var queue: PullQueue = .{ .gpa = sup.gpa, .io = sup.store.io };
    defer queue.deinit();
    var backoff_secs: i64 = 5;
    while (true) {
        const seen = sup.reload_seq.load(.acquire);
        const had_config = runOnce(sup, &queue, seen) catch |err| switch (err) {
            error.Canceled => return,
            else => blk: {
                std.log.warn("carillon supervisor: {s}", .{@errorName(err)});
                break :blk true;
            },
        };
        if (sup.reload_seq.load(.acquire) != seen) {
            backoff_secs = 5;
            continue;
        }
        Io.sleep(sup.store.io, .fromSeconds(if (had_config) backoff_secs else 10), .awake) catch return;
        if (had_config) backoff_secs = @min(backoff_secs * 2, 60);
    }
}

test "mail watcher coalesces arrivals, preserves backoff and catches arrivals during a pull" {
    var queue: PullQueue = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer queue.deinit();
    try queue.request("outlook", 10);
    const first = queue.due(10).?;
    queue.finish(first, .retry, 10);
    try queue.request("outlook", 12);
    try queue.request("gmail", 13);
    try std.testing.expectEqual(@as(usize, 2), queue.pending.items.len);
    try std.testing.expectEqual(@as(i64, 40), queue.pending.items[0].due);
    const gmail = queue.due(13).?;
    try std.testing.expectEqualStrings("gmail", gmail.account);
    try queue.request("gmail", 14);
    queue.finish(gmail, .done, 15);
    const again = queue.due(15).?;
    try std.testing.expectEqualStrings("gmail", again.account);
    queue.finish(again, .done, 16);
    try std.testing.expect(queue.due(16) == null);
    try std.testing.expectEqual(@as(usize, 1), queue.pending.items.len);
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
    var queue: PullQueue = .{ .gpa = gpa, .io = io };
    defer queue.deinit();
    const now = Io.Clock.awake.now(io).toSeconds();
    const listener: native.Listener = .{ .context = &queue, .receive = PullQueue.receive };
    try listener.emit(.{ .account = "outlook", .backend = .msgraph, .mailbox = "inbox", .kind = .session_opened });
    try runPendingPull(sup, &queue);
    try std.testing.expect(sync_running.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), queue.pending.items.len);
    try std.testing.expect(queue.pending.items[0].due >= now + 5);
    try std.testing.expectEqual(@as(u64, 1), hub.current(io));
}
