//! Shared reverse projection of an iCalendar resource. The master and each
//! exception remain separate until the provider has confirmed the series.
const std = @import("std");
const format = @import("pim_format.zig");
const time = @import("pim_time.zig");
const calendar = @import("pim_calendar.zig");
const lines = @import("vcard_write.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

/// Graph has no per-calendar timezone setting. Use the platform's local
/// IANA zone for floating events, falling back to UTC when it is unavailable.
pub fn systemZone(arena: Allocator, io: Io) ![]const u8 {
    var buffer: [4096]u8 = undefined;
    const length = Io.Dir.readLinkAbsolute(io, "/etc/localtime", &buffer) catch |err| switch (err) {
        error.Canceled => return err,
        else => 0,
    };
    if (mem.find(u8, buffer[0..length], "/zoneinfo/")) |index| {
        const zone = buffer[index + "/zoneinfo/".len .. length];
        if (try time.Zone.load(arena, io, zone) != null) return arena.dupe(u8, zone);
    }
    const raw = Io.Dir.cwd().readFileAlloc(io, "/etc/timezone", arena, .limited(4096)) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return "UTC",
    };
    const zone = mem.trim(u8, raw, "\r\n\t ");
    return if (try time.Zone.load(arena, io, zone) != null) zone else "UTC";
}

pub const Series = struct {
    arena: Allocator,
    components: []const format.Component,
    master: usize,
    exceptions: []const usize,
    uid: ?[]const u8,

    pub fn parse(arena: Allocator, body: []const u8) !Series {
        const components = try format.components(arena, body);
        if (!std.ascii.eqlIgnoreCase(components[0].name, "VCALENDAR")) return error.UnsupportedCalendarComponent;
        var master: ?usize = null;
        var exceptions: std.ArrayList(usize) = .empty;
        var uid: ?[]const u8 = null;
        for (components, 0..) |component, index| {
            if (index == 0) continue;
            if (component.parent == null) return error.InvalidPimDocument;
            if (component.parent.? != 0) continue;
            if (!std.ascii.eqlIgnoreCase(component.name, "VEVENT")) {
                if (!std.ascii.eqlIgnoreCase(component.name, "VTIMEZONE") and !std.ascii.startsWithIgnoreCase(component.name, "X-")) return error.UnsupportedCalendarComponent;
                continue;
            }
            const identity = try component.text(arena, "UID");
            if (identity) |value| {
                if (uid) |previous| {
                    if (!mem.eql(u8, previous, value)) return error.MultipleCalendarIdentities;
                } else uid = value;
            }
            if (component.first("RECURRENCE-ID")) |recurrence| {
                if (recurrence.param("RANGE") != null) return error.UnsupportedRecurrenceRange;
                try exceptions.append(arena, index);
            } else {
                if (master != null) return error.MultipleCalendarIdentities;
                master = index;
            }
        }
        const index = master orelse return error.UnsupportedCalendarComponent;
        if (exceptions.items.len != 0 and uid == null) return error.InvalidPimDocument;
        return .{ .arena = arena, .components = components, .master = index, .exceptions = exceptions.items, .uid = uid };
    }

    pub fn event(self: Series, index: usize) format.Component {
        return self.components[index];
    }

    pub fn properties(self: Series, index: usize, excluded: []const []const u8) !lines.Card {
        var result: std.ArrayList(lines.Entry) = .empty;
        for (self.components[index].properties.items) |line| {
            if (named(line.name, excluded)) continue;
            try result.append(self.arena, .{ .raw = try rawLine(self.arena, line), .line = line });
        }
        return .{ .arena = self.arena, .entries = result.items };
    }

    pub fn remainder(self: Series) ![]const u8 {
        var doc: format.Document = .{ .arena = self.arena };
        for (self.components[0].properties.items) |line| {
            if (!named(line.name, &.{ "VERSION", "PRODID", "CALSCALE" })) try doc.raw(line.head, line.value);
        }
        for (self.components, 0..) |component, index| {
            if (component.parent == 0 and !std.ascii.eqlIgnoreCase(component.name, "VEVENT")) try self.writeTree(&doc, index);
        }
        return doc.finish();
    }

    pub fn writeTree(self: Series, doc: *format.Document, index: usize) !void {
        const component = self.components[index];
        try doc.raw("BEGIN", component.name);
        for (component.properties.items) |line| try doc.raw(line.head, line.value);
        for (self.components, 0..) |child, child_index| {
            if (child.parent == index) try self.writeTree(doc, child_index);
        }
        try doc.raw("END", component.name);
    }
};

pub fn named(name: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.ascii.eqlIgnoreCase(name, choice)) return true;
    return false;
}

pub fn rawLine(arena: Allocator, line: format.ContentLine) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ line.head, line.value });
}

pub fn scheduled(series: Series) bool {
    for (series.components) |component| {
        var attendee = false;
        var notify = false;
        for (component.properties.items) |line| {
            if (!line.is("ATTENDEE") and !line.is("ORGANIZER")) continue;
            if (line.is("ATTENDEE")) attendee = true;
            const agent = line.param("SCHEDULE-AGENT") orelse "SERVER";
            if (!named(agent, &.{ "NONE", "CLIENT" })) notify = true;
        }
        if (attendee and notify) return true;
    }
    return false;
}

pub fn email(line: format.ContentLine) ![]const u8 {
    const address = if (std.ascii.startsWithIgnoreCase(line.value, "mailto:")) line.value[7..] else return error.InvalidCalendarAttendee;
    if (address.len == 0 or mem.findAny(u8, address, "\r\n\x00") != null) return error.InvalidCalendarAttendee;
    return address;
}

pub fn displayName(arena: Allocator, line: format.ContentLine) !?[]const u8 {
    return if (line.param("CN")) |name| try format.decodeParameter(arena, name) else null;
}

pub const Boundary = struct {
    value: time.DateTime,
    zone: ?time.Zone = null,
    tzid: ?[]const u8 = null,

    pub fn instant(self: Boundary) i64 {
        return if (self.zone) |zone| zone.instant(self.value) else self.value.unix();
    }

    pub fn isoLocal(self: Boundary, arena: Allocator) ![]const u8 {
        const date = try self.value.isoDate(arena);
        return std.fmt.allocPrint(arena, "{s}T{d:0>2}:{d:0>2}:{d:0>2}", .{ date, self.value.hour, self.value.minute, self.value.second });
    }

    pub fn shift(self: Boundary, span: Duration) !Boundary {
        var result = self;
        if (self.value.date_only) {
            if (span.seconds != 0) return error.InvalidCalendarDuration;
            result.value = try calendar.addDays(self.value, span.days);
            return result;
        }
        if (span.days != 0) result.value = try calendar.addDays(self.value, span.days);
        const stamp = result.instant() + span.seconds;
        result.value = if (self.zone) |zone| zone.wall(stamp) else time.DateTime.fromUnix(stamp);
        return result;
    }
};

/// Anchor a floating wall time in the destination calendar's zone. An
/// embedded custom VTIMEZONE must agree with that zone for a recurring rule;
/// a single event can instead be represented by its exact UTC instant.
pub fn boundary(series: Series, io: Io, line: format.ContentLine, floating_zone: []const u8, recurring: bool) !Boundary {
    const arena = series.arena;
    var value = time.DateTime.parse(line.value) orelse return error.InvalidCalendarBoundary;
    if (value.date_only) return .{ .value = value };
    if (value.offset != null) return .{ .value = time.DateTime.fromUnix(value.unix()), .tzid = if (recurring) "UTC" else null };
    const name = if (line.param("TZID")) |tzid| try format.decodeParameter(arena, tzid) else floating_zone;
    if (calendar.isUtc(name)) {
        value.offset = 0;
        return .{ .value = value, .tzid = if (recurring) "UTC" else null };
    }
    const zone = try time.Zone.load(arena, io, name);
    if (line.param("TZID") != null) {
        const embedded = format.embeddedInstant(series.components, name, value);
        const stamp = embedded orelse if (zone) |known| known.instant(value) else return error.UnsupportedCalendarTimeZone;
        if (zone) |known| {
            if (known.instant(value) == stamp) return .{ .value = value, .zone = known, .tzid = name };
        }
        // A non-IANA zone can be converted only if its definition was supplied.
        if (embedded == null or recurring) return error.UnsupportedCalendarTimeZone;
        return .{ .value = time.DateTime.fromUnix(stamp) };
    }
    return .{ .value = value, .zone = zone orelse return error.UnsupportedCalendarTimeZone, .tzid = name };
}

pub const Duration = struct { days: i64 = 0, seconds: i64 = 0 };

/// RFC 5545 nominal days and exact sub-day duration. Negative event
/// durations and fractional/unordered components are rejected.
pub fn duration(raw: []const u8) ?Duration {
    var value = raw;
    if (mem.startsWith(u8, value, "+")) value = value[1..];
    if (!mem.startsWith(u8, value, "P")) return null;
    value = value[1..];
    var result: Duration = .{};
    var timed = false;
    var last: u8 = 0;
    var count: usize = 0;
    while (value.len != 0) {
        if (value[0] == 'T' and !timed and last != 1) {
            timed = true;
            value = value[1..];
            if (value.len == 0) return null;
            continue;
        }
        var i: usize = 0;
        while (i < value.len and std.ascii.isDigit(value[i])) : (i += 1) {}
        if (i == 0 or i == value.len or i > 9) return null;
        const n = std.fmt.parseInt(i64, value[0..i], 10) catch return null;
        const rank: u8 = switch (value[i]) {
            'W' => if (timed or count != 0 or i + 1 != value.len) return null else 1,
            'D' => if (timed) return null else 2,
            'H' => if (timed) 3 else return null,
            'M' => if (timed) 4 else return null,
            'S' => if (timed) 5 else return null,
            else => return null,
        };
        if (rank <= last) return null;
        last = rank;
        count += 1;
        switch (rank) {
            1 => result.days = n * 7,
            2 => result.days = n,
            3 => result.seconds += n * 3600,
            4 => result.seconds += n * 60,
            5 => result.seconds += n,
            else => unreachable,
        }
        value = value[i + 1 ..];
    }
    if (count == 0 or result.days > 3660000 or result.seconds > 316224000000) return null;
    return result;
}

pub fn endBoundary(series: Series, io: Io, component: format.Component, start: Boundary, floating_zone: []const u8, recurring: bool) !Boundary {
    if (component.first("DTEND")) |line| {
        if (component.first("DURATION") != null) return error.InvalidCalendarDuration;
        const end = try boundary(series, io, line, floating_zone, recurring);
        if (end.value.date_only != start.value.date_only or end.instant() < start.instant() or (start.value.date_only and end.instant() == start.instant())) return error.InvalidCalendarDuration;
        return end;
    }
    const span = if (component.value("DURATION")) |value| duration(value) orelse return error.InvalidCalendarDuration else Duration{ .days = if (start.value.date_only) 1 else 0 };
    if (start.value.date_only and span.days == 0) return error.InvalidCalendarDuration;
    const end = try start.shift(span);
    if (end.value.year < 1 or end.value.year > 9999) return error.InvalidCalendarDuration;
    return end;
}

test "calendar write parser handles explicit exceptions, duration and floating time" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const raw = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:event\r\nDTSTART:20261227T130000\r\nDURATION:PT45M\r\nRRULE:FREQ=DAILY;COUNT=2\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:event\r\nRECURRENCE-ID:20261228T130000\r\nSTATUS:CANCELLED\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const series = try Series.parse(a, raw);
    try std.testing.expectEqual(@as(usize, 1), series.exceptions.len);
    const event = series.event(series.master);
    const start = try boundary(series, std.testing.io, event.first("DTSTART").?, "UTC", true);
    const end = try endBoundary(series, std.testing.io, event, start, "UTC", true);
    try std.testing.expectEqual(@as(i64, 2700), end.instant() - start.instant());
    try std.testing.expectEqualStrings("UTC", start.tzid.?);
    try std.testing.expect(duration("P1DT2H3M4S") != null);
    try std.testing.expect(duration("PT2M1H") == null);
    try std.testing.expect(duration("PT") == null);
    try std.testing.expect(duration("P1W2D") == null);
}
