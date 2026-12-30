//! Bound SQLite statements for the pimdir producer. Never opens a nonexistent store for writing.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Sqlite = opaque {};
const SqliteStatement = opaque {};
const c = struct {
    extern "c" fn sqlite3_open_v2([*:0]const u8, *?*Sqlite, c_int, ?[*:0]const u8) c_int;
    extern "c" fn sqlite3_close_v2(*Sqlite) c_int;
    extern "c" fn sqlite3_busy_timeout(*Sqlite, c_int) c_int;
    extern "c" fn sqlite3_exec(*Sqlite, [*:0]const u8, ?*const anyopaque, ?*anyopaque, ?*?[*:0]u8) c_int;
    extern "c" fn sqlite3_prepare_v2(*Sqlite, [*]const u8, c_int, *?*SqliteStatement, ?*?[*]const u8) c_int;
    extern "c" fn sqlite3_finalize(*SqliteStatement) c_int;
    extern "c" fn sqlite3_bind_text(*SqliteStatement, c_int, [*]const u8, c_int, ?*const anyopaque) c_int;
    extern "c" fn sqlite3_bind_int64(*SqliteStatement, c_int, i64) c_int;
    extern "c" fn sqlite3_bind_null(*SqliteStatement, c_int) c_int;
    extern "c" fn sqlite3_step(*SqliteStatement) c_int;
    extern "c" fn sqlite3_column_type(*SqliteStatement, c_int) c_int;
    extern "c" fn sqlite3_column_text(*SqliteStatement, c_int) ?[*]const u8;
    extern "c" fn sqlite3_column_bytes(*SqliteStatement, c_int) c_int;
    extern "c" fn sqlite3_column_int64(*SqliteStatement, c_int) i64;
    extern "c" fn sqlite3_last_insert_rowid(*Sqlite) i64;
    extern "c" fn sqlite3_changes(*Sqlite) c_int;
    extern "c" fn sqlite3_errmsg(*Sqlite) [*:0]const u8;
};

pub const Value = union(enum) { text: []const u8, integer: i64, null_value };
pub const Error = error{ SqliteFailed, StoreBusy, StoreVersion, OutOfMemory };
const SQLITE_ROW = 100;
const SQLITE_DONE = 101;

fn check(rc: c_int) Error!void {
    return switch (rc & 0xff) {
        0 => {},
        5, 6 => error.StoreBusy,
        else => error.SqliteFailed,
    };
}

pub const Db = struct {
    handle: *Sqlite,

    pub fn open(arena: Allocator, path: []const u8, writable: bool) Error!Db {
        const terminated = try arena.dupeSentinel(u8, path, 0);
        var handle: ?*Sqlite = null;
        const result = c.sqlite3_open_v2(terminated, &handle, (if (writable) @as(c_int, 2) else 1) | 0x8000, null);
        if (result != 0) {
            if (handle) |h| _ = c.sqlite3_close_v2(h);
            try check(result);
        }
        const db: Db = .{ .handle = handle orelse return error.SqliteFailed };
        errdefer db.close();
        try check(c.sqlite3_busy_timeout(db.handle, 5000));
        try db.exec("PRAGMA foreign_keys=ON; PRAGMA trusted_schema=OFF;");
        if (!writable) try db.exec("PRAGMA query_only=ON;");
        return db;
    }

    pub fn close(self: Db) void {
        _ = c.sqlite3_close_v2(self.handle);
    }

    pub fn exec(self: Db, sql: [:0]const u8) Error!void {
        const result = c.sqlite3_exec(self.handle, sql, null, null, null);
        if (result != 0) {
            std.log.debug("pimdir SQLite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            try check(result);
        }
    }

    pub fn prepare(self: Db, sql: []const u8, params: []const Value) Error!Statement {
        if (sql.len > std.math.maxInt(c_int)) return error.SqliteFailed;
        var statement: ?*SqliteStatement = null;
        const rc = c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &statement, null);
        if (rc != 0) {
            std.log.debug("pimdir SQLite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            try check(rc);
        }
        const stmt: Statement = .{ .handle = statement orelse return error.SqliteFailed };
        errdefer stmt.close();
        for (params, 1..) |param, i| {
            const index: c_int = @intCast(i);
            switch (param) {
                .text => |v| {
                    if (v.len > std.math.maxInt(c_int)) return error.SqliteFailed;
                    // SQLite copies the input, so binding a temporary string is safe.
                    try check(c.sqlite3_bind_text(stmt.handle, index, v.ptr, @intCast(v.len), @ptrFromInt(std.math.maxInt(usize))));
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

    pub fn close(self: Statement) void {
        _ = c.sqlite3_finalize(self.handle);
    }
    pub fn next(self: Statement) Error!bool {
        const rc = c.sqlite3_step(self.handle);
        if (rc == SQLITE_ROW) return true;
        if (rc == SQLITE_DONE) return false;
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
};

pub fn seedTestDatabase(arena: Allocator, path: []const u8, sql: [:0]const u8) !void {
    if (!@import("builtin").is_test) @compileError("test-only database initialization");
    var handle: ?*Sqlite = null;
    try check(c.sqlite3_open_v2(try arena.dupeSentinel(u8, path, 0), &handle, 2 | 4, null));
    const db: Db = .{ .handle = handle orelse return error.SqliteFailed };
    defer db.close();
    try db.exec(sql);
}
