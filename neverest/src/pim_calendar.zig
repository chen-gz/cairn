//! Calendar boundary projection and self-contained IANA VTIMEZONE components.
//! Shared by connectors that expose structured events instead of iCalendar.
const std = @import("std");
const time = @import("pim_time.zig");
const format = @import("pim_format.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const Boundary = struct {
    value: time.DateTime,
    tzid: ?[]const u8 = null,
    zone: ?time.Zone = null,
    floating: bool = false,

    pub fn write(self: Boundary, doc: *format.Document, name: []const u8) !void {
        const head = if (self.value.date_only)
            try std.fmt.allocPrint(doc.arena, "{s};VALUE=DATE", .{name})
        else if (self.tzid) |tzid|
            try std.fmt.allocPrint(doc.arena, "{s};TZID={s}", .{ name, try parameter(doc.arena, tzid) })
        else
            name;
        try doc.raw(head, try self.value.ical(doc.arena, !self.value.date_only and self.tzid == null and !self.floating));
    }

    pub fn instant(self: Boundary) i64 {
        return if (self.zone) |zone| zone.instant(self.value) else self.value.unix();
    }

    pub fn inZone(self: Boundary, seconds: i64) Boundary {
        var result = self;
        result.value = if (self.zone) |zone| zone.wall(seconds) else time.DateTime.fromUnix(seconds);
        result.value.date_only = self.value.date_only;
        return result;
    }
};

pub fn isUtc(name: []const u8) bool {
    for ([_][]const u8{ "", "UTC", "Etc/UTC", "Etc/GMT", "GMT" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    return false;
}

/// RFC 6868 quoted parameters cannot create additional properties, even
/// when a display name or server-defined time zone includes delimiters.
pub fn parameter(arena: Allocator, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    const quoted = mem.findAny(u8, value, ":;,") != null;
    if (quoted) try result.append(arena, '"');
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        switch (value[index]) {
            '^' => try result.appendSlice(arena, "^^"),
            '"' => try result.appendSlice(arena, "^'"),
            '\r' => {
                try result.appendSlice(arena, "^n");
                if (index + 1 < value.len and value[index + 1] == '\n') index += 1;
            },
            '\n' => try result.appendSlice(arena, "^n"),
            0 => try result.appendSlice(arena, "\xef\xbf\xbd"),
            else => try result.append(arena, value[index]),
        }
    }
    if (quoted) try result.append(arena, '"');
    return result.toOwnedSlice(arena);
}

const ZoneEntry = struct {
    name: []const u8,
    zone: ?time.Zone,
    min_year: i32 = 9999,
    max_year: i32 = 1,
};

pub const Zones = struct {
    arena: Allocator,
    io: Io,
    entries: std.ArrayList(ZoneEntry) = .empty,

    pub fn load(self: *Zones, name: []const u8) !?time.Zone {
        if (isUtc(name)) return null;
        for (self.entries.items) |entry| {
            if (mem.eql(u8, entry.name, name)) return entry.zone;
        }
        const zone = try time.Zone.load(self.arena, self.io, name);
        try self.entries.append(self.arena, .{ .name = name, .zone = zone });
        return zone;
    }

    pub fn use(self: *Zones, name: []const u8, year: i32) !void {
        _ = try self.load(name);
        for (self.entries.items) |*entry| {
            if (mem.eql(u8, entry.name, name)) {
                entry.min_year = @min(entry.min_year, year);
                entry.max_year = @max(entry.max_year, year);
                return;
            }
        }
    }

    pub fn write(self: *const Zones, doc: *format.Document) !void {
        for (self.entries.items) |entry| {
            if (entry.max_year < entry.min_year) continue;
            if (entry.zone) |zone| try writeZone(doc, entry.name, zone, entry.min_year, entry.max_year);
        }
    }

    pub fn suppress(self: *Zones, name: []const u8) void {
        for (self.entries.items) |*entry| {
            if (mem.eql(u8, entry.name, name)) {
                entry.min_year = 9999;
                entry.max_year = 1;
                return;
            }
        }
    }
};

const Observance = struct {
    before: i32,
    after: time.ZoneInfo,
    dates: std.ArrayList(i64) = .empty,
};

fn appendChange(arena: Allocator, groups: *std.ArrayList(Observance), at: i64, before: i32, after: time.ZoneInfo) !void {
    // RFC 5545 defines an observance onset in the wall clock immediately
    // before the change, rather than in UTC or the new offset.
    const wall = at + before;
    for (groups.items) |*group| {
        if (group.before == before and group.after.offset == after.offset and group.after.daylight == after.daylight) {
            try group.dates.append(arena, wall);
            return;
        }
    }
    var group: Observance = .{ .before = before, .after = after };
    try group.dates.append(arena, wall);
    try groups.append(arena, group);
}

fn startObservance(doc: *format.Document, before: i32, after: time.ZoneInfo, wall: i64) !void {
    try doc.line(if (after.daylight) "BEGIN:DAYLIGHT" else "BEGIN:STANDARD");
    try doc.raw("DTSTART", try time.DateTime.fromUnix(wall).ical(doc.arena, false));
    try doc.raw("TZOFFSETFROM", try time.offsetText(doc.arena, before));
    try doc.raw("TZOFFSETTO", try time.offsetText(doc.arena, after.offset));
}

fn endObservance(doc: *format.Document, after: time.ZoneInfo) !void {
    try doc.line(if (after.daylight) "END:DAYLIGHT" else "END:STANDARD");
}

fn futureRule(arena: Allocator, rule: time.PosixZone.Rule) !?[]const u8 {
    // Rules whose POSIX transition is on the previous wall clock can be
    // expressed indefinitely using a calendar RRULE.
    if (rule.clock != .wall or rule.seconds < 0 or rule.seconds >= 86400) return null;
    switch (rule.date) {
        .month_weekday => |date| {
            const weekdays = [_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" };
            const ordinal: i8 = if (date.week == 5) -1 else @intCast(date.week);
            return try std.fmt.allocPrint(arena, "FREQ=YEARLY;BYMONTH={d};BYDAY={d}{s}", .{ date.month, ordinal, weekdays[date.weekday] });
        },
        .julian => {
            const date = rule.wallDate(2025);
            return try std.fmt.allocPrint(arena, "FREQ=YEARLY;BYMONTH={d};BYMONTHDAY={d}", .{ date.month, date.day });
        },
        .day => |number| {
            if (number >= 365) return null;
            return try std.fmt.allocPrint(arena, "FREQ=YEARLY;BYYEARDAY={d}", .{@as(u32, number) + 1});
        },
    }
}

fn writeZone(doc: *format.Document, name: []const u8, zone: time.Zone, first_year: i32, last_year: i32) !void {
    const first: time.DateTime = .{ .year = @max(1, first_year - 1), .month = 1, .day = 1 };
    const floor = first.unix();
    const limit = (time.DateTime{ .year = 9999, .month = 12, .day = 30 }).unix();
    var groups: std.ArrayList(Observance) = .empty;
    const initial = zone.at(floor);
    try appendChange(doc.arena, &groups, floor, initial.offset, initial);
    var cutoff = floor;
    for (zone.transitions) |transition| {
        if (transition.at <= floor or transition.at > limit) continue;
        const old = zone.at(transition.at - 1);
        const next = zone.types[transition.info];
        if (old.offset != next.offset or old.daylight != next.daylight) try appendChange(doc.arena, &groups, transition.at, old.offset, next);
        cutoff = transition.at;
    }

    try doc.line("BEGIN:VTIMEZONE");
    try doc.text("TZID", name);
    if (zone.future) |future| {
        const rules = [_]?time.PosixZone.Rule{ future.start, future.end };
        const cutoff_year = time.DateTime.fromUnix(cutoff).year;
        for (rules, 0..) |maybe_rule, index| {
            const rule = maybe_rule orelse continue;
            const repeat = try futureRule(doc.arena, rule);
            // An unusual POSIX rule may move its transition into another
            // weekday. Keep the exact changes through the relevant event
            // years and a generous future interval in that case.
            const until_year = @min(9999, if (repeat != null) cutoff_year + 2 else @max(last_year + 2, cutoff_year + 100));
            var year = cutoff_year;
            while (year <= until_year) : (year += 1) {
                const change = (future.changes(year) orelse break)[index];
                if (change.at <= cutoff or change.at > limit) continue;
                if (repeat) |rrule| {
                    try startObservance(doc, change.before, change.after, change.at + change.before);
                    try doc.raw("RRULE", rrule);
                    try endObservance(doc, change.after);
                    break;
                }
                try appendChange(doc.arena, &groups, change.at, change.before, change.after);
            }
        }
    }
    for (groups.items) |group| {
        try startObservance(doc, group.before, group.after, group.dates.items[0]);
        for (group.dates.items[1..]) |wall| {
            try doc.raw("RDATE", try time.DateTime.fromUnix(wall).ical(doc.arena, false));
        }
        try endObservance(doc, group.after);
    }
    try doc.line("END:VTIMEZONE");
}

/// Day and month arithmetic used when bounding recurring event instances.
pub fn addDays(value: time.DateTime, count: i64) !time.DateTime {
    const seconds = std.math.mul(i64, count, 86400) catch return error.InvalidCalendarRange;
    const result = std.math.add(i64, value.wallSeconds(), seconds) catch return error.InvalidCalendarRange;
    const max = time.DateTime{ .year = 9999, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 };
    if (result < (time.DateTime{ .year = 1, .month = 1, .day = 1 }).wallSeconds() or result > max.wallSeconds()) return error.InvalidCalendarRange;
    var date = time.DateTime.fromUnix(result);
    date.date_only = value.date_only;
    return date;
}

pub fn addMonths(value: time.DateTime, count: i64) !time.DateTime {
    const month = std.math.add(i64, @as(i64, value.year) * 12 + value.month - 1, count) catch return error.InvalidCalendarRange;
    if (month < 12 or month >= 10000 * 12) return error.InvalidCalendarRange;
    var result = value;
    result.year = @intCast(@divFloor(month, 12));
    result.month = @intCast(@mod(month, 12) + 1);
    result.day = @min(result.day, time.daysInMonth(result.year, result.month));
    return result;
}

test "VTIMEZONE round-trips wall time past the explicit TZif transitions" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var zones: Zones = .{ .arena = arena, .io = std.testing.io };
    const zone = (try zones.load("America/New_York")) orelse return error.SkipZigTest;
    try zones.use("America/New_York", 2026);
    var doc: format.Document = .{ .arena = arena };
    try doc.line("BEGIN:VCALENDAR");
    try doc.line("VERSION:2.0");
    try zones.write(&doc);
    try doc.line("BEGIN:VEVENT");
    try doc.raw("UID", "future");
    const boundary: Boundary = .{ .value = time.DateTime.parse("20700701T100000").?, .tzid = "America/New_York", .zone = zone };
    try boundary.write(&doc, "DTSTART");
    try doc.line("SUMMARY:Future");
    try doc.line("END:VEVENT");
    try doc.line("END:VCALENDAR");
    const extracted = try format.deriveCalendar(arena, std.testing.io, try doc.finish());
    try std.testing.expectEqualStrings(try time.DateTime.isoUtc(boundary.instant(), arena), extracted.sort_key);
}
