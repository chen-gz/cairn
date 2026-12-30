//! Bound SQLite statements for the pimdir producer. Never opens a nonexistent store for writing.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const Sqlite = opaque {};
pub const SqliteStatement = opaque {};
const c = struct {
    extern "c" fn sqlite3_open_v2([*:0]const u8, *?*Sqlite, c_int, ?[*:0]const u8) c_int;
    extern "c" fn sqlite3_close_v2(*Sqlite) c_int;
    extern "c" fn sqlite3_busy_handler(*Sqlite, ?*const fn (?*anyopaque, c_int) callconv(.c) c_int, ?*anyopaque) c_int;
    extern "c" fn sqlite3_progress_handler(*Sqlite, c_int, ?*const fn (?*anyopaque) callconv(.c) c_int, ?*anyopaque) void;
    extern "c" fn sqlite3_get_autocommit(*Sqlite) c_int;
    extern "c" fn sqlite3_exec(*Sqlite, [*:0]const u8, ?*const anyopaque, ?*anyopaque, ?*?[*:0]u8) c_int;
    extern "c" fn sqlite3_prepare_v2(*Sqlite, [*]const u8, c_int, *?*SqliteStatement, ?*?[*]const u8) c_int;
    extern "c" fn sqlite3_finalize(*SqliteStatement) c_int;
    extern "c" fn sqlite3_bind_text(*SqliteStatement, c_int, [*]const u8, c_int, ?*const anyopaque) c_int;
    extern "c" fn sqlite3_bind_blob(*SqliteStatement, c_int, [*]const u8, c_int, ?*const anyopaque) c_int;
    extern "c" fn sqlite3_bind_int64(*SqliteStatement, c_int, i64) c_int;
    extern "c" fn sqlite3_bind_null(*SqliteStatement, c_int) c_int;
    extern "c" fn sqlite3_step(*SqliteStatement) c_int;
    extern "c" fn sqlite3_column_type(*SqliteStatement, c_int) c_int;
    extern "c" fn sqlite3_column_text(*SqliteStatement, c_int) ?[*]const u8;
    extern "c" fn sqlite3_column_blob(*SqliteStatement, c_int) ?[*]const u8;
    extern "c" fn sqlite3_column_bytes(*SqliteStatement, c_int) c_int;
    extern "c" fn sqlite3_column_int64(*SqliteStatement, c_int) i64;
    extern "c" fn sqlite3_last_insert_rowid(*Sqlite) i64;
    extern "c" fn sqlite3_changes(*Sqlite) c_int;
    extern "c" fn sqlite3_errmsg(*Sqlite) [*:0]const u8;
};

pub const Value = union(enum) { text: []const u8, blob: []const u8, integer: i64, null_value };
pub const Error = error{ SqliteFailed, StoreBusy, StoreVersion, OutOfMemory, Canceled };
const SQLITE_ROW = 100;
const SQLITE_DONE = 101;

fn check(rc: c_int) Error!void {
    return switch (rc & 0xff) {
        0 => {},
        5, 6 => error.StoreBusy,
        else => error.SqliteFailed,
    };
}

/// Installed while an Io task owns a SQLite connection. The C callbacks
/// execute on that task and observe its cancellation and lock-wait budget.
pub const QueryControl = struct {
    io: Io,
    canceled: bool = false,
    busy_started: ?Io.Timestamp = null,

    const busy_timeout_ms: i64 = 5000;
    const progress_interval: c_int = 1000;

    pub fn check(self: *QueryControl) Io.Cancelable!void {
        if (self.canceled) return error.Canceled;
        Io.checkCancel(self.io) catch |err| {
            self.canceled = true;
            return err;
        };
    }

    fn progress(context: ?*anyopaque) callconv(.c) c_int {
        const self: *QueryControl = @ptrCast(@alignCast(context.?));
        self.check() catch return 1;
        return 0;
    }

    fn busy(context: ?*anyopaque, attempt: c_int) callconv(.c) c_int {
        const self: *QueryControl = @ptrCast(@alignCast(context.?));
        self.check() catch return 0;
        if (attempt == 0 or self.busy_started == null) {
            self.busy_started = Io.Timestamp.now(self.io, .awake);
        }
        const remaining = busy_timeout_ms - self.busy_started.?.untilNow(self.io, .awake).toMilliseconds();
        if (remaining <= 0) return 0;
        const delay_ms = @min(50, (@as(i64, attempt) + 1) * 5);
        Io.sleep(self.io, .fromMilliseconds(@min(delay_ms, remaining)), .awake) catch {
            self.canceled = true;
            return 0;
        };
        return 1;
    }

    pub fn install(self: *QueryControl, db: *Sqlite) error{ SqliteFailed, Canceled }!void {
        try self.check();
        if (c.sqlite3_busy_handler(db, busy, self) != 0) return error.SqliteFailed;
        c.sqlite3_progress_handler(db, progress_interval, progress, self);
    }

    pub fn uninstall(db: *Sqlite) void {
        c.sqlite3_progress_handler(db, 0, null, null);
        _ = c.sqlite3_busy_handler(db, null, null);
    }
};

pub const Db = struct {
    handle: *Sqlite,
    io: Io,

    pub fn open(io: Io, arena: Allocator, path: []const u8, writable: bool) Error!Db {
        try Io.checkCancel(io);
        const terminated = try arena.dupeSentinel(u8, path, 0);
        defer arena.free(terminated);
        var handle: ?*Sqlite = null;
        const result = c.sqlite3_open_v2(terminated, &handle, (if (writable) @as(c_int, 2) else 1) | 0x8000, null);
        if (result != 0) {
            if (handle) |h| _ = c.sqlite3_close_v2(h);
            try check(result);
        }
        const db: Db = .{ .handle = handle orelse return error.SqliteFailed, .io = io };
        errdefer db.close();
        try db.exec("PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF;");
        if (!writable) try db.exec("PRAGMA query_only=ON;");
        return db;
    }

    pub fn close(self: Db) void {
        _ = c.sqlite3_close_v2(self.handle);
    }

    pub fn exec(self: Db, sql: [:0]const u8) Error!void {
        var control: QueryControl = .{ .io = self.io };
        try control.install(self.handle);
        defer QueryControl.uninstall(self.handle);
        const result = c.sqlite3_exec(self.handle, sql, null, null, null);
        if (result != 0) {
            if (control.canceled) return error.Canceled;
            std.log.debug("pimdir SQLite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            try check(result);
        }
    }

    /// Transaction cleanup must run even after the task has been canceled.
    /// SQLite may already have rolled back an interrupted write.
    pub fn rollback(self: Db) void {
        if (c.sqlite3_get_autocommit(self.handle) != 0) return;
        const result = c.sqlite3_exec(self.handle, "ROLLBACK;", null, null, null);
        if (result != 0) {
            std.log.warn("pimdir SQLite rollback: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
        }
    }

    pub fn prepare(self: Db, sql: []const u8, params: []const Value) Error!Statement {
        if (sql.len > std.math.maxInt(c_int)) return error.SqliteFailed;
        var control: QueryControl = .{ .io = self.io };
        try control.install(self.handle);
        defer QueryControl.uninstall(self.handle);
        var statement: ?*SqliteStatement = null;
        const rc = c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &statement, null);
        if (rc != 0) {
            if (statement) |stmt| _ = c.sqlite3_finalize(stmt);
            if (control.canceled) return error.Canceled;
            std.log.debug("pimdir SQLite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            try check(rc);
        }
        const stmt: Statement = .{ .handle = statement orelse return error.SqliteFailed, .db = self };
        errdefer stmt.close();
        for (params, 1..) |param, i| {
            const index: c_int = @intCast(i);
            switch (param) {
                .text => |v| {
                    if (v.len > std.math.maxInt(c_int)) return error.SqliteFailed;
                    // SQLite copies the input, so binding a temporary string is safe.
                    try check(c.sqlite3_bind_text(stmt.handle, index, v.ptr, @intCast(v.len), @ptrFromInt(std.math.maxInt(usize))));
                },
                .blob => |v| {
                    if (v.len > std.math.maxInt(c_int)) return error.SqliteFailed;
                    try check(c.sqlite3_bind_blob(stmt.handle, index, v.ptr, @intCast(v.len), @ptrFromInt(std.math.maxInt(usize))));
                },
                .integer => |v| try check(c.sqlite3_bind_int64(stmt.handle, index, v)),
                .null_value => try check(c.sqlite3_bind_null(stmt.handle, index)),
            }
        }
        return stmt;
    }

    pub fn run(self: Db, sql: []const u8, params: []const Value) Error!void {
        const stmt = try self.prepare(sql, params);
        defer stmt.close();
        if (try stmt.next()) return error.SqliteFailed;
    }

    pub fn lastRow(self: Db) i64 {
        return c.sqlite3_last_insert_rowid(self.handle);
    }
    pub fn changes(self: Db) c_int {
        return c.sqlite3_changes(self.handle);
    }
};

pub const Statement = struct {
    handle: *SqliteStatement,
    db: Db,

    pub fn close(self: Statement) void {
        _ = c.sqlite3_finalize(self.handle);
    }
    pub fn next(self: Statement) Error!bool {
        var control: QueryControl = .{ .io = self.db.io };
        try control.install(self.db.handle);
        defer QueryControl.uninstall(self.db.handle);
        const rc = c.sqlite3_step(self.handle);
        if (rc == SQLITE_ROW) return true;
        if (rc == SQLITE_DONE) return false;
        if (control.canceled) return error.Canceled;
        try check(rc);
        return error.SqliteFailed;
    }
    pub fn int(self: Statement, index: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, index);
    }
    pub fn optionalText(self: Statement, arena: Allocator, index: c_int) Error!?[]const u8 {
        if (c.sqlite3_column_type(self.handle, index) == 5) return null;
        const bytes = c.sqlite3_column_text(self.handle, index) orelse return error.OutOfMemory;
        return try arena.dupe(u8, bytes[0..@intCast(c.sqlite3_column_bytes(self.handle, index))]);
    }
    pub fn text(self: Statement, arena: Allocator, index: c_int) Error![]const u8 {
        return (try self.optionalText(arena, index)) orelse error.SqliteFailed;
    }

    pub fn optionalBlob(self: Statement, arena: Allocator, index: c_int) Error!?[]const u8 {
        if (c.sqlite3_column_type(self.handle, index) == 5) return null;
        const len = c.sqlite3_column_bytes(self.handle, index);
        if (len == 0) return &.{};
        const bytes = c.sqlite3_column_blob(self.handle, index) orelse return error.OutOfMemory;
        return try arena.dupe(u8, bytes[0..@intCast(len)]);
    }
};

pub fn seedTestDatabase(arena: Allocator, path: []const u8, sql: [:0]const u8) !void {
    if (!@import("builtin").is_test) @compileError("test-only database initialization");
    const terminated = try arena.dupeSentinel(u8, path, 0);
    defer arena.free(terminated);
    var handle: ?*Sqlite = null;
    const result = c.sqlite3_open_v2(terminated, &handle, 2 | 4, null);
    if (result != 0) {
        if (handle) |h| _ = c.sqlite3_close_v2(h);
        try check(result);
    }
    const db: Db = .{ .handle = handle orelse return error.SqliteFailed, .io = std.testing.io };
    defer db.close();
    try db.exec(sql);
}

test "SQLite producer cancels a contended write and retries after unlocking" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    defer arena.free(root);
    const path = try std.fs.path.join(arena, &.{ root, "test.db" });
    defer arena.free(path);
    try seedTestDatabase(arena, path, "PRAGMA journal_mode=WAL; CREATE TABLE t (i INTEGER); INSERT INTO t VALUES (1);");
    const writer = try Db.open(io, arena, path, true);
    defer writer.close();
    const contender = try Db.open(io, arena, path, true);
    defer contender.close();
    try writer.exec("BEGIN IMMEDIATE;");
    defer writer.rollback();

    const Runner = struct {
        fn run(db: Db, started: *Io.Event) Error!void {
            started.set(db.io);
            try db.exec("BEGIN IMMEDIATE;");
            defer db.rollback();
            try db.run("UPDATE t SET i=i+?1", &.{.{ .integer = 1 }});
            try db.exec("COMMIT;");
        }
    };
    {
        var started: Io.Event = .unset;
        var task = try Io.concurrent(io, Runner.run, .{ contender, &started });
        defer task.cancel(io) catch {};
        try started.wait(io);
        try Io.sleep(io, .fromMilliseconds(50), .awake);
        const start = Io.Timestamp.now(io, .awake);
        try std.testing.expectError(error.Canceled, task.cancel(io));
        try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);
        try std.testing.expect(c.sqlite3_get_autocommit(contender.handle) != 0);
    }
    {
        var started: Io.Event = .unset;
        var task = try Io.concurrent(io, Runner.run, .{ contender, &started });
        defer task.cancel(io) catch {};
        try started.wait(io);
        try Io.sleep(io, .fromMilliseconds(50), .awake);
        try writer.exec("COMMIT;");
        try task.await(io);
    }
    const stmt = try writer.prepare("SELECT i FROM t", &.{});
    defer stmt.close();
    try std.testing.expect(try stmt.next());
    try std.testing.expectEqual(@as(i64, 2), stmt.int(0));
}

test "SQLite producer cancels long statements and rolls back the transaction" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    defer arena.free(root);
    const path = try std.fs.path.join(arena, &.{ root, "test.db" });
    defer arena.free(path);
    try seedTestDatabase(arena, path, "CREATE TABLE t (i INTEGER); INSERT INTO t VALUES (1);");
    const db = try Db.open(io, arena, path, true);
    defer db.close();

    const Runner = struct {
        fn run(connection: Db, started: *Io.Event, write: bool) Error!void {
            try connection.exec("BEGIN IMMEDIATE;");
            defer connection.rollback();
            try connection.exec("UPDATE t SET i=2;");
            const statement = try connection.prepare(
                if (write)
                    "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<1000000000) UPDATE t SET i=(SELECT sum(x) FROM n)"
                else
                    "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<1000000000) SELECT sum(x) FROM n",
                &.{},
            );
            defer statement.close();
            started.set(connection.io);
            _ = try statement.next();
            try connection.exec("COMMIT;");
        }
    };
    for ([_]bool{ false, true }) |write| {
        var started: Io.Event = .unset;
        var task = try Io.concurrent(io, Runner.run, .{ db, &started, write });
        defer task.cancel(io) catch {};
        try started.wait(io);
        try Io.sleep(io, .fromMilliseconds(50), .awake);
        const start = Io.Timestamp.now(io, .awake);
        try std.testing.expectError(error.Canceled, task.cancel(io));
        try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);
        try std.testing.expect(c.sqlite3_get_autocommit(db.handle) != 0);

        const stmt = try db.prepare("SELECT i FROM t", &.{});
        defer stmt.close();
        try std.testing.expect(try stmt.next());
        try std.testing.expectEqual(@as(i64, 1), stmt.int(0));
    }
    try db.exec("UPDATE t SET i=3;");
    try std.testing.expectEqual(@as(c_int, 1), db.changes());
}
