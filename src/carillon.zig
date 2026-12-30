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
    control: *Control,
};

/// The pull scheduler and configuration reloads share a condition and mutex
/// so an event cannot arrive between checking for work and going to sleep.
pub const Control = struct {
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    generation: u64 = 0,

    pub fn reload(self: *Control, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.generation +%= 1;
        self.changed.signal(io);
    }

    fn current(self: *Control, io: Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.generation;
    }

    fn syncFinished(context: *anyopaque, io: Io) void {
        const self: *Control = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.changed.signal(io);
    }

    pub fn syncCompletion(self: *Control) neverest.SyncGate.Completion {
        return .{ .context = self, .notify = syncFinished };
    }

    fn waitForReload(self: *Control, io: Io, seen: u64, delay: ?i64) Io.Cancelable!bool {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const timeout: Io.Timeout = if (delay) |seconds| .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } } else .none;
        const deadline = timeout.toDeadline(io);
        while (self.generation == seen) {
            self.changed.waitTimeout(io, &self.mutex, deadline) catch |err| switch (err) {
                error.Timeout => return self.generation != seen,
                error.Canceled => return error.Canceled,
            };
        }
        return true;
    }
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
    retry_seconds: u32 = 30,
};
const PullQueue = struct {
    gpa: Allocator,
    io: Io,
    control: *Control,
    sync_gate: ?*neverest.SyncGate = null,
    pending: std.ArrayList(PendingPull) = .empty,

    const Schedule = union(enum) {
        ready: PendingPull,
        wait_until: i64,
        idle,
    };

    fn deinit(self: *PullQueue) void {
        for (self.pending.items) |pull| self.gpa.free(pull.account);
        self.pending.deinit(self.gpa);
    }

    fn receive(context: *anyopaque, event: native.event.Event) !void {
        const self: *PullQueue = @ptrCast(@alignCast(context));
        try self.request(event.account, Io.Clock.awake.now(self.io).toSeconds());
    }

    fn request(self: *PullQueue, account: []const u8, now: i64) !void {
        try self.control.mutex.lock(self.io);
        defer self.control.mutex.unlock(self.io);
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
        self.control.changed.signal(self.io);
    }

    /// Called with the control mutex held.
    fn schedule(self: *PullQueue, now: i64) Schedule {
        // A running sync owns the store. Its completion signals this
        // condition; until then even a due retry has no work it can start.
        if (self.sync_gate) |gate| if (gate.isRunning()) return .idle;
        var earliest: ?i64 = null;
        var ready: ?PendingPull = null;
        for (self.pending.items) |pull| {
            if (pull.due <= now) {
                if (ready == null or pull.due < ready.?.due) ready = pull;
            } else {
                earliest = if (earliest) |due| @min(due, pull.due) else pull.due;
            }
        }
        if (ready) |pull| return .{ .ready = pull };
        return if (earliest) |due| .{ .wait_until = due } else .idle;
    }

    /// Wait for a new arrival, the earliest retry deadline, or a reload.
    fn awaitNext(self: *PullQueue, seen_reload: u64) Io.Cancelable!?PendingPull {
        const control = self.control;
        try control.mutex.lock(self.io);
        defer control.mutex.unlock(self.io);
        while (control.generation == seen_reload) {
            const now = Io.Clock.awake.now(self.io).toSeconds();
            const timeout: Io.Timeout = switch (self.schedule(now)) {
                .ready => |pull| return pull,
                .wait_until => |due| .{ .deadline = (Io.Timestamp.fromNanoseconds(@as(i96, due) * std.time.ns_per_s)).withClock(.awake) },
                .idle => .none,
            };
            control.changed.waitTimeout(self.io, &control.mutex, timeout) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return error.Canceled,
            };
        }
        return null;
    }

    fn finish(self: *PullQueue, started: PendingPull, result: PullResult, now: i64) void {
        self.control.mutex.lockUncancelable(self.io);
        defer self.control.mutex.unlock(self.io);
        for (self.pending.items, 0..) |*pull, index| {
            if (!mem.eql(u8, pull.account, started.account)) continue;
            switch (result) {
                .done => if (pull.generation == started.generation) {
                    self.gpa.free(self.pending.orderedRemove(index).account);
                } else {
                    pull.due = now;
                    pull.retry_seconds = 30;
                },
                // Another sync may have started after schedule() released
                // the mutex. Leave the request due and wait for completion.
                .busy => {},
                .retry => {
                    pull.due = now + pull.retry_seconds;
                    pull.retry_seconds = @min(pull.retry_seconds * 2, 300);
                },
            }
            return;
        }
    }

    /// Call only after the preceding group of watcher tasks has stopped.
    fn prune(self: *PullQueue, accounts: []const native.Account) void {
        self.control.mutex.lockUncancelable(self.io);
        defer self.control.mutex.unlock(self.io);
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

fn runPendingPull(sup: Supervisor, queue: *PullQueue, pull: PendingPull) !void {
    const result = try triggerPull(sup.gpa, sup.store, sup.hub, pull.account);
    queue.finish(pull, result, Io.Clock.awake.now(sup.store.io).toSeconds());
}

fn appendWatchAccount(arena: Allocator, accounts: *std.ArrayList(native.Account), config: native.config.Config, name: []const u8) !void {
    const watched = config.account(arena, name) catch |err| {
        std.log.warn("carillon shared configuration for '{s}': {s}", .{ name, @errorName(err) });
        return;
    };
    const imap = watched.backend.imap;
    for (accounts.items) |existing| {
        const other = existing.backend.imap;
        if (mem.eql(u8, existing.name, watched.name) and mem.eql(u8, other.server, imap.server) and mem.eql(u8, other.username, imap.username) and mem.eql(u8, other.mailbox, imap.mailbox)) return;
    }
    try accounts.append(arena, watched);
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
    // Named IMAP sources in the shared synchronization configuration also
    // supply IDLE credentials. Events for each source request an account
    // inbox pull, coalescing with the other watchers for that account.
    const shared = try sup.store.himalayaConfig(arena, try sup.store.configFiles(arena, "himalaya"));
    for (try shared.accountList(arena)) |account| {
        const sources = neverest.native.source_config.read(arena, shared, account.name) catch |err| {
            std.log.warn("carillon named sources for '{s}': {s}", .{ account.name, @errorName(err) });
            continue;
        };
        if (sources.targets or sources.jmap) continue;
        if (shared.raw(arena, account.name, "imap.server") != null) {
            for (accounts.items) |existing| {
                if (mem.eql(u8, existing.name, account.name)) break;
            } else try appendWatchAccount(arena, &accounts, .{ .documents = shared.documents }, account.name);
        }
        for (sources.named) |endpoint| {
            if (endpoint.backend != .imap) continue;
            try appendWatchAccount(arena, &accounts, .{ .documents = endpoint.config.documents }, account.name);
        }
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
    while (try queue.awaitNext(seen_reload)) |pull| {
        try runPendingPull(sup, queue, pull);
    }
    return true;
}

pub fn run(sup: Supervisor) void {
    var queue: PullQueue = .{ .gpa = sup.gpa, .io = sup.store.io, .control = sup.control, .sync_gate = sup.store.sync_gate };
    defer queue.deinit();
    var backoff_secs: i64 = 5;
    while (true) {
        const seen = sup.control.current(sup.store.io);
        const had_config = runOnce(sup, &queue, seen) catch |err| switch (err) {
            error.Canceled => return,
            else => blk: {
                std.log.warn("carillon supervisor: {s}", .{@errorName(err)});
                break :blk true;
            },
        };
        if (sup.control.waitForReload(sup.store.io, seen, if (had_config) backoff_secs else null) catch return) {
            backoff_secs = 5;
            continue;
        }
        if (had_config) backoff_secs = @min(backoff_secs * 2, 60);
    }
}

test "mail watcher coalesces arrivals, preserves backoff and catches arrivals during a pull" {
    var control: Control = .{};
    var queue: PullQueue = .{ .gpa = std.testing.allocator, .io = std.testing.io, .control = &control };
    defer queue.deinit();
    try queue.request("outlook", 10);
    const first = queue.schedule(10).ready;
    queue.finish(first, .retry, 10);
    try queue.request("outlook", 12);
    try queue.request("gmail", 13);
    try std.testing.expectEqual(@as(usize, 2), queue.pending.items.len);
    try std.testing.expectEqual(@as(i64, 40), queue.pending.items[0].due);
    const gmail = queue.schedule(13).ready;
    try std.testing.expectEqualStrings("gmail", gmail.account);
    try queue.request("gmail", 14);
    queue.finish(gmail, .done, 15);
    const again = queue.schedule(15).ready;
    try std.testing.expectEqualStrings("gmail", again.account);
    queue.finish(again, .done, 16);
    try std.testing.expectEqual(@as(i64, 40), queue.schedule(16).wait_until);
    try std.testing.expectEqual(@as(usize, 1), queue.pending.items.len);
    const retry = queue.schedule(40).ready;
    queue.finish(retry, .retry, 40);
    try std.testing.expectEqual(@as(i64, 100), queue.schedule(41).wait_until);
    const second_retry = queue.schedule(100).ready;
    try queue.request("outlook", 100);
    queue.finish(second_retry, .done, 100);
    const after_success = queue.schedule(100).ready;
    try std.testing.expectEqual(@as(u32, 30), after_success.retry_seconds);
}

test "pull scheduler wakes on an arrival, retry deadline, and configuration reload" {
    const io = std.testing.io;
    var control: Control = .{};
    var queue: PullQueue = .{ .gpa = std.testing.allocator, .io = io, .control = &control };
    defer queue.deinit();
    const Waiter = struct {
        fn next(pulls: *PullQueue, generation: u64, done: *Io.Event) Io.Cancelable!?PendingPull {
            defer done.set(pulls.io);
            return pulls.awaitNext(generation);
        }
    };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } };
    var done: Io.Event = .unset;
    {
        var waiting = try Io.concurrent(io, Waiter.next, .{ &queue, @as(u64, 0), &done });
        defer _ = waiting.cancel(io) catch null;
        try queue.request("gmail", Io.Clock.awake.now(io).toSeconds());
        try done.waitTimeout(io, timeout);
        const pull = (try waiting.await(io)).?;
        try std.testing.expectEqualStrings("gmail", pull.account);
        queue.finish(pull, .retry, Io.Clock.awake.now(io).toSeconds() - 29);
    }
    done.reset();
    {
        // No further arrival is needed to wake the scheduled retry.
        var waiting = try Io.concurrent(io, Waiter.next, .{ &queue, @as(u64, 0), &done });
        defer _ = waiting.cancel(io) catch null;
        try done.waitTimeout(io, timeout);
        const pull = (try waiting.await(io)).?;
        try std.testing.expectEqualStrings("gmail", pull.account);
        try std.testing.expect(Io.Clock.awake.now(io).toSeconds() >= pull.due);
        queue.finish(pull, .retry, Io.Clock.awake.now(io).toSeconds());
    }
    done.reset();
    {
        // A new account can wake the scheduler while another waits to retry.
        var waiting = try Io.concurrent(io, Waiter.next, .{ &queue, @as(u64, 0), &done });
        defer _ = waiting.cancel(io) catch null;
        try queue.request("outlook", Io.Clock.awake.now(io).toSeconds());
        try done.waitTimeout(io, timeout);
        const pull = (try waiting.await(io)).?;
        try std.testing.expectEqualStrings("outlook", pull.account);
        queue.finish(pull, .done, Io.Clock.awake.now(io).toSeconds());
    }
    done.reset();
    {
        var waiting = try Io.concurrent(io, Waiter.next, .{ &queue, @as(u64, 0), &done });
        defer _ = waiting.cancel(io) catch null;
        control.reload(io);
        try done.waitTimeout(io, timeout);
        try std.testing.expect((try waiting.await(io)) == null);
    }
}

test "mail watcher waits for foreground sync completion, including a race after selecting a pull" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var control: Control = .{};
    var sync_gate: neverest.SyncGate = .{ .completion = control.syncCompletion() };
    var hub: watcher.EventHub = .{};
    const sup: Supervisor = .{
        .gpa = gpa,
        .store = .{ .io = io, .store_root = "/unused", .sync_gate = &sync_gate },
        .hub = &hub,
        .control = &control,
    };
    var queue: PullQueue = .{ .gpa = gpa, .io = io, .control = &control, .sync_gate = &sync_gate };
    defer queue.deinit();
    const now = Io.Clock.awake.now(io).toSeconds();
    const listener: native.Listener = .{ .context = &queue, .receive = PullQueue.receive };
    try listener.emit(.{ .account = "outlook", .backend = .imap, .mailbox = "INBOX", .kind = .session_opened });
    const selected = (try queue.awaitNext(0)).?;
    try sync_gate.acquire();
    // A foreground request can acquire the store between selection and the
    // actual pull. It must not cause a five-second polling retry.
    try runPendingPull(sup, &queue, selected);
    try std.testing.expect(sync_gate.isRunning());
    try std.testing.expectEqual(@as(usize, 1), queue.pending.items.len);
    try std.testing.expectEqual(selected.due, queue.pending.items[0].due);
    try std.testing.expect(queue.schedule(now + 60) == .idle);
    try std.testing.expectEqual(@as(u64, 1), hub.current(io));

    const Waiter = struct {
        fn next(pulls: *PullQueue, done: *Io.Event) Io.Cancelable!?PendingPull {
            defer done.set(pulls.io);
            return pulls.awaitNext(0);
        }
        fn idle(gate: *neverest.SyncGate, io_value: Io, done: *Io.Event) !void {
            defer done.set(io_value);
            try gate.waitUntilIdle(io_value, .none);
        }
    };
    var done: Io.Event = .unset;
    var gate_done: Io.Event = .unset;
    var waiting = try Io.concurrent(io, Waiter.next, .{ &queue, &done });
    defer _ = waiting.cancel(io) catch null;
    var gate_waiting = try Io.concurrent(io, Waiter.idle, .{ &sync_gate, io, &gate_done });
    defer gate_waiting.cancel(io) catch {};
    const brief: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } };
    try std.testing.expectError(error.Timeout, done.waitTimeout(io, brief));
    try std.testing.expectError(error.Timeout, gate_done.waitTimeout(io, brief));
    sync_gate.release(io);
    const deadline: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } };
    try done.waitTimeout(io, deadline);
    try gate_done.waitTimeout(io, deadline);
    try gate_waiting.await(io);
    const pull = (try waiting.await(io)).?;
    try std.testing.expectEqualStrings("outlook", pull.account);
    try std.testing.expectEqual(selected.due, pull.due);
}
