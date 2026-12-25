const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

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

    /// Blocks until `version != last_seen` or `timeout_secs` elapses.
    pub fn waitForChange(self: *EventHub, io: Io, last_seen: u64, timeout_secs: i64) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.version != last_seen) return self.version;
        self.cond.waitTimeout(io, &self.mutex, .{
            .duration = .{ .raw = .fromSeconds(timeout_secs), .clock = .awake },
        }) catch {};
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

fn statSig(io: Io, path: []const u8) FileSig {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return .{};
    return .{
        .exists = true,
        .inode = @intCast(st.inode),
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
    };
}

fn takeSnapshot(io: Io, db_path: []const u8, wal_path: []const u8) DbSnapshot {
    return .{
        .db = statSig(io, db_path),
        .wal = statSig(io, wal_path),
    };
}

/// Spawns a detached background thread watching `pimdir.db` and `pimdir.db-wal`
/// using OS kernel file events (`kqueue` on macOS, `inotify` on Linux).
pub fn startStoreWatcher(gpa: Allocator, io: Io, store_root: []const u8, hub: *EventHub) !void {
    const root_copy = try gpa.dupe(u8, store_root);
    errdefer gpa.free(root_copy);
    const thread = try std.Thread.spawn(.{}, watcherMain, .{ gpa, io, root_copy, hub });
    thread.detach();
}

fn watcherMain(gpa: Allocator, io: Io, store_root: []u8, hub: *EventHub) void {
    defer gpa.free(store_root);

    const db_path = std.fmt.allocPrint(gpa, "{s}/pimdir.db", .{store_root}) catch return;
    defer gpa.free(db_path);
    const wal_path = std.fmt.allocPrint(gpa, "{s}/pimdir.db-wal", .{store_root}) catch return;
    defer gpa.free(wal_path);

    switch (builtin.os.tag) {
        .macos => watchKqueue(io, store_root, db_path, wal_path, hub) catch |err| {
            std.log.warn("kqueue watcher failed ({s}); falling back to stat watcher", .{@errorName(err)});
            watchFallback(io, db_path, wal_path, hub);
        },
        .linux => watchInotify(io, store_root, db_path, wal_path, hub) catch |err| {
            std.log.warn("inotify watcher failed ({s}); falling back to stat watcher", .{@errorName(err)});
            watchFallback(io, db_path, wal_path, hub);
        },
        else => watchFallback(io, db_path, wal_path, hub),
    }
}

fn openEvOnly(path_z: [:0]const u8) ?std.c.fd_t {
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .EVTONLY = true });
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

fn toPathZ(buf: []u8, path: []const u8) ?[:0]const u8 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn watchKqueue(io: Io, store_root: []const u8, db_path: []const u8, wal_path: []const u8, hub: *EventHub) !void {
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

    const dir_fd = openEvOnly(root_z) orelse return error.OpenDirFailed;
    defer closeFd(dir_fd);

    const dir_flags: u32 = std.c.NOTE.WRITE | std.c.NOTE.RENAME | std.c.NOTE.DELETE;
    const file_flags: u32 = std.c.NOTE.WRITE | std.c.NOTE.EXTEND | std.c.NOTE.ATTRIB | std.c.NOTE.DELETE | std.c.NOTE.RENAME;

    if (!registerVnode(kq, dir_fd, dir_flags)) return error.KeventRegisterFailed;

    var db_fd: ?std.c.fd_t = openEvOnly(db_z);
    defer if (db_fd) |fd| closeFd(fd);
    if (db_fd) |fd| _ = registerVnode(kq, fd, file_flags);

    var wal_fd: ?std.c.fd_t = openEvOnly(wal_z);
    defer if (wal_fd) |fd| closeFd(fd);
    if (wal_fd) |fd| _ = registerVnode(kq, fd, file_flags);

    var last_snap = takeSnapshot(io, db_path, wal_path);
    std.log.info("store watcher active (kqueue on {s})", .{store_root});

    var events: [16]std.c.Kevent = undefined;
    var empty_changes = [_]std.c.Kevent{};

    while (true) {
        // Block in kernel with zero CPU / zero polling until a vnode event fires.
        const n = std.c.kevent(kq, &empty_changes, 0, &events, events.len, null);
        if (n < 0) {
            io.sleep(.fromMilliseconds(250), .awake) catch {};
            continue;
        }

        // Coalesce bursty SQLite writes with a trailing-edge debounce window
        // (wait for `debounce_ms` of quiet, capped at `max_debounce_ms` total elapsed).
        var debounce_ts: std.c.timespec = .{
            .sec = 0,
            .nsec = debounce_ms * std.time.ns_per_ms,
        };
        const burst_start = Io.Timestamp.now(io, .awake);
        var count: usize = @intCast(n);
        while (true) {
            for (events[0..count]) |ev| {
                const ev_fd: std.c.fd_t = @intCast(ev.ident);
                if ((ev.fflags & (std.c.NOTE.DELETE | std.c.NOTE.RENAME)) != 0) {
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
            if (db_fd == null) {
                if (openEvOnly(db_z)) |fd| {
                    if (registerVnode(kq, fd, file_flags)) db_fd = fd else closeFd(fd);
                }
            }
            if (wal_fd == null) {
                if (openEvOnly(wal_z)) |fd| {
                    if (registerVnode(kq, fd, file_flags)) wal_fd = fd else closeFd(fd);
                }
            }
            const elapsed_ms = burst_start.untilNow(io, .awake).toMilliseconds();
            if (elapsed_ms >= max_debounce_ms) break;
            const more = std.c.kevent(kq, &empty_changes, 0, &events, events.len, &debounce_ts);
            if (more <= 0) break;
            count = @intCast(more);
        }

        const next_snap = takeSnapshot(io, db_path, wal_path);
        if (!next_snap.eql(last_snap)) {
            last_snap = next_snap;
            hub.notify(io);
        }
    }
}

fn watchInotify(io: Io, store_root: []const u8, db_path: []const u8, wal_path: []const u8, hub: *EventHub) !void {
    if (builtin.os.tag != .linux) unreachable;
    const linux = std.os.linux;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_z = toPathZ(&root_buf, store_root) orelse return error.NameTooLong;

    const raw_fd = linux.inotify_init1(linux.IN.CLOEXEC);
    if (@as(isize, @bitCast(raw_fd)) < 0) return error.InotifyFailed;
    const fd: linux.fd_t = @intCast(raw_fd);
    defer _ = linux.close(fd);

    const mask: u32 = linux.IN.MODIFY | linux.IN.CLOSE_WRITE | linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM;
    const wd = linux.inotify_add_watch(fd, root_z.ptr, mask);
    if (@as(isize, @bitCast(wd)) < 0) return error.InotifyWatchFailed;

    var last_snap = takeSnapshot(io, db_path, wal_path);
    std.log.info("store watcher active (inotify on {s})", .{store_root});

    var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};

    while (true) {
        const prc = linux.poll(&pfd, 1, -1);
        if (@as(isize, @bitCast(prc)) <= 0) continue;

        const n_raw = linux.read(fd, &buf, buf.len);
        const n: isize = @bitCast(n_raw);
        if (n <= 0) continue;

        if (!inotifyHasDbEvent(buf[0..@intCast(n)])) continue;

        // Debounce bursty WAL writes (capped at `max_debounce_ms` total elapsed).
        const burst_start = Io.Timestamp.now(io, .awake);
        while (burst_start.untilNow(io, .awake).toMilliseconds() < max_debounce_ms) {
            const drc = linux.poll(&pfd, 1, @intCast(debounce_ms));
            if (@as(isize, @bitCast(drc)) <= 0) break;
            const more = linux.read(fd, &buf, buf.len);
            if (@as(isize, @bitCast(more)) <= 0) break;
        }

        const next_snap = takeSnapshot(io, db_path, wal_path);
        if (!next_snap.eql(last_snap)) {
            last_snap = next_snap;
            hub.notify(io);
        }
    }
}

fn inotifyHasDbEvent(bytes: []const u8) bool {
    if (builtin.os.tag != .linux) return false;
    const linux = std.os.linux;
    var offset: usize = 0;
    while (offset + @sizeOf(linux.inotify_event) <= bytes.len) {
        const ev: *const linux.inotify_event = @ptrCast(@alignCast(bytes[offset..].ptr));
        if (ev.getName()) |name| {
            if (mem.eql(u8, name, "pimdir.db") or mem.eql(u8, name, "pimdir.db-wal")) {
                return true;
            }
        }
        offset += @sizeOf(linux.inotify_event) + ev.len;
    }
    return false;
}

fn watchFallback(io: Io, db_path: []const u8, wal_path: []const u8, hub: *EventHub) void {
    var last_snap = takeSnapshot(io, db_path, wal_path);
    std.log.info("store watcher active (stat fallback)", .{});
    while (true) {
        io.sleep(.fromMilliseconds(500), .awake) catch {};
        const next_snap = takeSnapshot(io, db_path, wal_path);
        if (!next_snap.eql(last_snap)) {
            last_snap = next_snap;
            hub.notify(io);
        }
    }
}

test "EventHub notifies waiting consumers with monotonic versions" {
    const io = std.testing.io;
    var hub: EventHub = .{};
    const v0 = hub.current(io);
    try std.testing.expectEqual(@as(u64, 1), v0);
    hub.notify(io);
    try std.testing.expectEqual(@as(u64, 2), hub.waitForChange(io, v0, 1));
}
