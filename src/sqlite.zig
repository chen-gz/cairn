const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const native_db = @import("himalaya").db;

pub const max_sqlite_output: usize = 64 * 1024 * 1024; // 64 MiB

const max_idle_conns: usize = 4;

pub const Error = error{
    SqliteFailed,
    SqliteReadOnly,
    SqliteOutputTooLarge,
    OutOfMemory,
    Canceled,
};

// Minimal C API subset for in-process read-only queries (avoids @cImport / header paths).
const sqlite3 = native_db.Sqlite;
const sqlite3_stmt = native_db.SqliteStatement;
const QueryControl = native_db.QueryControl;

const SQLITE_OK: c_int = 0;
const SQLITE_READONLY: c_int = 8;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_OPEN_READONLY: c_int = 0x00000001;
const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
const SQLITE_OPEN_CREATE: c_int = 0x00000004;
const SQLITE_OPEN_NOMUTEX: c_int = 0x00008000;
const SQLITE_INTEGER: c_int = 1;
const SQLITE_FLOAT: c_int = 2;
const SQLITE_TEXT: c_int = 3;
const SQLITE_BLOB: c_int = 4;
const SQLITE_NULL: c_int = 5;

const c = struct {
    extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
    extern "c" fn sqlite3_close_v2(db: *sqlite3) c_int;
    extern "c" fn sqlite3_prepare_v2(db: *sqlite3, zSql: [*]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*?[*]const u8) c_int;
    extern "c" fn sqlite3_finalize(pStmt: *sqlite3_stmt) c_int;
    extern "c" fn sqlite3_step(pStmt: *sqlite3_stmt) c_int;
    extern "c" fn sqlite3_column_count(pStmt: *sqlite3_stmt) c_int;
    extern "c" fn sqlite3_column_name(pStmt: *sqlite3_stmt, N: c_int) ?[*:0]const u8;
    extern "c" fn sqlite3_column_type(pStmt: *sqlite3_stmt, iCol: c_int) c_int;
    extern "c" fn sqlite3_column_int64(pStmt: *sqlite3_stmt, iCol: c_int) i64;
    extern "c" fn sqlite3_column_double(pStmt: *sqlite3_stmt, iCol: c_int) f64;
    extern "c" fn sqlite3_column_text(pStmt: *sqlite3_stmt, iCol: c_int) ?[*]const u8;
    extern "c" fn sqlite3_column_bytes(pStmt: *sqlite3_stmt, iCol: c_int) c_int;
    extern "c" fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, callback: ?*const anyopaque, ctx: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
    extern "c" fn sqlite3_get_autocommit(db: *sqlite3) c_int;
    extern "c" fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
};

const Handle = struct {
    db: *sqlite3,
    inode: u64,
};

/// Thread-safe pool of read-only SQLite connections with automatic inode-based
/// invalidation when `pimdir.db` is atomically replaced.
pub const Pool = struct {
    mutex: Io.Mutex = .init,
    gpa: Allocator,
    db_path: []u8 = &.{},
    inode: u64 = 0,
    idle: [max_idle_conns]?*sqlite3 = @splat(null),
    idle_len: usize = 0,

    pub fn init(gpa: Allocator) Pool {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Pool) void {
        for (self.idle[0..self.idle_len]) |slot| {
            if (slot) |db| _ = c.sqlite3_close_v2(db);
        }
        self.idle_len = 0;
        if (self.db_path.len > 0) {
            self.gpa.free(self.db_path);
            self.db_path = &.{};
        }
    }

    fn acquire(self: *Pool, io: Io, db_path: []const u8) Error!Handle {
        const st = Io.Dir.cwd().statFile(io, db_path, .{}) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.log.err("sqlite3 stat failed ({s}): {s}", .{ db_path, @errorName(err) });
            return error.SqliteFailed;
        };
        const inode: u64 = @intCast(st.inode);

        try self.mutex.lock(io);
        const same_file = self.db_path.len > 0 and mem.eql(u8, self.db_path, db_path) and self.inode == inode;
        if (same_file and self.idle_len > 0) {
            self.idle_len -= 1;
            const db = self.idle[self.idle_len].?;
            self.idle[self.idle_len] = null;
            self.mutex.unlock(io);
            return .{ .db = db, .inode = inode };
        }
        var retired: [max_idle_conns]?*sqlite3 = @splat(null);
        if (!same_file) {
            const path_copy = self.gpa.dupe(u8, db_path) catch {
                self.mutex.unlock(io);
                return error.OutOfMemory;
            };
            retired = self.idle;
            self.idle = @splat(null);
            self.idle_len = 0;
            if (self.db_path.len > 0) self.gpa.free(self.db_path);
            self.db_path = path_copy;
            self.inode = inode;
        }
        self.mutex.unlock(io);

        // Closing SQLite can perform filesystem I/O. Keep it outside the
        // pool mutex so other requests can check out current connections.
        for (retired) |slot| {
            if (slot) |db| _ = c.sqlite3_close_v2(db);
        }
        const db = try openReadOnly(db_path);
        return .{ .db = db, .inode = inode };
    }

    fn release(self: *Pool, io: Io, db_path: []const u8, handle: Handle) void {
        self.mutex.lockUncancelable(io);
        const can_pool = self.idle_len < max_idle_conns and
            self.db_path.len > 0 and
            mem.eql(u8, self.db_path, db_path) and
            self.inode == handle.inode;
        if (can_pool) {
            self.idle[self.idle_len] = handle.db;
            self.idle_len += 1;
            self.mutex.unlock(io);
            return;
        }
        self.mutex.unlock(io);
        _ = c.sqlite3_close_v2(handle.db);
    }
};

fn openReadOnly(db_path: []const u8) Error!*sqlite3 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (db_path.len >= path_buf.len) return error.SqliteFailed;
    @memcpy(path_buf[0..db_path.len], db_path);
    path_buf[db_path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..db_path.len :0].ptr;

    var db_opt: ?*sqlite3 = null;
    const rc = c.sqlite3_open_v2(path_z, &db_opt, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, null);
    if (rc != SQLITE_OK or db_opt == null) {
        if (db_opt) |db| {
            std.log.err("sqlite3 open failed ({s}): {s}", .{ db_path, mem.span(c.sqlite3_errmsg(db)) });
            _ = c.sqlite3_close_v2(db);
        } else {
            std.log.err("sqlite3 open failed ({s}): rc={d}", .{ db_path, rc });
        }
        return error.SqliteFailed;
    }
    return db_opt.?;
}

/// Executes a single read-only SQL query and returns a JSON array matching `sqlite3 -json`.
pub fn queryJson(pool: ?*Pool, io: Io, arena: Allocator, db_path: []const u8, sql: []const u8) Error![]u8 {
    if (sql.len > std.math.maxInt(c_int)) return error.SqliteFailed;
    try Io.checkCancel(io);

    var pooled_handle: ?Handle = null;
    const db: *sqlite3 = if (pool) |p| blk: {
        const h = try p.acquire(io, db_path);
        pooled_handle = h;
        break :blk h.db;
    } else try openReadOnly(db_path);
    defer {
        if (pooled_handle) |h| {
            pool.?.release(io, db_path, h);
        } else {
            _ = c.sqlite3_close_v2(db);
        }
    }

    var control: QueryControl = .{ .io = io };
    try control.install(db);
    defer QueryControl.uninstall(db);
    return queryOnConnection(db, &control, arena, sql);
}

pub fn queryPairJson(pool: ?*Pool, io: Io, arena: Allocator, db_path: []const u8, first: []const u8, second: []const u8) Error![2][]u8 {
    try Io.checkCancel(io);
    const handle = if (pool) |p| try p.acquire(io, db_path) else Handle{ .db = try openReadOnly(db_path), .inode = 0 };
    const db = handle.db;
    var reusable = true;
    defer {
        if (pool != null and reusable) {
            pool.?.release(io, db_path, handle);
        } else {
            _ = c.sqlite3_close_v2(db);
        }
    }
    var control: QueryControl = .{ .io = io };
    try control.install(db);
    var transaction_started = false;
    defer {
        // Clear the canceled task's hooks before rolling back or pooling.
        QueryControl.uninstall(db);
        if (transaction_started and c.sqlite3_get_autocommit(db) == 0 and c.sqlite3_exec(db, "ROLLBACK", null, null, null) != SQLITE_OK) {
            reusable = false;
        }
    }
    const begin_rc = c.sqlite3_exec(db, "BEGIN", null, null, null);
    transaction_started = begin_rc == SQLITE_OK;
    try control.check();
    if (!transaction_started) return error.SqliteFailed;
    const first_result = try queryOnConnection(db, &control, arena, first);
    errdefer arena.free(first_result);
    const second_result = try queryOnConnection(db, &control, arena, second);
    return .{ first_result, second_result };
}

fn queryOnConnection(db: *sqlite3, control: *QueryControl, arena: Allocator, sql: []const u8) Error![]u8 {
    if (sql.len > std.math.maxInt(c_int)) return error.SqliteFailed;
    try control.check();
    var stmt_opt: ?*sqlite3_stmt = null;
    const prep_rc = c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt_opt, null);
    defer if (stmt_opt) |stmt| {
        _ = c.sqlite3_finalize(stmt);
    };
    try control.check();
    if (prep_rc != SQLITE_OK or stmt_opt == null) {
        std.log.err("sqlite3 prepare failed: {s}", .{mem.span(c.sqlite3_errmsg(db))});
        return error.SqliteFailed;
    }
    const stmt = stmt_opt.?;

    var out: Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    const w = &out.writer;

    const col_count = c.sqlite3_column_count(stmt);
    w.writeByte('[') catch return error.OutOfMemory;

    var row_idx: usize = 0;
    while (true) {
        const step_rc = c.sqlite3_step(stmt);
        try control.check();
        if (step_rc == SQLITE_DONE) break;
        if (step_rc != SQLITE_ROW) {
            if (step_rc == SQLITE_READONLY) return error.SqliteReadOnly;
            std.log.err("sqlite3 step failed: {s}", .{mem.span(c.sqlite3_errmsg(db))});
            return error.SqliteFailed;
        }

        if (row_idx > 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeByte('{') catch return error.OutOfMemory;

        var col: c_int = 0;
        while (col < col_count) : (col += 1) {
            if (col > 0) w.writeByte(',') catch return error.OutOfMemory;
            const raw_name = c.sqlite3_column_name(stmt, col) orelse return error.OutOfMemory;
            std.json.Stringify.encodeJsonString(mem.span(raw_name), .{}, w) catch return error.OutOfMemory;
            w.writeByte(':') catch return error.OutOfMemory;

            switch (c.sqlite3_column_type(stmt, col)) {
                SQLITE_NULL => w.writeAll("null") catch return error.OutOfMemory,
                SQLITE_INTEGER => {
                    const v = c.sqlite3_column_int64(stmt, col);
                    w.print("{d}", .{v}) catch return error.OutOfMemory;
                },
                SQLITE_FLOAT => {
                    const v = c.sqlite3_column_double(stmt, col);
                    if (std.math.isFinite(v)) {
                        w.print("{d}", .{v}) catch return error.OutOfMemory;
                    } else {
                        w.writeAll("null") catch return error.OutOfMemory;
                    }
                },
                SQLITE_TEXT, SQLITE_BLOB => {
                    const ptr = c.sqlite3_column_text(stmt, col);
                    const n_raw = c.sqlite3_column_bytes(stmt, col);
                    const slice: []const u8 = if (ptr != null and n_raw > 0)
                        ptr.?[0..@intCast(n_raw)]
                    else
                        "";
                    std.json.Stringify.encodeJsonString(slice, .{}, w) catch return error.OutOfMemory;
                },
                else => w.writeAll("null") catch return error.OutOfMemory,
            }
        }

        w.writeByte('}') catch return error.OutOfMemory;
        if (out.written().len > max_sqlite_output) return error.SqliteOutputTooLarge;
        row_idx += 1;
    }

    w.writeByte(']') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// Create a fixture database through the same statically linked SQLite library.
pub fn seedTestDatabase(arena: Allocator, db_path: []const u8, sql: []const u8) !void {
    if (!@import("builtin").is_test) @compileError("seedTestDatabase is test-only");
    const path_z = try arena.dupeSentinel(u8, db_path, 0);
    const sql_z = try arena.dupeSentinel(u8, sql, 0);
    var db_opt: ?*sqlite3 = null;
    const rc = c.sqlite3_open_v2(path_z, &db_opt, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, null);
    defer if (db_opt) |db| {
        _ = c.sqlite3_close_v2(db);
    };
    if (rc != SQLITE_OK or db_opt == null) return error.SqliteSeedFailed;
    const db = db_opt.?;
    if (c.sqlite3_exec(db, sql_z, null, null, null) != SQLITE_OK) {
        std.debug.print("SQLite fixture seed failed: {s}\n", .{mem.span(c.sqlite3_errmsg(db))});
        return error.SqliteSeedFailed;
    }
}

test "in-process sqlite queryJson serializes types, escapes strings, and invalidates pool on rename" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fmt.allocPrint(arena, "{s}/test.db", .{tmp_path});
    const new_db_path = try std.fmt.allocPrint(arena, "{s}/test.db.new", .{tmp_path});

    try seedTestDatabase(arena, db_path, "CREATE TABLE t (i INTEGER, f REAL, s TEXT, n TEXT);" ++
        "INSERT INTO t VALUES (42, 1.5, 'hi \"q\"' || char(10) || '\\', NULL);");

    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    // First query opens & pools handle; second reuses it.
    const j1 = try queryJson(&pool, io, arena, db_path, "SELECT i, f, s, n FROM t;");
    const j2 = try queryJson(&pool, io, arena, db_path, "SELECT i, f, s, n FROM t;");
    try std.testing.expectEqualStrings(j1, j2);
    try std.testing.expectEqualStrings("[{\"i\":42,\"f\":1.5,\"s\":\"hi \\\"q\\\"\\n\\\\\",\"n\":null}]", j1);

    // Empty result returns "[]".
    const empty = try queryJson(&pool, io, arena, db_path, "SELECT i FROM t WHERE 1 = 0;");
    try std.testing.expectEqualStrings("[]", empty);

    // Read-only enforcement rejects writes.
    try std.testing.expectError(error.SqliteReadOnly, queryJson(&pool, io, arena, db_path, "INSERT INTO t VALUES (1, 1.0, 'x', NULL);"));

    // Atomic replacement changes inode and invalidates stale pooled handle.
    try seedTestDatabase(arena, new_db_path, "CREATE TABLE t (s TEXT); INSERT INTO t VALUES ('replaced');");
    try Io.Dir.renameAbsolute(new_db_path, db_path, io);

    const j3 = try queryJson(&pool, io, arena, db_path, "SELECT s FROM t;");
    try std.testing.expectEqualStrings("[{\"s\":\"replaced\"}]", j3);
}

test "canceling a long SQLite query rolls back the read transaction and preserves the pool" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.join(arena, &.{ root, "test.db" });
    try seedTestDatabase(arena, db_path, "CREATE TABLE t (i INTEGER); INSERT INTO t VALUES (42);");

    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();
    _ = try queryJson(&pool, io, arena, db_path, "SELECT i FROM t;");
    const connection = pool.idle[0].?;

    const long_query =
        "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<1000000000) SELECT sum(x) AS total FROM n;";
    const Runner = struct {
        fn run(p: *Pool, ctx: Io, a: Allocator, path: []const u8, started: *Io.Event) Error![2][]u8 {
            started.set(ctx);
            return queryPairJson(p, ctx, a, path, "SELECT i FROM t;", long_query);
        }
    };
    var started: Io.Event = .unset;
    var task = try Io.concurrent(io, Runner.run, .{ &pool, io, arena, db_path, &started });
    defer _ = task.cancel(io) catch {};
    try started.wait(io);
    try Io.sleep(io, .fromMilliseconds(50), .awake);

    const start = Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Canceled, task.cancel(io));
    try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);

    // The interrupted read transaction must be closed before reuse.
    try std.testing.expectEqual(@as(usize, 1), pool.idle_len);
    try std.testing.expectEqual(connection, pool.idle[0].?);
    try std.testing.expect(c.sqlite3_get_autocommit(connection) != 0);
    const pair = try queryPairJson(&pool, io, arena, db_path, "SELECT i FROM t;", "SELECT count(*) AS total FROM t;");
    try std.testing.expectEqualStrings("[{\"i\":42}]", pair[0]);
    try std.testing.expectEqualStrings("[{\"total\":1}]", pair[1]);
}

test "SQLite lock waits are cancelable and queries recover when the writer unlocks" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.join(arena, &.{ root, "test.db" });
    try seedTestDatabase(arena, db_path, "CREATE TABLE t (i INTEGER); INSERT INTO t VALUES (42);");

    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();
    const query = "SELECT i FROM t;";
    _ = try queryJson(&pool, io, arena, db_path, query);
    const connection = pool.idle[0].?;

    var writer_opt: ?*sqlite3 = null;
    const open_rc = c.sqlite3_open_v2(try arena.dupeSentinel(u8, db_path, 0), &writer_opt, SQLITE_OPEN_READWRITE, null);
    defer if (writer_opt) |writer| {
        _ = c.sqlite3_close_v2(writer);
    };
    try std.testing.expectEqual(SQLITE_OK, open_rc);
    const writer = writer_opt.?;
    try std.testing.expectEqual(SQLITE_OK, c.sqlite3_exec(writer, "BEGIN EXCLUSIVE", null, null, null));
    defer if (c.sqlite3_get_autocommit(writer) == 0) {
        _ = c.sqlite3_exec(writer, "ROLLBACK", null, null, null);
    };

    const Runner = struct {
        fn run(p: *Pool, ctx: Io, a: Allocator, path: []const u8, started: *Io.Event) Error![]u8 {
            started.set(ctx);
            return queryJson(p, ctx, a, path, query);
        }
    };
    {
        var started: Io.Event = .unset;
        var task = try Io.concurrent(io, Runner.run, .{ &pool, io, arena, db_path, &started });
        defer _ = task.cancel(io) catch {};
        try started.wait(io);
        try Io.sleep(io, .fromMilliseconds(50), .awake);
        const start = Io.Timestamp.now(io, .awake);
        try std.testing.expectError(error.Canceled, task.cancel(io));
        try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);
        try std.testing.expectEqual(connection, pool.idle[0].?);
    }
    {
        var started: Io.Event = .unset;
        var task = try Io.concurrent(io, Runner.run, .{ &pool, io, arena, db_path, &started });
        defer _ = task.cancel(io) catch {};
        try started.wait(io);
        try Io.sleep(io, .fromMilliseconds(50), .awake);
        try std.testing.expectEqual(SQLITE_OK, c.sqlite3_exec(writer, "ROLLBACK", null, null, null));
        try std.testing.expectEqualStrings("[{\"i\":42}]", try task.await(io));
    }
    try std.testing.expectEqual(connection, pool.idle[0].?);
    try std.testing.expectEqualStrings("[{\"i\":42}]", try queryJson(&pool, io, arena, db_path, query));
}
