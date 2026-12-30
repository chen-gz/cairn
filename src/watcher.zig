const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const io_util = @import("io_util.zig");

const debounce_ms: i64 = 500;
const max_debounce_ms: i64 = 2500;

/// Thread-safe monotonic change broadcaster for SSE clients.
pub const EventHub = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    version: u64 = 1,

    pub fn current(self: *EventHub, io: Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.version;
    }

    pub fn notify(self: *EventHub, io: Io) void {
        self.mutex.lockUncancelable(io);
        self.version += 1;
        self.mutex.unlock(io);
        self.cond.broadcast(io);
    }

    /// Waits for a change or the deadline, and can be canceled by its owner.
    pub fn waitForChange(self: *EventHub, io: Io, last_seen: u64, timeout_secs: i64) Io.Cancelable!u64 {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const timeout: Io.Timeout = .{
            .duration = .{ .raw = .fromSeconds(timeout_secs), .clock = .awake },
        };
        const deadline = timeout.toDeadline(io);
        while (self.version == last_seen) {
            self.cond.waitTimeout(io, &self.mutex, deadline) catch |err| switch (err) {
                error.Timeout => break,
                error.Canceled => return error.Canceled,
            };
        }
        return self.version;
    }
};

const FileSig = struct {
    exists: bool = false,
    inode: u64 = 0,
    size: u64 = 0,
    mtime_ns: i96 = 0,

    fn eql(a: FileSig, b: FileSig) bool {
        return a.exists == b.exists and
            a.inode == b.inode and
            a.size == b.size and
            a.mtime_ns == b.mtime_ns;
    }
};

const DbSnapshot = struct {
    db: FileSig = .{},
    wal: FileSig = .{},

    fn eql(a: DbSnapshot, b: DbSnapshot) bool {
        return a.db.eql(b.db) and a.wal.eql(b.wal);
    }
};

fn statSig(io: Io, path: []const u8) Io.Cancelable!FileSig {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{},
    };
    return .{
        .exists = true,
        .inode = @intCast(st.inode),
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
    };
}

fn takeSnapshot(io: Io, db_path: []const u8, wal_path: []const u8) Io.Cancelable!DbSnapshot {
    return .{
        .db = try statSig(io, db_path),
        .wal = try statSig(io, wal_path),
    };
}

fn publishSnapshot(io: Io, db_path: []const u8, wal_path: []const u8, last: *DbSnapshot, hub: *EventHub) Io.Cancelable!void {
    const next = try takeSnapshot(io, db_path, wal_path);
    if (!next.eql(last.*)) {
        last.* = next;
        hub.notify(io);
    }
}

/// Runs in the server's owned Io.Group until canceled, using native file
/// notifications when available. No detached thread outlives the server.
pub fn watchStore(gpa: Allocator, io: Io, store_root: []const u8, hub: *EventHub) Io.Cancelable!void {
    const db_path = std.fmt.allocPrint(gpa, "{s}/pimdir.db", .{store_root}) catch |err| {
        std.log.err("unable to allocate store watcher path: {s}", .{@errorName(err)});
        return;
    };
    defer gpa.free(db_path);
    const wal_path = std.fmt.allocPrint(gpa, "{s}/pimdir.db-wal", .{store_root}) catch |err| {
        std.log.err("unable to allocate WAL watcher path: {s}", .{@errorName(err)});
        return;
    };
    defer gpa.free(wal_path);

    var last_snap = try takeSnapshot(io, db_path, wal_path);
    while (true) {
        try Io.checkCancel(io);
        const result = switch (builtin.os.tag) {
            .macos => watchKqueue(io, store_root, db_path, wal_path, &last_snap, hub),
            .linux => watchInotify(io, store_root, db_path, wal_path, &last_snap, hub),
            else => error.NativeWatchUnavailable,
        };
        result catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.StoreDirectoryChanged => continue,
            else => {
                std.log.warn("native store watcher failed ({s}); falling back to local stat watcher", .{@errorName(err)});
                // A first-launch store may not exist yet. Re-arm the native
                // watcher as soon as the directory is initialized.
                const retry_root = if (builtin.os.tag == .macos or builtin.os.tag == .linux)
                    if (!(try statSig(io, store_root)).exists) store_root else null
                else
                    null;
                try watchFallback(io, db_path, wal_path, &last_snap, hub, retry_root);
            },
        };
    }
}

fn openEvOnly(path_z: [:0]const u8) ?std.c.fd_t {
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .EVTONLY = true, .CLOEXEC = true });
    if (fd >= 0) return fd;
    return null;
}

fn closeFd(fd: std.c.fd_t) void {
    _ = std.c.close(fd);
}

fn registerVnode(kq: std.c.fd_t, fd: std.c.fd_t, fflags: u32) bool {
    const change = [_]std.c.Kevent{.{
        .ident = @intCast(fd),
        .filter = std.c.EVFILT.VNODE,
        .flags = std.c.EV.ADD | std.c.EV.CLEAR,
        .fflags = fflags,
        .data = 0,
        .udata = 0,
    }};
    var empty = [_]std.c.Kevent{};
    const rc = std.c.kevent(kq, &change, change.len, &empty, 0, null);
    return rc >= 0;
}

fn openWatchedFile(kq: std.c.fd_t, path: [:0]const u8, flags: u32) ?std.c.fd_t {
    const fd = openEvOnly(path) orelse return null;
    if (registerVnode(kq, fd, flags)) return fd;
    closeFd(fd);
    return null;
}

// std.Io has no vnode or generic descriptor readiness operation. On macOS,
// use a native user event to interrupt kevent while a managed Io task awaits it.
fn kqueueWake(kq: std.c.fd_t, register: bool) !void {
    const changes = [_]std.c.Kevent{.{
        .ident = 1,
        .filter = std.c.EVFILT.USER,
        .flags = if (register) std.c.EV.ADD | std.c.EV.CLEAR else 0,
        .fflags = if (register) 0 else std.c.NOTE.TRIGGER,
        .data = 0,
        .udata = 0,
    }};
    var empty = [_]std.c.Kevent{};
    while (true) {
        const rc = std.c.kevent(kq, &changes, changes.len, &empty, 0, null);
        if (rc >= 0) return;
        if (std.posix.errno(rc) != .INTR) return error.KeventWakeFailed;
    }
}

fn nativeKqueueWait(kq: std.c.fd_t, events: []std.c.Kevent, timeout_ms: ?i64) error{KeventWaitFailed}!usize {
    var empty = [_]std.c.Kevent{};
    const timeout: std.c.timespec = if (timeout_ms) |ms| .{
        .sec = @intCast(@divFloor(ms, 1000)),
        .nsec = @intCast(@mod(ms, 1000) * std.time.ns_per_ms),
    } else undefined;
    while (true) {
        const rc = std.c.kevent(kq, &empty, 0, events.ptr, @intCast(events.len), if (timeout_ms != null) &timeout else null);
        if (rc >= 0) return @intCast(rc);
        if (std.posix.errno(rc) != .INTR) return error.KeventWaitFailed;
    }
}

fn waitKqueue(io: Io, kq: std.c.fd_t, events: []std.c.Kevent, timeout_ms: ?i64) !usize {
    const Completion = union(enum) { events: error{KeventWaitFailed}!usize };
    var result_buffer: [1]Completion = undefined;
    var select = Io.Select(Completion).init(io, &result_buffer);
    var waiting = false;
    defer {
        // Cancellation must wake the native syscall before joining the task.
        // kqueue and its event buffer stay valid until the join completes.
        if (waiting) kqueueWake(kq, false) catch |err| {
            std.log.err("failed to wake kqueue for cancellation: {s}", .{@errorName(err)});
        };
        select.cancelDiscard();
    }
    try select.concurrent(.events, nativeKqueueWait, .{ kq, events, timeout_ms });
    waiting = true;
    const result = try select.await();
    waiting = false;
    return result.events;
}

fn toPathZ(buf: []u8, path: []const u8) ?[:0]const u8 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn watchKqueue(io: Io, store_root: []const u8, db_path: []const u8, wal_path: []const u8, last_snap: *DbSnapshot, hub: *EventHub) !void {
    if (builtin.os.tag != .macos) unreachable;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var db_buf: [std.fs.max_path_bytes]u8 = undefined;
    var wal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_z = toPathZ(&root_buf, store_root) orelse return error.NameTooLong;
    const db_z = toPathZ(&db_buf, db_path) orelse return error.NameTooLong;
    const wal_z = toPathZ(&wal_buf, wal_path) orelse return error.NameTooLong;

    const kq = std.c.kqueue();
    if (kq < 0) return error.KqueueFailed;
    defer closeFd(kq);
    if (std.c.fcntl(kq, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.KqueueFailed;
    try kqueueWake(kq, true);

    const dir_fd = openEvOnly(root_z) orelse return error.OpenDirFailed;
    defer closeFd(dir_fd);

    const dir_flags: u32 = std.c.NOTE.WRITE | std.c.NOTE.RENAME | std.c.NOTE.DELETE;
    const file_flags: u32 = std.c.NOTE.WRITE | std.c.NOTE.EXTEND | std.c.NOTE.ATTRIB | std.c.NOTE.DELETE | std.c.NOTE.RENAME;

    if (!registerVnode(kq, dir_fd, dir_flags)) return error.KeventRegisterFailed;

    var db_fd = openWatchedFile(kq, db_z, file_flags);
    defer if (db_fd) |fd| closeFd(fd);

    var wal_fd = openWatchedFile(kq, wal_z, file_flags);
    defer if (wal_fd) |fd| closeFd(fd);

    try publishSnapshot(io, db_path, wal_path, last_snap, hub);
    std.log.info("store watcher active (kqueue on {s})", .{store_root});

    var events: [16]std.c.Kevent = undefined;

    while (true) {
        // The managed wait has no deadline until a vnode event fires.
        const n = try waitKqueue(io, kq, &events, null);
        const burst_start = Io.Timestamp.now(io, .awake);
        var count = n;
        while (true) {
            for (events[0..count]) |ev| {
                if (ev.filter != std.c.EVFILT.VNODE) continue;
                const ev_fd: std.c.fd_t = @intCast(ev.ident);
                if ((ev.fflags & (std.c.NOTE.DELETE | std.c.NOTE.RENAME)) != 0) {
                    if (ev_fd == dir_fd) return error.StoreDirectoryChanged;
                    if (db_fd != null and ev_fd == db_fd.?) {
                        closeFd(db_fd.?);
                        db_fd = null;
                    } else if (wal_fd != null and ev_fd == wal_fd.?) {
                        closeFd(wal_fd.?);
                        wal_fd = null;
                    }
                }
            }
            // Re-attach watches immediately if pimdir.db or pimdir.db-wal were just created/recreated
            // so subsequent writes in the same burst are drained into one debounce cycle.
            if (db_fd == null) db_fd = openWatchedFile(kq, db_z, file_flags);
            if (wal_fd == null) wal_fd = openWatchedFile(kq, wal_z, file_flags);
            const remaining_ms = max_debounce_ms - burst_start.untilNow(io, .awake).toMilliseconds();
            if (remaining_ms <= 0) break;
            count = try waitKqueue(io, kq, &events, @min(debounce_ms, remaining_ms));
            if (count == 0) break;
        }
        try publishSnapshot(io, db_path, wal_path, last_snap, hub);
    }
}

fn watchInotify(io: Io, store_root: []const u8, db_path: []const u8, wal_path: []const u8, last_snap: *DbSnapshot, hub: *EventHub) !void {
    if (builtin.os.tag != .linux) unreachable;
    const linux = std.os.linux;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_z = toPathZ(&root_buf, store_root) orelse return error.NameTooLong;

    const raw_fd = linux.inotify_init1(linux.IN.CLOEXEC);
    if (linux.errno(raw_fd) != .SUCCESS) return error.InotifyFailed;
    const file: Io.File = .{ .handle = @intCast(raw_fd), .flags = .{ .nonblocking = false } };
    defer file.close(io);

    const mask: u32 = linux.IN.MODIFY | linux.IN.CLOSE_WRITE | linux.IN.ATTRIB | linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;
    const wd = linux.inotify_add_watch(file.handle, root_z.ptr, mask);
    if (linux.errno(wd) != .SUCCESS) return error.InotifyWatchFailed;

    try publishSnapshot(io, db_path, wal_path, last_snap, hub);
    std.log.info("store watcher active (inotify on {s})", .{store_root});

    var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    const buffers = [_][]u8{&buf};

    while (true) {
        const n = try file.readStreaming(io, &buffers);
        switch (inotifyEventKind(buf[0..n])) {
            .none => continue,
            .changed => {},
            .rearm => return error.StoreDirectoryChanged,
        }

        // Debounce bursty WAL writes (capped at `max_debounce_ms` total elapsed).
        const burst_start = Io.Timestamp.now(io, .awake);
        while (true) {
            const remaining_ms = max_debounce_ms - burst_start.untilNow(io, .awake).toMilliseconds();
            if (remaining_ms <= 0) break;
            const result = io_util.awaitOperation(io, .{ .file_read_streaming = .{ .file = file, .data = &buffers } }, .{
                .duration = .{ .raw = .fromMilliseconds(@min(debounce_ms, remaining_ms)), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => break,
                else => return err,
            };
            const more = try result.file_read_streaming;
            if (inotifyEventKind(buf[0..more]) == .rearm) return error.StoreDirectoryChanged;
        }
        try publishSnapshot(io, db_path, wal_path, last_snap, hub);
    }
}

const InotifyEventBounds = struct {
    name_start: usize,
    name_end: usize,
    next_offset: usize,
};

fn inotifyEventBounds(offset: usize, bytes_len: usize, header_size: usize, ev_len: u32) ?InotifyEventBounds {
    if (offset > bytes_len or bytes_len - offset < header_size) return null;
    const rem = bytes_len - offset - header_size;
    const len: usize = ev_len;
    if (len > rem) return null;
    const name_start = offset + header_size;
    const name_end = name_start + len;
    return .{
        .name_start = name_start,
        .name_end = name_end,
        .next_offset = name_end,
    };
}

const InotifyEventKind = enum { none, changed, rearm };

fn inotifyEventKind(bytes: []const u8) InotifyEventKind {
    if (builtin.os.tag != .linux) return .none;
    const linux = std.os.linux;
    var offset: usize = 0;
    var kind: InotifyEventKind = .none;
    while (offset + @sizeOf(linux.inotify_event) <= bytes.len) {
        if (!mem.isAligned(@intFromPtr(bytes[offset..].ptr), @alignOf(linux.inotify_event))) break;
        const ev: *const linux.inotify_event = @ptrCast(@alignCast(bytes[offset..].ptr));
        if (ev.len > bytes.len - offset - @sizeOf(linux.inotify_event)) break;
        const bounds = inotifyEventBounds(offset, bytes.len, @sizeOf(linux.inotify_event), ev.len) orelse break;
        if ((ev.mask & (linux.IN.IGNORED | linux.IN.Q_OVERFLOW | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF)) != 0) return .rearm;
        if (ev.len > 0) {
            const name_area = bytes[bounds.name_start..bounds.name_end];
            if (mem.findScalar(u8, name_area, 0) != null) {
                if (ev.getName()) |name| {
                    if (mem.eql(u8, name, "pimdir.db") or mem.eql(u8, name, "pimdir.db-wal")) {
                        kind = .changed;
                    }
                }
            }
        }
        offset = bounds.next_offset;
    }
    return kind;
}

fn watchFallback(io: Io, db_path: []const u8, wal_path: []const u8, last_snap: *DbSnapshot, hub: *EventHub, retry_root: ?[]const u8) Io.Cancelable!void {
    std.log.info("store watcher active (stat fallback)", .{});
    while (true) {
        try io.sleep(.fromMilliseconds(500), .awake);
        try publishSnapshot(io, db_path, wal_path, last_snap, hub);
        if (retry_root) |root| if ((try statSig(io, root)).exists) return;
    }
}

test "EventHub notifies waiting consumers with monotonic versions" {
    const io = std.testing.io;
    var hub: EventHub = .{};
    const v0 = hub.current(io);
    try std.testing.expectEqual(@as(u64, 1), v0);
    hub.notify(io);
    try std.testing.expectEqual(@as(u64, 2), try hub.waitForChange(io, v0, 1));
}

test "inotifyEventBounds rejects truncated or overflowing event lengths" {
    const hdr_size = 16;
    try std.testing.expectEqual(@as(?InotifyEventBounds, null), inotifyEventBounds(0, 15, hdr_size, 0));
    try std.testing.expectEqual(@as(?InotifyEventBounds, null), inotifyEventBounds(0, 20, hdr_size, 8));
    try std.testing.expectEqual(@as(?InotifyEventBounds, null), inotifyEventBounds(0, 32, hdr_size, std.math.maxInt(u32)));

    const ok = inotifyEventBounds(0, 32, hdr_size, 16).?;
    try std.testing.expectEqual(@as(usize, 16), ok.name_start);
    try std.testing.expectEqual(@as(usize, 32), ok.name_end);
    try std.testing.expectEqual(@as(usize, 32), ok.next_offset);

    const zero_len = inotifyEventBounds(0, 16, hdr_size, 0).?;
    try std.testing.expectEqual(@as(usize, 16), zero_len.next_offset);
}

test "inotify events safely handle truncated records, database changes and watch invalidation" {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;

    const EvBuf = extern struct {
        hdr: linux.inotify_event,
        name: [16]u8,
    };

    var truncated: EvBuf = .{
        .hdr = .{ .wd = 1, .mask = 0, .cookie = 0, .len = 64 },
        .name = @splat(0),
    };
    const trunc_bytes = mem.asBytes(&truncated);
    try std.testing.expectEqual(.none, inotifyEventKind(trunc_bytes));

    var no_nul: EvBuf = .{
        .hdr = .{ .wd = 1, .mask = 0, .cookie = 0, .len = 16 },
        .name = "pimdir.db_______".*,
    };
    try std.testing.expectEqual(.none, inotifyEventKind(mem.asBytes(&no_nul)));

    var valid_wal: EvBuf = .{
        .hdr = .{ .wd = 1, .mask = 0, .cookie = 0, .len = 16 },
        .name = "pimdir.db-wal\x00\x00\x00".*,
    };
    try std.testing.expectEqual(.changed, inotifyEventKind(mem.asBytes(&valid_wal)));
    valid_wal.hdr.mask = linux.IN.IGNORED;
    try std.testing.expectEqual(.rearm, inotifyEventKind(mem.asBytes(&valid_wal)));
}

test "native store watcher observes WAL creation, database replacement and cancellation" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db = try std.fs.path.join(arena, &.{ root, "pimdir.db" });
    const wal = try std.fs.path.join(arena, &.{ root, "pimdir.db-wal" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pimdir.db", .data = "original" });
    var snapshot = try takeSnapshot(io, db, wal);
    var hub: EventHub = .{};

    const native = struct {
        fn run(ctx: Io, store: []const u8, db_path: []const u8, wal_path: []const u8, snap: *DbSnapshot, events: *EventHub) anyerror!void {
            return switch (builtin.os.tag) {
                .macos => watchKqueue(ctx, store, db_path, wal_path, snap, events),
                .linux => watchInotify(ctx, store, db_path, wal_path, snap, events),
                else => unreachable,
            };
        }
    };
    var task = try Io.concurrent(io, native.run, .{ io, root, db, wal, &snapshot, &hub });
    defer task.cancel(io) catch {};

    var version = hub.current(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "pimdir.db-wal", .data = "wal" });
    var next = try hub.waitForChange(io, version, 5);
    try std.testing.expect(next > version);
    version = next;

    try tmp.dir.writeFile(io, .{ .sub_path = "replacement", .data = "new database" });
    try tmp.dir.rename("replacement", tmp.dir, "pimdir.db", io);
    next = try hub.waitForChange(io, version, 5);
    try std.testing.expect(next > version);
    version = next;

    try tmp.dir.writeFile(io, .{ .sub_path = "pimdir.db", .data = "updated database content" });
    next = try hub.waitForChange(io, version, 5);
    try std.testing.expect(next > version);

    const start = Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Canceled, task.cancel(io));
    try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);
}
