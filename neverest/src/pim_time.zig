//! Calendar wall times and portable TZif time-zone lookup. The system zone
//! database is used without changing the process environment or local TZ.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const DateTime = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    date_only: bool = false,
    offset: ?i32 = null,

    pub fn parse(value: []const u8) ?DateTime {
        const dashed = value.len >= 10 and value[4] == '-' and value[7] == '-';
        const date_len: usize = if (dashed) 10 else 8;
        if (value.len < date_len) return null;
        const month_start: usize = if (dashed) 5 else 4;
        const day_start: usize = if (dashed) 8 else 6;
        var time: DateTime = .{
            .year = digits(i32, value[0..4]) orelse return null,
            .month = digits(u8, value[month_start..][0..2]) orelse return null,
            .day = digits(u8, value[day_start..][0..2]) orelse return null,
        };
        if (!time.validDate()) return null;
        if (value.len == date_len) {
            time.date_only = true;
            return time;
        }
        if (value[date_len] != 'T' and value[date_len] != 't' and value[date_len] != ' ') return null;
        const rest = value[date_len + 1 ..];
        const separated = rest.len >= 8 and rest[2] == ':' and rest[5] == ':';
        const time_len: usize = if (separated) 8 else 6;
        if (rest.len < time_len) return null;
        time.hour = digits(u8, rest[0..2]) orelse return null;
        time.minute = digits(u8, if (separated) rest[3..5] else rest[2..4]) orelse return null;
        time.second = digits(u8, if (separated) rest[6..8] else rest[4..6]) orelse return null;
        if (time.hour > 23 or time.minute > 59 or time.second > 60) return null;
        var tail = rest[time_len..];
        if (tail.len > 0 and tail[0] == '.') {
            var end: usize = 1;
            while (end < tail.len and std.ascii.isDigit(tail[end])) : (end += 1) {}
            if (end == 1) return null;
            tail = tail[end..];
        }
        if (tail.len == 0) return time;
        if (std.ascii.eqlIgnoreCase(tail, "Z")) {
            time.offset = 0;
            return time;
        }
        time.offset = parseOffset(tail) orelse return null;
        return time;
    }

    fn validDate(self: DateTime) bool {
        return self.year >= 1 and self.year <= 9999 and self.month >= 1 and self.month <= 12 and self.day >= 1 and self.day <= daysInMonth(self.year, self.month);
    }

    pub fn wallSeconds(self: DateTime) i64 {
        var y: i64 = self.year;
        const m: i64 = self.month;
        if (m <= 2) y -= 1;
        const era = @divFloor(y, 400);
        const yoe = y - era * 400;
        const shifted_month = m + @as(i64, if (m > 2) -3 else 9);
        const doy = @divTrunc(153 * shifted_month + 2, 5) + self.day - 1;
        const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
        const days = era * 146097 + doe - 719468;
        return days * 86400 + @as(i64, self.hour) * 3600 + @as(i64, self.minute) * 60 + @min(self.second, 59);
    }

    pub fn unix(self: DateTime) i64 {
        return self.wallSeconds() - (self.offset orelse 0);
    }

    pub fn fromUnix(seconds: i64) DateTime {
        const days = @divFloor(seconds, 86400);
        const z = days + 719468;
        const era = @divFloor(z, 146097);
        const doe = z - era * 146097;
        const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
        const y = yoe + era * 400;
        const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
        const mp = @divTrunc(5 * doy + 2, 153);
        const month = mp + @as(i64, if (mp < 10) 3 else -9);
        const elapsed = @mod(seconds, 86400);
        return .{
            .year = @intCast(y + @as(i64, @intFromBool(month <= 2))),
            .month = @intCast(month),
            .day = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1),
            .hour = @intCast(@divTrunc(elapsed, 3600)),
            .minute = @intCast(@mod(@divTrunc(elapsed, 60), 60)),
            .second = @intCast(@mod(elapsed, 60)),
            .offset = 0,
        };
    }

    pub fn isoDate(self: DateTime, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(self.year)), self.month, self.day });
    }

    pub fn isoUtc(seconds: i64, arena: Allocator) ![]const u8 {
        const value = fromUnix(seconds);
        return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            @as(u32, @intCast(value.year)), value.month, value.day, value.hour, value.minute, value.second,
        });
    }

    pub fn icalDate(self: DateTime, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "{d:0>4}{d:0>2}{d:0>2}", .{ @as(u32, @intCast(self.year)), self.month, self.day });
    }

    pub fn ical(self: DateTime, arena: Allocator, utc: bool) ![]const u8 {
        if (self.date_only) return self.icalDate(arena);
        return std.fmt.allocPrint(arena, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}{s}", .{
            @as(u32, @intCast(self.year)), self.month, self.day, self.hour, self.minute, self.second, if (utc) "Z" else "",
        });
    }
};

fn digits(comptime T: type, raw: []const u8) ?T {
    if (raw.len == 0) return null;
    for (raw) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(T, raw, 10) catch null;
}

pub fn daysInMonth(year: i32, month: u8) u8 {
    const days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    return days[month - 1] + @intFromBool(month == 2 and leap);
}

pub fn parseOffset(raw: []const u8) ?i32 {
    if (raw.len < 5 or (raw[0] != '+' and raw[0] != '-')) return null;
    const colon = raw.len >= 6 and raw[3] == ':';
    const minute_start: usize = if (colon) 4 else 3;
    const end = minute_start + 2;
    if (raw.len < end) return null;
    const hours = digits(i32, raw[1..3]) orelse return null;
    const minutes = digits(i32, raw[minute_start..end]) orelse return null;
    const seconds = if (raw.len == end)
        0
    else if (raw.len == end + 2)
        digits(i32, raw[end..]) orelse return null
    else if (raw.len == end + 3 and raw[end] == ':')
        digits(i32, raw[end + 1 ..]) orelse return null
    else
        return null;
    if (hours > 23 or minutes > 59 or seconds > 59) return null;
    const sign: i32 = if (raw[0] == '+') 1 else -1;
    return sign * (hours * 3600 + minutes * 60 + seconds);
}

pub fn offsetText(arena: Allocator, offset: i32) ![]const u8 {
    const absolute = @abs(offset);
    const sign = if (offset < 0) "-" else "+";
    if (absolute % 60 != 0) return std.fmt.allocPrint(arena, "{s}{d:0>2}{d:0>2}{d:0>2}", .{ sign, absolute / 3600, (absolute % 3600) / 60, absolute % 60 });
    return std.fmt.allocPrint(arena, "{s}{d:0>2}{d:0>2}", .{ sign, absolute / 3600, (absolute % 3600) / 60 });
}

pub const ZoneInfo = struct { offset: i32, daylight: bool };
pub const Transition = struct { at: i64, info: u8 };

/// TZif v2+ records the rules beyond its last transition in a POSIX TZ
/// footer. Keep those rules so future calendar events do not lose DST.
pub const PosixZone = struct {
    standard: i32,
    daylight: ?i32 = null,
    start: ?Rule = null,
    end: ?Rule = null,

    pub const Rule = struct {
        date: union(enum) {
            month_weekday: struct { month: u8, week: u8, weekday: u8 },
            julian: u16,
            day: u16,
        },
        seconds: i32 = 2 * 3600,
        clock: enum { wall, standard, utc } = .wall,

        pub fn wallDate(self: Rule, year: i32) DateTime {
            const jan: DateTime = .{ .year = year, .month = 1, .day = 1 };
            const midnight = switch (self.date) {
                .month_weekday => |rule| blk: {
                    var first: DateTime = .{ .year = year, .month = rule.month, .day = 1 };
                    const weekday = @mod(@divFloor(first.wallSeconds(), 86400) + 4, 7);
                    const max_day = daysInMonth(year, rule.month);
                    var chosen = 1 + @mod(@as(i64, rule.weekday) - weekday, 7) + (@as(i64, rule.week) - 1) * 7;
                    if (chosen > max_day) chosen -= 7;
                    first.day = @intCast(chosen);
                    break :blk first.wallSeconds();
                },
                .julian => |day| jan.wallSeconds() + (@as(i64, day) - 1 + @intFromBool(day >= 60 and daysInMonth(year, 2) == 29)) * 86400,
                .day => |day| jan.wallSeconds() + @as(i64, day) * 86400,
            };
            return DateTime.fromUnix(midnight + self.seconds);
        }

        fn instant(self: Rule, year: i32, standard: i32, previous: i32) i64 {
            const offset = switch (self.clock) {
                .wall => previous,
                .standard => standard,
                .utc => 0,
            };
            return self.wallDate(year).wallSeconds() - offset;
        }
    };

    pub const Change = struct { at: i64, before: i32, after: ZoneInfo };

    pub fn changes(self: PosixZone, year: i32) ?[2]Change {
        const daylight = self.daylight orelse return null;
        const start = self.start orelse return null;
        const end = self.end orelse return null;
        return .{
            .{ .at = start.instant(year, self.standard, self.standard), .before = self.standard, .after = .{ .offset = daylight, .daylight = true } },
            .{ .at = end.instant(year, self.standard, daylight), .before = daylight, .after = .{ .offset = self.standard, .daylight = false } },
        };
    }

    fn at(self: PosixZone, seconds: i64) ZoneInfo {
        const year = DateTime.fromUnix(seconds).year;
        var info: ZoneInfo = .{ .offset = self.standard, .daylight = false };
        var latest: i64 = std.math.minInt(i64);
        for ([_]i32{ year - 1, year, year + 1 }) |candidate| {
            for (self.changes(candidate) orelse return info) |change| {
                if (change.at <= seconds and change.at >= latest) {
                    latest = change.at;
                    info = change.after;
                }
            }
        }
        return info;
    }

    fn parse(raw: []const u8) ?PosixZone {
        var parser: FooterParser = .{ .rest = raw };
        if (!parser.name()) return null;
        const standard = -(parser.clockTime(24) orelse return null);
        if (parser.rest.len == 0) return .{ .standard = standard };
        if (!parser.name()) return null;
        const daylight = if (parser.rest.len == 0 or parser.rest[0] == ',') standard + 3600 else -(parser.clockTime(24) orelse return null);
        if (!parser.take(',')) return null;
        const start = parser.rule() orelse return null;
        if (!parser.take(',')) return null;
        const end = parser.rule() orelse return null;
        if (parser.rest.len != 0) return null;
        return .{ .standard = standard, .daylight = daylight, .start = start, .end = end };
    }
};

const FooterParser = struct {
    rest: []const u8,

    fn take(self: *FooterParser, byte: u8) bool {
        if (self.rest.len == 0 or self.rest[0] != byte) return false;
        self.rest = self.rest[1..];
        return true;
    }

    fn name(self: *FooterParser) bool {
        if (self.take('<')) {
            const end = mem.findScalar(u8, self.rest, '>') orelse return false;
            if (end < 3) return false;
            self.rest = self.rest[end + 1 ..];
            return true;
        }
        var count: usize = 0;
        while (count < self.rest.len and std.ascii.isAlphabetic(self.rest[count])) : (count += 1) {}
        if (count < 3) return false;
        self.rest = self.rest[count..];
        return true;
    }

    fn number(self: *FooterParser, max: i32) ?i32 {
        var count: usize = 0;
        while (count < self.rest.len and std.ascii.isDigit(self.rest[count])) : (count += 1) {}
        if (count == 0) return null;
        const value = std.fmt.parseInt(i32, self.rest[0..count], 10) catch return null;
        if (value > max) return null;
        self.rest = self.rest[count..];
        return value;
    }

    fn clockTime(self: *FooterParser, max_hour: i32) ?i32 {
        const negative = self.take('-');
        if (!negative) _ = self.take('+');
        const hour = self.number(max_hour) orelse return null;
        var minute: i32 = 0;
        var second: i32 = 0;
        if (self.take(':')) {
            minute = self.number(59) orelse return null;
            if (self.take(':')) second = self.number(59) orelse return null;
        }
        return (if (negative) @as(i32, -1) else 1) * (hour * 3600 + minute * 60 + second);
    }

    fn rule(self: *FooterParser) ?PosixZone.Rule {
        var result: PosixZone.Rule = undefined;
        result.seconds = 2 * 3600;
        result.clock = .wall;
        if (self.take('M')) {
            const month = self.number(12) orelse return null;
            if (month == 0 or !self.take('.')) return null;
            const week = self.number(5) orelse return null;
            if (week == 0 or !self.take('.')) return null;
            const weekday = self.number(6) orelse return null;
            result.date = .{ .month_weekday = .{ .month = @intCast(month), .week = @intCast(week), .weekday = @intCast(weekday) } };
        } else if (self.take('J')) {
            const day = self.number(365) orelse return null;
            if (day == 0) return null;
            result.date = .{ .julian = @intCast(day) };
        } else {
            result.date = .{ .day = @intCast(self.number(365) orelse return null) };
        }
        if (self.take('/')) {
            result.seconds = self.clockTime(167) orelse return null;
            if (self.take('s')) {
                result.clock = .standard;
            } else if (self.take('u') or self.take('g') or self.take('z')) {
                result.clock = .utc;
            } else _ = self.take('w');
        }
        return result;
    }
};

pub const Zone = struct {
    types: []const ZoneInfo,
    transitions: []const Transition,
    future: ?PosixZone = null,

    pub fn load(arena: Allocator, io: Io, name: []const u8) !?Zone {
        if (name.len == 0 or name.len > 1024 or name[0] == '/') return null;
        var components = mem.splitScalar(u8, name, '/');
        while (components.next()) |part| {
            if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) return null;
            for (part) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and mem.findScalar(u8, "_+-", byte) == null) return null;
            }
        }
        for ([_][]const u8{ "/usr/share/zoneinfo", "/var/db/timezone/zoneinfo", "/etc/zoneinfo" }) |root| {
            const path = try std.fs.path.join(arena, &.{ root, name });
            const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.AccessDenied => continue,
                else => return err,
            };
            return parse(arena, bytes) catch |err| switch (err) {
                error.InvalidTimezone => null,
                else => return err,
            };
        }
        return null;
    }

    fn parse(arena: Allocator, bytes: []const u8) !Zone {
        var header = try Header.parse(bytes, 0);
        var start: usize = 44;
        var width: usize = 4;
        if (header.version != 0) {
            const next = start + try header.blockSize(width);
            header = try Header.parse(bytes, next);
            start = next + 44;
            width = 8;
        }
        const end = start + try header.blockSize(width);
        if (end > bytes.len or header.types == 0 or header.types > 256) return error.InvalidTimezone;
        const transition_bytes_end = start + header.times * width;
        const type_start = transition_bytes_end + header.times;
        const types = try arena.alloc(ZoneInfo, header.types);
        for (types, 0..) |*info, index| {
            const offset = type_start + index * 6;
            info.* = .{ .offset = mem.readInt(i32, bytes[offset..][0..4], .big), .daylight = bytes[offset + 4] != 0 };
            if (info.offset < -86400 or info.offset > 86400) return error.InvalidTimezone;
        }
        const transitions = try arena.alloc(Transition, header.times);
        for (transitions, 0..) |*transition, index| {
            const offset = start + index * width;
            const transition_time = if (width == 8) mem.readInt(i64, bytes[offset..][0..8], .big) else @as(i64, mem.readInt(i32, bytes[offset..][0..4], .big));
            const info = bytes[transition_bytes_end + index];
            if (info >= types.len or (index > 0 and transition_time <= transitions[index - 1].at)) return error.InvalidTimezone;
            transition.* = .{ .at = transition_time, .info = info };
        }
        const future = if (width == 8 and end < bytes.len and bytes[end] == '\n') blk: {
            const footer = bytes[end + 1 ..];
            const newline = mem.findScalar(u8, footer, '\n') orelse break :blk null;
            break :blk PosixZone.parse(footer[0..newline]);
        } else null;
        return .{ .types = types, .transitions = transitions, .future = future };
    }

    pub fn at(self: Zone, seconds: i64) ZoneInfo {
        if (self.future) |future| {
            if (self.transitions.len == 0 or seconds > self.transitions[self.transitions.len - 1].at) return future.at(seconds);
        }
        var lo: usize = 0;
        var hi = self.transitions.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.transitions[mid].at <= seconds) lo = mid + 1 else hi = mid;
        }
        return self.types[if (lo == 0) 0 else self.transitions[lo - 1].info];
    }

    pub fn wall(self: Zone, utc: i64) DateTime {
        var result = DateTime.fromUnix(utc + self.at(utc).offset);
        result.offset = null;
        return result;
    }

    pub fn instant(self: Zone, local: DateTime) i64 {
        const wall_seconds = local.wallSeconds();
        var earliest: ?i64 = null;
        for (self.types) |info| {
            const candidate = wall_seconds - info.offset;
            if (self.at(candidate).offset == info.offset) earliest = if (earliest) |old| @min(old, candidate) else candidate;
        }
        if (self.future) |future| {
            for ([_]i32{ future.standard, future.daylight orelse future.standard }) |offset| {
                const candidate = wall_seconds - offset;
                if (self.at(candidate).offset == offset) earliest = if (earliest) |old| @min(old, candidate) else candidate;
            }
        }
        // RFC 5545 uses the offset before a skipped local time. A repeated
        // time uses its first occurrence.
        if (earliest) |value| return value;
        for (self.transitions, 0..) |transition, index| {
            const before = if (index == 0) self.types[0] else self.types[self.transitions[index - 1].info];
            const after = self.types[transition.info];
            if (wall_seconds >= transition.at + before.offset and wall_seconds < transition.at + after.offset) return wall_seconds - before.offset;
        }
        if (self.future) |future| {
            for ([_]i32{ local.year - 1, local.year, local.year + 1 }) |year| {
                for (future.changes(year) orelse break) |change| {
                    if (self.transitions.len != 0 and change.at <= self.transitions[self.transitions.len - 1].at) continue;
                    if (wall_seconds >= change.at + change.before and wall_seconds < change.at + change.after.offset) return wall_seconds - change.before;
                }
            }
        }
        return wall_seconds - self.at(wall_seconds).offset;
    }
};

const Header = struct {
    version: u8,
    utc: usize,
    standard: usize,
    leaps: usize,
    times: usize,
    types: usize,
    chars: usize,

    fn parse(bytes: []const u8, start: usize) !Header {
        if (start > bytes.len or bytes.len - start < 44 or !mem.eql(u8, bytes[start..][0..4], "TZif")) return error.InvalidTimezone;
        const header = bytes[start..][0..44];
        if (header[4] != 0 and header[4] != '2' and header[4] != '3' and header[4] != '4') return error.InvalidTimezone;
        return .{
            .version = header[4],
            .utc = mem.readInt(u32, header[20..24], .big),
            .standard = mem.readInt(u32, header[24..28], .big),
            .leaps = mem.readInt(u32, header[28..32], .big),
            .times = mem.readInt(u32, header[32..36], .big),
            .types = mem.readInt(u32, header[36..40], .big),
            .chars = mem.readInt(u32, header[40..44], .big),
        };
    }

    fn blockSize(self: Header, width: usize) !usize {
        const size = self.times * (width + 1) + self.types * 6 + self.chars + self.leaps * (width + 4) + self.standard + self.utc;
        if (size > 4 * 1024 * 1024) return error.InvalidTimezone;
        return size;
    }
};

test "calendar time conversions preserve all day, time zones and pre-epoch values" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const epoch = DateTime.parse("1970-01-01T01:30:00+01:30").?;
    try std.testing.expectEqual(@as(i64, 0), epoch.unix());
    try std.testing.expectEqualStrings("1969-12-31T23:59:59Z", try DateTime.isoUtc(-1, arena));
    try std.testing.expectEqualStrings("20261230", try DateTime.parse("2026-12-30").?.ical(arena, false));
    try std.testing.expect(DateTime.parse("20260229") == null);
    const zone = (try Zone.load(arena, std.testing.io, "America/New_York")) orelse return error.SkipZigTest;
    const summer = DateTime.parse("2026-07-01T14:00:00Z").?.unix();
    const winter = DateTime.parse("2026-12-01T15:00:00Z").?.unix();
    try std.testing.expectEqualStrings("20260701T100000", try zone.wall(summer).ical(arena, false));
    try std.testing.expectEqualStrings("20261201T100000", try zone.wall(winter).ical(arena, false));
    try std.testing.expectEqual(summer, zone.instant(DateTime.parse("20260701T100000").?));
}

test "TZif POSIX tail handles future northern and southern daylight changes" {
    const summer = DateTime.parse("2070-07-01T12:00:00Z").?.unix();
    const winter = DateTime.parse("2070-01-01T12:00:00Z").?.unix();
    const north = PosixZone.parse("EST5EDT,M3.2.0,M11.1.0").?;
    try std.testing.expectEqual(@as(i32, -4 * 3600), north.at(summer).offset);
    try std.testing.expectEqual(@as(i32, -5 * 3600), north.at(winter).offset);
    const south = PosixZone.parse("AEST-10AEDT,M10.1.0,M4.1.0/3").?;
    try std.testing.expectEqual(@as(i32, 10 * 3600), south.at(summer).offset);
    try std.testing.expectEqual(@as(i32, 11 * 3600), south.at(winter).offset);
    const zone: Zone = .{ .types = &.{.{ .offset = -5 * 3600, .daylight = false }}, .transitions = &.{}, .future = north };
    const gap = DateTime.parse("2070-03-09T02:30:00").?;
    try std.testing.expectEqual(DateTime.parse("2070-03-09T07:30:00Z").?.unix(), zone.instant(gap));
}
