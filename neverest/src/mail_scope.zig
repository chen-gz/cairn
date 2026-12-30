//! Legacy Neverest mail date scopes, expressed as UTC seconds in storage-v1.
const std = @import("std");
const himalaya = @import("himalaya");
const time = @import("pim_time.zig");
const calendar = @import("pim_calendar.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Io = std.Io;

pub const Scope = struct {
    since: ?[]const u8 = null,

    pub fn fromConfig(config: himalaya.config.Config, arena: Allocator, io: Io, account: []const u8) !Scope {
        const raw = config.raw(arena, account, "mail.filter.since") orelse return .{};
        const value = himalaya.toml_util.decodeScalar(arena, raw) orelse return error.InvalidMailScope;
        return .{ .since = try resolveSince(arena, value, Io.Clock.real.now(io).toSeconds()) };
    }

    /// Unknown Date headers are in scope, as in the pimdir sync contract.
    /// A canonical Date is compared to the inclusive UTC floor.
    pub fn contains(self: Scope, date: ?[]const u8) bool {
        const floor = self.since orelse return true;
        const value = date orelse return true;
        if (!canonicalInstant(value)) return true;
        return mem.order(u8, value, floor) != .lt;
    }

    pub fn containsHeader(self: Scope, arena: Allocator, date_header: []const u8) !bool {
        if (self.since == null) return true;
        return self.contains(try himalaya.mail.dateInstant(arena, date_header));
    }

    pub fn containsBody(self: Scope, arena: Allocator, raw: []const u8) !bool {
        if (self.since == null) return true;
        const headers = try himalaya.mime.parseHeaders(arena, himalaya.mime.splitHeaderAndBody(raw).headers);
        return self.containsHeader(arena, himalaya.mime.findHeader(headers, "Date") orelse "");
    }

    /// IMAP compares calendar dates in the sender's own time zone. Search
    /// from the preceding UTC day and verify the exact Date header locally.
    pub fn imapDay(self: Scope, arena: Allocator) ![]const u8 {
        const floor = time.DateTime.parse(self.since orelse return error.InvalidMailScope) orelse return error.InvalidMailScope;
        const earliest = (time.DateTime{ .year = 1, .month = 1, .day = 1 }).unix();
        const day = time.DateTime.fromUnix(@max(earliest, floor.unix() - 86400));
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        return std.fmt.allocPrint(arena, "{d}-{s}-{d:0>4}", .{ day.day, months[day.month - 1], @as(u32, @intCast(day.year)) });
    }
};

fn canonicalInstant(value: []const u8) bool {
    return value.len == 20 and value[4] == '-' and value[7] == '-' and value[10] == 'T' and value[13] == ':' and value[16] == ':' and value[19] == 'Z' and time.DateTime.parse(value) != null;
}

fn rfc3339(value: []const u8) ?time.DateTime {
    if (value.len < 20 or value[4] != '-' or value[7] != '-' or (value[10] != 'T' and value[10] != 't' and value[10] != ' ') or value[13] != ':' or value[16] != ':') return null;
    var index: usize = 19;
    if (value[index] == '.') {
        index += 1;
        const start = index;
        while (index < value.len and std.ascii.isDigit(value[index])) : (index += 1) {}
        if (index == start) return null;
    }
    const zone = value[index..];
    if (!(std.ascii.eqlIgnoreCase(zone, "Z") or (zone.len == 6 and (zone[0] == '+' or zone[0] == '-') and zone[3] == ':'))) return null;
    return time.DateTime.parse(value);
}

/// A calendar date is midnight UTC. Relative days, weeks, months and years
/// start at the current UTC day so a run's coverage stays stable that day.
pub fn resolveSince(arena: Allocator, raw: []const u8, now: i64) ![]const u8 {
    const value = mem.trim(u8, raw, " \t\r\n");
    const floor: i64 = blk: {
        if (rfc3339(value)) |instant| break :blk instant.unix();
        if (value.len == 10 and value[4] == '-' and value[7] == '-') {
            const date = time.DateTime.parse(value) orelse return error.InvalidMailScope;
            break :blk date.unix();
        }
        var index: usize = 0;
        while (index < value.len and std.ascii.isDigit(value[index])) : (index += 1) {}
        if (index == 0) return error.InvalidMailScope;
        const count: i64 = std.fmt.parseInt(u32, value[0..index], 10) catch return error.InvalidMailScope;
        const unit = mem.trim(u8, value[index..], " \t\r\n");
        const today = time.DateTime.fromUnix(@divFloor(now, 86400) * 86400);
        for ([_]struct { names: []const []const u8, months: bool, multiplier: i64 }{
            .{ .names = &.{ "d", "day", "days" }, .months = false, .multiplier = 1 },
            .{ .names = &.{ "w", "week", "weeks" }, .months = false, .multiplier = 7 },
            .{ .names = &.{ "mo", "month", "months" }, .months = true, .multiplier = 1 },
            .{ .names = &.{ "y", "year", "years" }, .months = true, .multiplier = 12 },
        }) |entry| {
            for (entry.names) |name| if (std.ascii.eqlIgnoreCase(unit, name)) {
                const date = if (entry.months) calendar.addMonths(today, -count * entry.multiplier) else calendar.addDays(today, -count * entry.multiplier);
                break :blk (date catch return error.InvalidMailScope).unix();
            };
        }
        return error.InvalidMailScope;
    };
    const min = (time.DateTime{ .year = 1, .month = 1, .day = 1 }).unix();
    const max = (time.DateTime{ .year = 9999, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 }).unix();
    if (floor < min or floor > max) return error.InvalidMailScope;
    return time.DateTime.isoUtc(floor, arena);
}

test "legacy scope dates and relative durations normalize to UTC" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const now = time.DateTime.parse("2026-10-07T15:42:10+02:00").?.unix();
    const cases = [_]struct { input: []const u8, result: []const u8 }{
        .{ .input = "30d", .result = "2026-09-07T00:00:00Z" },
        .{ .input = " 30 days ", .result = "2026-09-07T00:00:00Z" },
        .{ .input = "2w", .result = "2026-09-23T00:00:00Z" },
        .{ .input = "6mo", .result = "2026-04-07T00:00:00Z" },
        .{ .input = "1y", .result = "2025-10-07T00:00:00Z" },
        .{ .input = "0d", .result = "2026-10-07T00:00:00Z" },
        .{ .input = "2026-01-01", .result = "2026-01-01T00:00:00Z" },
        .{ .input = "2026-01-01T10:00:00.123+02:00", .result = "2026-01-01T08:00:00Z" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.result, try resolveSince(arena, case.input, now));
    try std.testing.expectEqualStrings("2024-02-29T00:00:00Z", try resolveSince(arena, "1mo", time.DateTime.parse("2024-03-31").?.unix()));
    for ([_][]const u8{ "30m", "soon", "", "4294967295 years", "2026-02-30", "2026-01-01T10:00:00" }) |bad| try std.testing.expectError(error.InvalidMailScope, resolveSince(arena, bad, now));
    const scope: Scope = .{ .since = "2026-01-01T08:00:00Z" };
    try std.testing.expect(try scope.containsHeader(arena, "Thu, 1 Jan 2026 10:00:00 +0200"));
    try std.testing.expect(!try scope.containsHeader(arena, "Thu, 1 Jan 2026 09:59:59 +0200"));
    try std.testing.expect(try scope.containsHeader(arena, "broken Date"));
    try std.testing.expect(scope.contains(null));
    try std.testing.expectEqualStrings("31-Dec-2025", try scope.imapDay(arena));
}
