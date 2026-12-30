//! Microsoft Graph event JSON to iCalendar, with master/exception identity
//! and the original wall-clock zones used by Outlook recurring events.
const std = @import("std");
const format = @import("pim_format.zig");
const time = @import("pim_time.zig");
const calendar = @import("pim_calendar.zig");
const windows = @import("windows_zones.zig");
const ical = @import("ical_write.zig");
const cards = @import("vcard_write.zig");
const writes = @import("pim_write.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const stash_id = "String {c8e5e5cf-3f6c-4f0a-9d4e-52f1e7b2a9d3} Name pimalaya-ical";
pub const stash_expand = "singleValueExtendedProperties($filter=id eq '" ++ stash_id ++ "')";
const calendar_property = "X-CAIRN-VCALENDAR";
const override_property = "X-CAIRN-OCCURRENCE-STASH";
const cancelled_property = "X-CAIRN-CANCELLED-EVENT";
const quiet_property = "X-CAIRN-QUIET";
const reminder_property = "X-CAIRN-REMINDER";
pub const select = "id,iCalUId,changeKey,createdDateTime,lastModifiedDateTime,type,seriesMasterId,originalStart,originalStartTimeZone," ++
    "originalEndTimeZone,subject,body,start,end,isAllDay,location,recurrence,attendees,organizer,categories,showAs,sensitivity,importance," ++
    "isReminderOn,reminderMinutesBeforeStart,isCancelled,webLink,onlineMeeting,isOnlineMeeting,onlineMeetingProvider,transactionId,cancelledOccurrences";
pub const instance_select = "id,iCalUId,changeKey,createdDateTime,lastModifiedDateTime,type,seriesMasterId,originalStart,originalStartTimeZone," ++
    "originalEndTimeZone,subject,body,start,end,isAllDay,location,recurrence,attendees,organizer,categories,showAs,sensitivity,importance," ++
    "isReminderOn,reminderMinutesBeforeStart,isCancelled,webLink,onlineMeeting,isOnlineMeeting,onlineMeetingProvider";

const Property = struct { id: []const u8, value: []const u8 };
pub const DateTimeZone = struct { dateTime: []const u8, timeZone: ?[]const u8 = null };
const Email = struct { address: ?[]const u8 = null, name: ?[]const u8 = null };
const Attendee = struct {
    emailAddress: ?Email = null,
    type: ?[]const u8 = null,
    status: ?struct { response: ?[]const u8 = null } = null,
};
pub const Pattern = struct {
    type: []const u8,
    interval: ?u32 = null,
    daysOfWeek: ?[]const []const u8 = null,
    firstDayOfWeek: ?[]const u8 = null,
    dayOfMonth: ?u32 = null,
    month: ?u32 = null,
    index: ?[]const u8 = null,
};
pub const Range = struct {
    type: []const u8,
    startDate: []const u8,
    endDate: ?[]const u8 = null,
    numberOfOccurrences: ?u32 = null,
    recurrenceTimeZone: ?[]const u8 = null,
};
pub const Recurrence = struct {
    pattern: Pattern,
    range: Range,
};

pub const Event = struct {
    id: []const u8,
    iCalUId: ?[]const u8 = null,
    changeKey: ?[]const u8 = null,
    @"@odata.etag": ?[]const u8 = null,
    transactionId: ?[]const u8 = null,
    createdDateTime: ?[]const u8 = null,
    lastModifiedDateTime: ?[]const u8 = null,
    type: ?[]const u8 = null,
    seriesMasterId: ?[]const u8 = null,
    originalStart: ?[]const u8 = null,
    originalStartTimeZone: ?[]const u8 = null,
    originalEndTimeZone: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    body: ?struct { contentType: ?[]const u8 = null, content: ?[]const u8 = null } = null,
    start: ?DateTimeZone = null,
    end: ?DateTimeZone = null,
    isAllDay: ?bool = null,
    location: ?struct { displayName: ?[]const u8 = null } = null,
    recurrence: ?Recurrence = null,
    attendees: ?[]const Attendee = null,
    organizer: ?struct { emailAddress: ?Email = null } = null,
    categories: ?[]const []const u8 = null,
    showAs: ?[]const u8 = null,
    sensitivity: ?[]const u8 = null,
    importance: ?[]const u8 = null,
    isReminderOn: ?bool = null,
    reminderMinutesBeforeStart: ?i64 = null,
    isCancelled: ?bool = null,
    webLink: ?[]const u8 = null,
    onlineMeeting: ?struct { joinUrl: ?[]const u8 = null } = null,
    isOnlineMeeting: ?bool = null,
    onlineMeetingProvider: ?[]const u8 = null,
    cancelledOccurrences: ?[]const []const u8 = null,
    singleValueExtendedProperties: ?[]const Property = null,

    pub fn isSeries(self: Event) bool {
        return same(self.type, "seriesMaster") or self.recurrence != null;
    }
};

fn same(value: ?[]const u8, expected: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value orelse "", expected);
}

fn cleaned(value: ?[]const u8) []const u8 {
    return mem.trim(u8, value orelse "", " \r\n\t");
}

fn zoneName(name: ?[]const u8) []const u8 {
    return windows.iana(cleaned(name));
}

fn boundary(zones: *calendar.Zones, input: DateTimeZone, original: ?[]const u8, all_day: bool) !calendar.Boundary {
    var value = time.DateTime.parse(input.dateTime) orelse return error.InvalidGraphEventTime;
    if (all_day) {
        value.date_only = true;
        return .{ .value = value };
    }
    value.date_only = false;
    const reported = zoneName(input.timeZone);
    const creation_zone = zoneName(original);
    if (calendar.isUtc(reported)) {
        const instant = value.unix();
        if (!calendar.isUtc(creation_zone)) {
            if (try zones.load(creation_zone)) |zone| {
                value = zone.wall(instant);
                try zones.use(creation_zone, value.year);
                return .{ .value = value, .tzid = creation_zone, .zone = zone };
            }
        }
        return .{ .value = time.DateTime.fromUnix(instant) };
    }
    const zone = try zones.load(reported);
    if (value.offset != null) {
        if (zone) |known| {
            value = known.wall(value.unix());
        } else {
            return .{ .value = time.DateTime.fromUnix(value.unix()) };
        }
    }
    try zones.use(reported, value.year);
    return .{ .value = value, .tzid = reported, .zone = zone };
}

/// Exchange wraps UIDs imported from other calendars in a hex-encoded
/// GlobalObjectId. Recover the original UID for existing pimdir identity.
pub fn originalUid(arena: Allocator, value: []const u8) ![]const u8 {
    const class = "040000008200E00074C5B7101A82E008";
    const marker = "vCal-Uid\x01\x00\x00\x00";
    if (!std.ascii.startsWithIgnoreCase(value, class)) return value;
    const tail = value[class.len..];
    if (tail.len % 2 != 0 or tail.len < 2 * (24 + marker.len)) return value;
    const bytes = try arena.alloc(u8, tail.len / 2);
    for (bytes, 0..) |*byte, index| {
        byte.* = std.fmt.parseInt(u8, tail[index * 2 ..][0..2], 16) catch return value;
    }
    const size = mem.readInt(u32, bytes[20..24], .little);
    if (size > bytes.len - 24 or size < marker.len) return value;
    const data = bytes[24..][0..size];
    if (!mem.startsWith(u8, data, marker)) return value;
    const uid_raw = data[marker.len..];
    const uid = uid_raw[0 .. mem.findScalar(u8, uid_raw, 0) orelse uid_raw.len];
    return if (uid.len != 0 and std.unicode.utf8ValidateSlice(uid)) uid else value;
}

fn stash(arena: Allocator, event: Event) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (event.singleValueExtendedProperties orelse &.{}) |property| {
        const id = try std.ascii.allocLowerString(arena, property.id);
        if (mem.find(u8, id, "pimalaya-ical") == null) continue;
        try lines.appendSlice(arena, try format.unfold(arena, property.value));
    }
    return lines.toOwnedSlice(arena);
}

fn encodeBase64(arena: Allocator, bytes: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

fn decodeBase64(arena: Allocator, bytes: []const u8) !?[]const u8 {
    const decoder = std.base64.standard.Decoder;
    const result = try arena.alloc(u8, decoder.calcSizeForSlice(bytes) catch return null);
    decoder.decode(result, bytes) catch return null;
    return result;
}

fn stashBody(arena: Allocator, event: Event) ![]const u8 {
    return mem.trim(u8, try mem.join(arena, "\n", try stash(arena, event)), "\r\n");
}

fn setStash(arena: Allocator, event: *Event, bytes: []const u8) !void {
    event.singleValueExtendedProperties = try arena.dupe(Property, &.{.{ .id = stash_id, .value = bytes }});
}

pub fn creationMarker(arena: Allocator, event: Event) !?[]const u8 {
    if (try cards.creationKey(arena, try stashBody(arena, event))) |key| return key;
    const id = event.transactionId orelse return null;
    if (id.len != 16) return null;
    for (id) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return null;
    return id;
}

pub fn quiet(arena: Allocator, event: Event) !bool {
    for (try stash(arena, event)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (line.is(quiet_property) and same(line.value, "TRUE")) return true;
    }
    return false;
}

/// Graph stores the series' extended property on its master. Each moved
/// occurrence's unmodeled lines are keyed by original UTC start in that
/// property, never by the movable instance's new start.
pub fn attachOccurrenceStash(arena: Allocator, master: Event, instance: Event) !Event {
    const original = time.DateTime.parse(instance.originalStart orelse return error.InvalidGraphException) orelse return error.InvalidGraphException;
    for (try stash(arena, master)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(override_property)) continue;
        var parts = mem.splitScalar(u8, line.value, '|');
        const instant = std.fmt.parseInt(i64, parts.next() orelse continue, 10) catch continue;
        if (instant != original.unix()) continue;
        const body = (try decodeBase64(arena, parts.next() orelse continue)) orelse continue;
        var result = instance;
        try setStash(arena, &result, body);
        return result;
    }
    return instance;
}

pub const StashedOccurrence = struct { original: i64, start: i64 };

pub fn stashedOccurrences(arena: Allocator, master: Event) ![]const StashedOccurrence {
    var result: std.ArrayList(StashedOccurrence) = .empty;
    for (try stash(arena, master)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(override_property)) continue;
        var parts = mem.splitScalar(u8, line.value, '|');
        const instant = std.fmt.parseInt(i64, parts.next() orelse continue, 10) catch continue;
        _ = parts.next() orelse continue;
        const start = if (parts.next()) |value| std.fmt.parseInt(i64, value, 10) catch continue else instant;
        const minimum = (time.DateTime{ .year = 1, .month = 1, .day = 1 }).unix();
        const maximum = (time.DateTime{ .year = 9999, .month = 12, .day = 30 }).unix();
        if (instant < minimum or instant > maximum or start < minimum or start > maximum) continue;
        try result.append(arena, .{ .original = instant, .start = start });
    }
    return result.items;
}

fn eventUid(arena: Allocator, event: Event) ![]const u8 {
    var depth: usize = 0;
    for (try stash(arena, event)) |raw_line| {
        const line = format.ContentLine.parse(raw_line) orelse continue;
        if (line.is("BEGIN")) {
            depth += 1;
        } else if (line.is("END")) {
            if (depth != 0) depth -= 1;
        } else if (depth == 0 and line.is("UID") and cleaned(line.value).len != 0) {
            // The storage identity is the property value verbatim.
            return cleaned(line.value);
        }
    }
    const raw = cleaned(event.iCalUId);
    return format.escape(arena, if (raw.len == 0) event.id else try originalUid(arena, raw));
}

/// A stash can include complete VALARM or extension components. Validate
/// their matching BEGIN/END before appending, and exclude an embedded
/// calendar or event that would change the master identity.
fn writeStash(doc: *format.Document, event: Event) !void {
    return format.appendRemainder(doc, try stash(doc.arena, event), &.{"VALARM"}, &.{ "UID", "RECURRENCE-ID", "X-MSGRAPH-WEB-LINK", "CONFERENCE", "X-MICROSOFT-SKYPETEAMSMEETINGURL", calendar_property, override_property, cancelled_property, quiet_property, reminder_property });
}

const weekdays = [_][]const u8{ "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday" };
const weekday_codes = [_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" };

fn weekday(name: []const u8) ![]const u8 {
    for (weekdays, weekday_codes) |full, code| {
        if (std.ascii.eqlIgnoreCase(name, full)) return code;
    }
    return error.InvalidGraphRecurrence;
}

const Frequency = enum { daily, weekly, absoluteMonthly, relativeMonthly, absoluteYearly, relativeYearly };

fn frequency(pattern: Pattern) !Frequency {
    return std.meta.stringToEnum(Frequency, pattern.type) orelse error.InvalidGraphRecurrence;
}

fn ruleText(zones: *calendar.Zones, recurrence: Recurrence, start: calendar.Boundary) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    const a = zones.arena;
    const pattern = recurrence.pattern;
    const freq = try frequency(pattern);
    try parts.append(a, switch (freq) {
        .daily => "FREQ=DAILY",
        .weekly => "FREQ=WEEKLY",
        .absoluteMonthly, .relativeMonthly => "FREQ=MONTHLY",
        .absoluteYearly, .relativeYearly => "FREQ=YEARLY",
    });
    if (freq == .absoluteYearly or freq == .relativeYearly) {
        const month = pattern.month orelse return error.InvalidGraphRecurrence;
        if (month < 1 or month > 12) return error.InvalidGraphRecurrence;
        try parts.append(a, try std.fmt.allocPrint(a, "BYMONTH={d}", .{month}));
    }
    if (freq == .absoluteMonthly or freq == .absoluteYearly) {
        const day = pattern.dayOfMonth orelse return error.InvalidGraphRecurrence;
        if (day < 1 or day > 31) return error.InvalidGraphRecurrence;
        try parts.append(a, try std.fmt.allocPrint(a, "BYMONTHDAY={d}", .{day}));
    }
    if (freq == .weekly or freq == .relativeMonthly or freq == .relativeYearly) {
        var days: std.ArrayList([]const u8) = .empty;
        for (pattern.daysOfWeek orelse &.{}) |day| try days.append(a, try weekday(day));
        if (days.items.len > 0) {
            try parts.append(a, try std.fmt.allocPrint(a, "BYDAY={s}", .{try mem.join(a, ",", days.items)}));
        } else if (freq != .weekly) return error.InvalidGraphRecurrence;
        if (freq != .weekly) {
            const names = [_][]const u8{ "first", "second", "third", "fourth", "last" };
            const values = [_]i8{ 1, 2, 3, 4, -1 };
            const position = for (names, values) |name, value| {
                if (same(pattern.index, name)) break value;
            } else return error.InvalidGraphRecurrence;
            try parts.append(a, try std.fmt.allocPrint(a, "BYSETPOS={d}", .{position}));
        }
    }
    if ((pattern.interval orelse 1) > 1) try parts.append(a, try std.fmt.allocPrint(a, "INTERVAL={d}", .{pattern.interval.?}));
    if (freq == .weekly) {
        if (pattern.firstDayOfWeek) |day| try parts.append(a, try std.fmt.allocPrint(a, "WKST={s}", .{try weekday(day)}));
    }
    const range = recurrence.range;
    if (same(range.type, "numbered")) {
        const count = range.numberOfOccurrences orelse return error.InvalidGraphRecurrence;
        if (count == 0) return error.InvalidGraphRecurrence;
        try parts.append(a, try std.fmt.allocPrint(a, "COUNT={d}", .{count}));
    } else if (same(range.type, "endDate")) {
        var end = time.DateTime.parse(range.endDate orelse return error.InvalidGraphRecurrence) orelse return error.InvalidGraphRecurrence;
        if (start.value.date_only) {
            try parts.append(a, try std.fmt.allocPrint(a, "UNTIL={s}", .{try end.icalDate(a)}));
        } else {
            end.date_only = false;
            end.hour = 23;
            end.minute = 59;
            end.second = 59;
            const zone = if (range.recurrenceTimeZone) |name| try zones.load(zoneName(name)) else start.zone;
            const instant = if (zone) |known| known.instant(end) else end.unix();
            try parts.append(a, try std.fmt.allocPrint(a, "UNTIL={s}", .{try time.DateTime.fromUnix(instant).ical(a, true)}));
        }
    } else if (!same(range.type, "noEnd")) return error.InvalidGraphRecurrence;
    return mem.join(a, ";", parts.items);
}

pub const Span = struct { first: time.DateTime, past_last: time.DateTime };

/// Graph instances accepts at most five years in one window. For an
/// unbounded series request five years either side of today; for a bounded
/// series request all of its possible occurrences.
pub fn instanceSpan(recurrence: Recurrence, today: time.DateTime) !?Span {
    var first = time.DateTime.parse(recurrence.range.startDate) orelse return error.InvalidGraphRecurrence;
    const past_last = blk: {
        if (same(recurrence.range.type, "endDate")) {
            const end = time.DateTime.parse(recurrence.range.endDate orelse return error.InvalidGraphRecurrence) orelse return error.InvalidGraphRecurrence;
            break :blk try calendar.addDays(end, 1);
        }
        if (same(recurrence.range.type, "numbered")) {
            const count = recurrence.range.numberOfOccurrences orelse return error.InvalidGraphRecurrence;
            if (count == 0) return error.InvalidGraphRecurrence;
            const periods = std.math.mul(i64, count, @max(1, recurrence.pattern.interval orelse 1)) catch return error.InvalidGraphRecurrence;
            const bound = switch (try frequency(recurrence.pattern)) {
                .daily => try calendar.addDays(first, periods),
                .weekly => try calendar.addDays(first, std.math.mul(i64, periods, 7) catch return error.InvalidGraphRecurrence),
                .absoluteMonthly, .relativeMonthly => try calendar.addMonths(first, periods),
                .absoluteYearly, .relativeYearly => try calendar.addMonths(first, std.math.mul(i64, periods, 12) catch return error.InvalidGraphRecurrence),
            };
            break :blk try calendar.addDays(bound, 1);
        }
        if (!same(recurrence.range.type, "noEnd")) return error.InvalidGraphRecurrence;
        const floor = try calendar.addMonths(today, -60);
        if (first.wallSeconds() < floor.wallSeconds()) first = floor;
        break :blk try calendar.addMonths(today, 60);
    };
    if (first.wallSeconds() >= past_last.wallSeconds()) return null;
    return .{ .first = first, .past_last = past_last };
}

fn person(doc: *format.Document, property: []const u8, email: Email, extra: []const u8) !void {
    const address = cleaned(email.address);
    if (address.len == 0 or mem.findAny(u8, address, "\r\n\x00") != null) return;
    var head = property;
    if (cleaned(email.name).len != 0) head = try std.fmt.allocPrint(doc.arena, "{s};CN={s}", .{ property, try calendar.parameter(doc.arena, cleaned(email.name)) });
    head = try mem.concat(doc.arena, u8, &.{ head, extra });
    try doc.raw(head, try std.fmt.allocPrint(doc.arena, "mailto:{s}", .{address}));
}

fn writeAttendee(doc: *format.Document, attendee: Attendee) !void {
    const email = attendee.emailAddress orelse return;
    const role = if (same(attendee.type, "optional"))
        ";ROLE=OPT-PARTICIPANT"
    else if (same(attendee.type, "resource"))
        ";ROLE=NON-PARTICIPANT;CUTYPE=RESOURCE"
    else
        ";ROLE=REQ-PARTICIPANT";
    const response = if (attendee.status) |status| status.response else null;
    const partstat = if (same(response, "accepted") or same(response, "organizer"))
        "ACCEPTED"
    else if (same(response, "declined"))
        "DECLINED"
    else if (same(response, "tentativelyAccepted"))
        "TENTATIVE"
    else
        "NEEDS-ACTION";
    try person(doc, "ATTENDEE", email, try std.fmt.allocPrint(doc.arena, "{s};PARTSTAT={s}", .{ role, partstat }));
}

fn tagEnd(text: []const u8) ?usize {
    var quote: ?u8 = null;
    for (text, 0..) |byte, index| {
        if (quote) |held| {
            if (byte == held) quote = null;
        } else if (byte == '"' or byte == '\'') {
            quote = byte;
        } else if (byte == '>') return index;
    }
    return null;
}

fn entity(text: []const u8) ?u21 {
    if (text.len == 0) return null;
    if (text[0] == '#') {
        const hex = text.len > 2 and (text[1] == 'x' or text[1] == 'X');
        const number = std.fmt.parseInt(u21, text[if (hex) 2 else 1..], if (hex) 16 else 10) catch return null;
        if (number == 0 or number > 0x10ffff or (number >= 0xd800 and number <= 0xdfff)) return 0xfffd;
        return number;
    }
    const names = [_][]const u8{ "amp", "lt", "gt", "quot", "apos", "nbsp" };
    const values = [_]u21{ '&', '<', '>', '"', '\'', ' ' };
    for (names, values) |name, value| if (mem.eql(u8, text, name)) return value;
    return null;
}

fn breakLine(arena: Allocator, output: *std.ArrayList(u8)) !void {
    while (output.items.len != 0 and output.items[output.items.len - 1] == ' ') _ = output.pop();
    if (output.items.len != 0 and output.items[output.items.len - 1] != '\n') try output.append(arena, '\n');
}

/// The HTML remains available as X-ALT-DESC. DESCRIPTION is a plain-text
/// rendering, with no active markup and with common entities decoded.
pub fn htmlText(arena: Allocator, html: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    var skipped: ?[]const u8 = null;
    var index: usize = 0;
    while (index < html.len) {
        if (mem.startsWith(u8, html[index..], "<!--")) {
            const end = mem.find(u8, html[index + 4 ..], "-->") orelse break;
            index += end + 7;
            continue;
        }
        if (html[index] == '<') {
            if (tagEnd(html[index + 1 ..])) |length| {
                const contents = mem.trim(u8, html[index + 1 ..][0..length], " \t\r\n");
                const closing = mem.startsWith(u8, contents, "/");
                const start = if (closing) contents[1..] else contents;
                const name = start[0 .. mem.findAny(u8, start, " \t\r\n/") orelse start.len];
                if (skipped) |tag| {
                    if (closing and std.ascii.eqlIgnoreCase(tag, name)) skipped = null;
                } else {
                    if (!closing and (std.ascii.eqlIgnoreCase(name, "head") or std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "style"))) skipped = name;
                    for ([_][]const u8{ "p", "div", "br", "li", "tr", "h1", "h2", "h3", "blockquote" }) |block| {
                        if (std.ascii.eqlIgnoreCase(name, block)) {
                            try breakLine(arena, &output);
                            break;
                        }
                    }
                }
                index += length + 2;
                continue;
            }
        }
        if (skipped != null) {
            index += 1;
            continue;
        }
        if (html[index] == '&') {
            if (mem.findScalar(u8, html[index + 1 .. @min(html.len, index + 18)], ';')) |length| {
                if (entity(html[index + 1 ..][0..length])) |character| {
                    var buffer: [4]u8 = undefined;
                    const count = try std.unicode.utf8Encode(character, &buffer);
                    try output.appendSlice(arena, buffer[0..count]);
                    index += length + 2;
                    continue;
                }
            }
        }
        const byte = html[index];
        if (std.ascii.isWhitespace(byte)) {
            if (output.items.len != 0 and output.items[output.items.len - 1] != ' ' and output.items[output.items.len - 1] != '\n') try output.append(arena, ' ');
        } else try output.append(arena, byte);
        index += 1;
    }
    return mem.trim(u8, try output.toOwnedSlice(arena), " \t\r\n");
}

fn dateStamp(doc: *format.Document, name: []const u8, raw: ?[]const u8) !void {
    if (time.DateTime.parse(raw orelse "")) |stamp| {
        try doc.raw(name, try time.DateTime.fromUnix(stamp.unix()).ical(doc.arena, true));
    }
}

fn writeExdates(doc: *format.Document, master: Event, start: calendar.Boundary) !void {
    var dates: std.ArrayList([]const u8) = .empty;
    for (master.cancelledOccurrences orelse &.{}) |occurrence| {
        const raw = if (mem.findScalarLast(u8, occurrence, '.')) |last| occurrence[last + 1 ..] else occurrence;
        const date = time.DateTime.parse(raw) orelse continue;
        if (!date.date_only) continue;
        try dates.append(doc.arena, raw);
    }
    mem.sort([]const u8, dates.items, {}, stringLess);
    var previous: ?[]const u8 = null;
    for (dates.items) |raw| {
        if (previous != null and mem.eql(u8, previous.?, raw)) continue;
        previous = raw;
        const date = time.DateTime.parse(raw).?;
        var boundary_value = start;
        boundary_value.value.year = date.year;
        boundary_value.value.month = date.month;
        boundary_value.value.day = date.day;
        try boundary_value.write(doc, "EXDATE");
    }
}

fn storedCalendar(arena: Allocator, master: Event) ![]const u8 {
    for (try stash(arena, master)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (line.is(calendar_property)) return (try decodeBase64(arena, line.value)) orelse "";
    }
    return "";
}

fn reminderValue(component: format.Component) ?i64 {
    if (!same(component.value("ACTION"), "DISPLAY") or component.first("REPEAT") != null) return null;
    const trigger = component.first("TRIGGER") orelse return null;
    if (trigger.param("RELATED")) |related| if (!same(related, "START")) return null;
    if (!mem.startsWith(u8, trigger.value, "-")) return null;
    const span = ical.duration(trigger.value[1..]) orelse return null;
    const seconds = span.days * 86400 + span.seconds;
    return if (@mod(seconds, 60) == 0 and seconds <= 40320 * 60) @divExact(seconds, 60) else null;
}

fn restoreReminder(doc: *format.Document, event: Event, minutes: i64) !bool {
    for (try stash(doc.arena, event)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(reminder_property)) continue;
        const split = mem.findScalar(u8, line.value, '|') orelse continue;
        if ((std.fmt.parseInt(i64, line.value[0..split], 10) catch continue) != minutes) continue;
        const body = (try decodeBase64(doc.arena, line.value[split + 1 ..])) orelse continue;
        const components = format.components(doc.arena, body) catch |err| switch (err) {
            error.InvalidPimDocument => continue,
            else => return err,
        };
        if (components.len != 1 or !same(components[0].name, "VALARM") or reminderValue(components[0]) != minutes) continue;
        try format.appendRemainder(doc, try format.unfold(doc.arena, body), &.{"VALARM"}, &.{});
        return true;
    }
    return false;
}

pub fn cancelledOn(master: Event, date: []const u8) bool {
    for (master.cancelledOccurrences orelse &.{}) |raw| {
        const value = if (mem.findScalarLast(u8, raw, '.')) |last| raw[last + 1 ..] else raw;
        if (mem.eql(u8, value, date)) return true;
    }
    return false;
}

fn restoreCancelled(doc: *format.Document, master: Event, uid: []const u8, start: calendar.Boundary) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (try stash(doc.arena, master)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(cancelled_property)) continue;
        const split = mem.findScalar(u8, line.value, '|') orelse continue;
        const date = line.value[0..split];
        if (!cancelledOn(master, date) or seen.contains(date)) continue;
        const bytes = (try decodeBase64(doc.arena, line.value[split + 1 ..])) orelse continue;
        const components = format.components(doc.arena, bytes) catch |err| switch (err) {
            error.InvalidPimDocument => continue,
            else => return err,
        };
        if (!same(components[0].name, "VEVENT") or !same(components[0].value("STATUS"), "CANCELLED") or !mem.eql(u8, components[0].value("UID") orelse "", uid)) continue;
        const recurrence = components[0].first("RECURRENCE-ID") orelse continue;
        const value = time.DateTime.parse(recurrence.value) orelse continue;
        const instant = if (value.offset != null and !value.date_only) start.inZone(value.unix()).value else value;
        if (!mem.eql(u8, date, try instant.isoDate(doc.arena))) continue;
        // No nested event or calendar can be appended through a stash.
        var valid = true;
        for (components[1..]) |child| if (child.parent == null or namedComponentForbidden(child.name)) {
            valid = false;
            break;
        };
        if (!valid) continue;
        try seen.put(doc.arena, date, {});
        try format.appendRemainder(doc, try format.unfold(doc.arena, bytes), &.{"VEVENT"}, &.{});
    }
}

fn namedComponentForbidden(name: []const u8) bool {
    return ical.named(name, &.{ "VCALENDAR", "VEVENT", "VTODO", "VJOURNAL", "VCARD" });
}

fn stringLess(_: void, left: []const u8, right: []const u8) bool {
    return mem.order(u8, left, right) == .lt;
}

fn exceptionLess(_: void, left: Event, right: Event) bool {
    const order = mem.order(u8, left.originalStart orelse "", right.originalStart orelse "");
    return order == .lt or (order == .eq and mem.order(u8, left.id, right.id) == .lt);
}

fn writeEvent(doc: *format.Document, zones: *calendar.Zones, event: Event, uid: []const u8, start: calendar.Boundary, master_start: ?calendar.Boundary) !void {
    var part: format.Document = .{ .arena = doc.arena };
    try writeEventProperties(&part, zones, event, uid, start, master_start);
    try doc.bytes.appendSlice(doc.arena, try cards.restore(doc.arena, try part.finish()));
}

fn writeEventProperties(doc: *format.Document, zones: *calendar.Zones, event: Event, uid: []const u8, start: calendar.Boundary, master_start: ?calendar.Boundary) !void {
    try doc.line("BEGIN:VEVENT");
    try doc.raw("UID", uid);
    if (event.lastModifiedDateTime orelse event.createdDateTime) |stamp| {
        if (time.DateTime.parse(stamp) == null) return error.InvalidGraphEventTime;
        try dateStamp(doc, "DTSTAMP", stamp);
    } else {
        try doc.raw("DTSTAMP", try time.DateTime.fromUnix(start.instant()).ical(doc.arena, true));
    }
    try start.write(doc, "DTSTART");
    if (event.end) |end| {
        const finish = try boundary(zones, end, event.originalEndTimeZone, event.isAllDay orelse false);
        try finish.write(doc, "DTEND");
    }
    if (master_start) |master| {
        const original = time.DateTime.parse(event.originalStart orelse return error.InvalidGraphException) orelse return error.InvalidGraphException;
        // Instances report their original start as an absolute UTC instant.
        // An unknown original zone cannot be used to recover a wall time.
        var recurrence_id = master.inZone(original.unix());
        if (master.zone == null and !master.value.date_only) recurrence_id.tzid = null;
        try recurrence_id.write(doc, "RECURRENCE-ID");
    }
    if (event.subject) |subject| try doc.text("SUMMARY", subject);
    if (event.body) |body| {
        const content = body.content orelse "";
        if (same(body.contentType, "html")) {
            try doc.text("DESCRIPTION", try htmlText(doc.arena, content));
            try doc.text("X-ALT-DESC;FMTTYPE=text/html", content);
        } else try doc.optionalText("DESCRIPTION", content);
    }
    if (event.location) |location| try doc.optionalText("LOCATION", location.displayName);
    if (event.isCancelled orelse false) try doc.line("STATUS:CANCELLED");
    if (event.showAs) |show| {
        try doc.raw("TRANSP", if (same(show, "free")) "TRANSPARENT" else "OPAQUE");
        try doc.text("X-MICROSOFT-CDO-BUSYSTATUS", try std.ascii.allocUpperString(doc.arena, show));
    }
    if (event.sensitivity) |sensitivity| {
        try doc.raw("CLASS", if (same(sensitivity, "normal")) "PUBLIC" else if (same(sensitivity, "confidential")) "CONFIDENTIAL" else "PRIVATE");
    }
    if (event.importance) |importance| try doc.raw("PRIORITY", if (same(importance, "high")) "1" else if (same(importance, "low")) "9" else "5");
    if (event.categories) |categories| {
        if (categories.len != 0) try doc.structured("CATEGORIES", categories, ",");
    }
    try dateStamp(doc, "CREATED", event.createdDateTime);
    try dateStamp(doc, "LAST-MODIFIED", event.lastModifiedDateTime);
    if (event.organizer) |organizer| {
        if (organizer.emailAddress) |email| try person(doc, "ORGANIZER", email, "");
    }
    for (event.attendees orelse &.{}) |attendee| try writeAttendee(doc, attendee);
    if (master_start == null) {
        if (event.recurrence) |recurrence| {
            try doc.raw("RRULE", try ruleText(zones, recurrence, start));
            if (!same(recurrence.range.type, "noEnd")) {
                if (try instanceSpan(recurrence, start.value)) |span| {
                    if (start.tzid) |tzid| try zones.use(tzid, span.past_last.year);
                }
            }
        }
        try writeExdates(doc, event, start);
    }
    try doc.optionalText("X-MSGRAPH-WEB-LINK", event.webLink);
    if (event.onlineMeeting) |meeting| {
        if (meeting.joinUrl) |url| {
            if (url.len != 0) try doc.raw("CONFERENCE;VALUE=URI;FEATURE=AUDIO,VIDEO", url);
        }
    }
    if (event.isOnlineMeeting orelse false) {
        if (event.onlineMeeting == null or cleaned(event.onlineMeeting.?.joinUrl).len == 0) try doc.line("X-PIMDIR-ONLINE-MEETING:TRUE");
    }
    try writeStash(doc, event);
    if (event.isReminderOn orelse false) {
        if (event.reminderMinutesBeforeStart) |minutes| {
            if (minutes >= 0) {
                if (!try restoreReminder(doc, event, minutes)) {
                    try doc.line("BEGIN:VALARM");
                    try doc.line("ACTION:DISPLAY");
                    try doc.raw("TRIGGER", try std.fmt.allocPrint(doc.arena, "-PT{d}M", .{minutes}));
                    try doc.line("DESCRIPTION:Reminder");
                    try doc.line("END:VALARM");
                }
            }
        }
    }
    try doc.line("END:VEVENT");
}

pub fn project(arena: Allocator, io: Io, master: Event, exceptions: []const Event) ![]const u8 {
    if (master.id.len == 0) return error.InvalidGraphIdentifier;
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    var events: format.Document = .{ .arena = arena };
    const uid = try eventUid(arena, master);
    const start = try boundary(&zones, master.start orelse return error.InvalidGraphEventTime, master.originalStartTimeZone, master.isAllDay orelse false);
    try writeEvent(&events, &zones, master, uid, start, null);
    const ordered = try arena.dupe(Event, exceptions);
    mem.sort(Event, ordered, {}, exceptionLess);
    for (ordered) |row| {
        const exception = try attachOccurrenceStash(arena, master, row);
        if (exception.seriesMasterId) |id| {
            if (!mem.eql(u8, id, master.id)) return error.InvalidGraphException;
        }
        const exception_start = try boundary(&zones, exception.start orelse return error.InvalidGraphEventTime, exception.originalStartTimeZone, exception.isAllDay orelse false);
        try writeEvent(&events, &zones, exception, uid, exception_start, start);
    }
    try restoreCancelled(&events, master, uid, start);
    var remainder_doc: format.Document = .{ .arena = arena };
    try remainder_doc.line("BEGIN:VCALENDAR");
    try format.appendRemainder(&remainder_doc, try format.unfold(arena, try storedCalendar(arena, master)), &.{"VTIMEZONE"}, &.{ "VERSION", "PRODID", "CALSCALE" });
    try remainder_doc.line("END:VCALENDAR");
    const remainder = try remainder_doc.finish();
    for (try format.components(arena, remainder)) |component| {
        if (same(component.name, "VTIMEZONE")) if (component.value("TZID")) |name| zones.suppress(name);
    }
    var doc: format.Document = .{ .arena = arena };
    try doc.line("BEGIN:VCALENDAR");
    try doc.line("VERSION:2.0");
    try doc.line("PRODID:-//Cairn//Neverest native Graph//EN");
    try zones.write(&doc);
    try doc.bytes.appendSlice(arena, remainder["BEGIN:VCALENDAR\r\n".len .. remainder.len - "END:VCALENDAR\r\n".len]);
    try doc.bytes.appendSlice(arena, try events.finish());
    try doc.line("END:VCALENDAR");
    return doc.finish();
}

pub const Occurrence = struct { original: i64, date: []const u8, desired: ?Event = null };
pub const Encoded = struct {
    master: Event,
    occurrences: []Occurrence,
    scheduled: bool,
    silent: bool,
};

fn graphDate(arena: Allocator, date: ical.Boundary) !DateTimeZone {
    return .{ .dateTime = try date.isoLocal(arena), .timeZone = date.tzid orelse "UTC" };
}

fn weekdayName(code: []const u8) ![]const u8 {
    for (weekday_codes, weekdays) |short, long| if (same(code, short)) return long;
    return error.UnsupportedGraphRecurrence;
}

fn parseNumber(raw: []const u8, min: u32, max: u32) !u32 {
    const value = std.fmt.parseInt(u32, raw, 10) catch return error.UnsupportedGraphRecurrence;
    return if (value >= min and value <= max) value else error.UnsupportedGraphRecurrence;
}

/// Graph supports exactly one daily, weekly, absolute or relative monthly
/// or yearly pattern. Reject rules whose meaning would change on conversion.
pub fn encodeRecurrence(arena: Allocator, raw: []const u8, start: ical.Boundary) !Recurrence {
    var fields: std.StringHashMapUnmanaged([]const u8) = .empty;
    var parts = mem.splitScalar(u8, raw, ';');
    while (parts.next()) |part| {
        const split = mem.findScalar(u8, part, '=') orelse return error.UnsupportedGraphRecurrence;
        const name = try std.ascii.allocUpperString(arena, part[0..split]);
        if (!ical.named(name, &.{ "FREQ", "INTERVAL", "COUNT", "UNTIL", "BYDAY", "BYMONTHDAY", "BYMONTH", "BYSETPOS", "WKST" })) return error.UnsupportedGraphRecurrence;
        const entry = try fields.getOrPut(arena, name);
        if (entry.found_existing or split + 1 == part.len) return error.UnsupportedGraphRecurrence;
        entry.value_ptr.* = part[split + 1 ..];
    }
    const freq = fields.get("FREQ") orelse return error.UnsupportedGraphRecurrence;
    const interval = if (fields.get("INTERVAL")) |value| try parseNumber(value, 1, std.math.maxInt(u32)) else 1;
    const month = if (fields.get("BYMONTH")) |value| try parseNumber(value, 1, 12) else null;
    const month_day = if (fields.get("BYMONTHDAY")) |value| try parseNumber(value, 1, 31) else null;
    const week_start = if (fields.get("WKST")) |value| try weekdayName(value) else "monday";
    var position: ?i32 = if (fields.get("BYSETPOS")) |value| std.fmt.parseInt(i32, value, 10) catch return error.UnsupportedGraphRecurrence else null;
    var days: std.ArrayList([]const u8) = .empty;
    var ordinal_day = false;
    if (fields.get("BYDAY")) |value| {
        var values = mem.splitScalar(u8, value, ',');
        while (values.next()) |day| {
            if (day.len < 2) return error.UnsupportedGraphRecurrence;
            const name = try weekdayName(day[day.len - 2 ..]);
            for (days.items) |held| if (same(held, name)) return error.UnsupportedGraphRecurrence;
            if (day.len != 2) {
                if (position != null or days.items.len != 0) return error.UnsupportedGraphRecurrence;
                position = std.fmt.parseInt(i32, day[0 .. day.len - 2], 10) catch return error.UnsupportedGraphRecurrence;
                ordinal_day = true;
            } else if (ordinal_day) return error.UnsupportedGraphRecurrence;
            try days.append(arena, name);
        }
    }
    const index = if (position) |value| switch (value) {
        1 => "first",
        2 => "second",
        3 => "third",
        4 => "fourth",
        -1 => "last",
        else => return error.UnsupportedGraphRecurrence,
    } else null;
    var pattern: Pattern = .{ .type = "daily", .interval = interval };
    if (same(freq, "DAILY")) {
        if (days.items.len != 0 or position != null or month != null or month_day != null) return error.UnsupportedGraphRecurrence;
    } else if (same(freq, "WEEKLY")) {
        if (position != null or month != null or month_day != null) return error.UnsupportedGraphRecurrence;
        pattern.type = "weekly";
        if (days.items.len == 0) {
            const day_index: usize = @intCast(@mod(@divFloor(start.value.wallSeconds(), 86400) + 4, 7));
            try days.append(arena, weekdays[day_index]);
        }
        pattern.daysOfWeek = days.items;
        pattern.firstDayOfWeek = week_start;
    } else if (same(freq, "MONTHLY")) {
        if (month != null) return error.UnsupportedGraphRecurrence;
        if (days.items.len != 0) {
            if (month_day != null or index == null) return error.UnsupportedGraphRecurrence;
            pattern.type = "relativeMonthly";
            pattern.daysOfWeek = days.items;
            pattern.index = index;
        } else {
            if (position != null) return error.UnsupportedGraphRecurrence;
            pattern.type = "absoluteMonthly";
            pattern.dayOfMonth = month_day orelse start.value.day;
        }
    } else if (same(freq, "YEARLY")) {
        if (days.items.len != 0) {
            if (month_day != null or month == null or index == null) return error.UnsupportedGraphRecurrence;
            pattern.type = "relativeYearly";
            pattern.daysOfWeek = days.items;
            pattern.index = index;
            pattern.month = month;
        } else {
            if (position != null or (month_day != null and month == null)) return error.UnsupportedGraphRecurrence;
            pattern.type = "absoluteYearly";
            pattern.dayOfMonth = month_day orelse start.value.day;
            pattern.month = month orelse start.value.month;
        }
    } else return error.UnsupportedGraphRecurrence;
    var range: Range = .{ .type = "noEnd", .startDate = try start.value.isoDate(arena), .recurrenceTimeZone = start.tzid orelse "UTC" };
    if (fields.get("COUNT")) |raw_count| {
        if (fields.contains("UNTIL")) return error.UnsupportedGraphRecurrence;
        range.type = "numbered";
        range.numberOfOccurrences = try parseNumber(raw_count, 1, std.math.maxInt(u32));
    } else if (fields.get("UNTIL")) |raw_until| {
        var until = time.DateTime.parse(raw_until) orelse return error.UnsupportedGraphRecurrence;
        if (!until.date_only) {
            if (until.offset != null) until = if (start.zone) |zone| zone.wall(until.unix()) else time.DateTime.fromUnix(until.unix());
            // A date range is inclusive in Graph. Do not include the last
            // day's occurrence if the iCalendar instant is before its start.
            if (@mod(until.wallSeconds(), 86400) < @mod(start.value.wallSeconds(), 86400)) until = try calendar.addDays(until, -1);
        }
        if (@divFloor(until.wallSeconds(), 86400) < @divFloor(start.value.wallSeconds(), 86400)) return error.UnsupportedGraphRecurrence;
        range.type = "endDate";
        range.endDate = try until.isoDate(arena);
    }
    return .{ .pattern = pattern, .range = range };
}

fn graphBoundary(series: ical.Series, io: Io, line: format.ContentLine, floating_zone: []const u8, recurring: bool) !ical.Boundary {
    // Imported Outlook documents occasionally use Windows zone names. The
    // shared parser still checks any embedded definition against IANA.
    if (line.param("TZID")) |name| {
        const original = try format.decodeParameter(series.arena, name);
        const mapped = windows.iana(original);
        if (!mem.eql(u8, original, mapped)) {
            var converted = line;
            converted.head = try std.fmt.allocPrint(series.arena, "{s};TZID={s}", .{ line.name, try calendar.parameter(series.arena, mapped) });
            const result = try ical.boundary(series, io, converted, windows.iana(floating_zone), recurring);
            const raw = time.DateTime.parse(line.value) orelse return error.InvalidCalendarBoundary;
            if (format.embeddedInstant(series.components, original, raw)) |instant| {
                if (instant != result.instant()) {
                    if (recurring) return error.UnsupportedCalendarTimeZone;
                    return .{ .value = time.DateTime.fromUnix(instant) };
                }
            }
            return result;
        }
    }
    return ical.boundary(series, io, line, windows.iana(floating_zone), recurring);
}

fn graphEndBoundary(series: ical.Series, io: Io, component: format.Component, start: ical.Boundary, floating_zone: []const u8, recurring: bool) !ical.Boundary {
    if (component.first("DTEND")) |line| {
        if (component.first("DURATION") != null) return error.InvalidCalendarDuration;
        const end = try graphBoundary(series, io, line, floating_zone, recurring);
        if (end.value.date_only != start.value.date_only or end.instant() < start.instant() or (start.value.date_only and end.instant() == start.instant())) return error.InvalidCalendarDuration;
        return end;
    }
    return ical.endBoundary(series, io, component, start, floating_zone, recurring);
}

fn parseOccurrence(series: ical.Series, io: Io, start: ical.Boundary, line: format.ContentLine, floating_zone: []const u8) !Occurrence {
    const occurrence = try graphBoundary(series, io, line, start.tzid orelse floating_zone, true);
    if (occurrence.value.date_only != start.value.date_only) return error.InvalidGraphException;
    const instant = occurrence.instant();
    const local = if (start.zone) |zone| zone.wall(instant) else time.DateTime.fromUnix(instant);
    if (!start.value.date_only and @mod(local.wallSeconds(), 86400) != @mod(start.value.wallSeconds(), 86400)) return error.InvalidGraphException;
    return .{ .original = instant, .date = try local.isoDate(series.arena) };
}

fn optionalEnum(value: ?[]const u8, allowed: []const []const u8) ?[]const u8 {
    for (allowed) |candidate| if (same(value, candidate)) return candidate;
    return null;
}

fn priority(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    const n = std.fmt.parseInt(u8, raw, 10) catch return null;
    return if (n >= 1 and n <= 4) "high" else if (n >= 6 and n <= 9) "low" else if (n == 0 or n == 5) "normal" else null;
}

fn encodeOne(series: ical.Series, io: Io, index: usize, floating_zone: []const u8, start_of_series: ?calendar.Boundary, recurring: bool) !Event {
    const arena = series.arena;
    const component = series.event(index);
    const is_master = index == series.master;
    const properties = try series.properties(index, &.{ "RECURRENCE-ID", "DTSTART", "DTEND", "DURATION", "DTSTAMP", "CREATED", "LAST-MODIFIED", "ORGANIZER", "ATTENDEE", "STATUS", "EXDATE", "X-PIMDIR-ONLINE-MEETING", "CONFERENCE", "X-MSGRAPH-WEB-LINK", "X-MICROSOFT-SKYPETEAMSMEETINGURL", calendar_property, override_property, cancelled_property, quiet_property, reminder_property, "X-CAIRN-ORIGINAL-LINE", "X-CAIRN-CREATE-ID" });
    const start = try graphBoundary(series, io, component.first("DTSTART") orelse return error.MissingCalendarStart, floating_zone, recurring);
    const end = try graphEndBoundary(series, io, component, start, floating_zone, recurring);
    var event: Event = .{
        .id = if (is_master) "local" else try std.fmt.allocPrint(arena, "exception-{d}", .{index}),
        .seriesMasterId = if (is_master) null else "local",
        .iCalUId = series.uid,
        .start = try graphDate(arena, start),
        .end = try graphDate(arena, end),
        .isAllDay = start.value.date_only,
        .subject = try properties.text("SUMMARY"),
        .isReminderOn = false,
        .isCancelled = same(component.value("STATUS"), "CANCELLED"),
        .importance = priority(try properties.text("PRIORITY")) orelse "normal",
    };
    if (event.isCancelled.?) return error.UnsupportedCancelledMaster;
    if (!is_master) {
        const original = try graphBoundary(series, io, component.first("RECURRENCE-ID") orelse return error.InvalidGraphException, floating_zone, recurring);
        event.originalStart = try time.DateTime.isoUtc(original.instant(), arena);
    }
    const description = try properties.text("DESCRIPTION");
    if (try properties.text("X-ALT-DESC")) |html| {
        // DESCRIPTION is also emitted for HTML events. Prefer an edited
        // plain-text DESCRIPTION to old HTML that renders another value.
        if (description == null or mem.eql(u8, description.?, try htmlText(arena, html))) event.body = .{ .contentType = "html", .content = html } else event.body = .{ .contentType = "text", .content = description };
    } else if (description) |text| event.body = .{ .contentType = "text", .content = text };
    if (try properties.text("LOCATION")) |location| event.location = .{ .displayName = location };
    event.showAs = optionalEnum(try properties.text("X-MICROSOFT-CDO-BUSYSTATUS"), &.{ "free", "tentative", "busy", "oof", "workingElsewhere", "unknown" }) orelse if (same(try properties.text("TRANSP"), "TRANSPARENT")) "free" else "busy";
    // TRANSP is a projection of the Graph busy status, not another field.
    _ = properties.take("TRANSP");
    event.sensitivity = if (optionalEnum(try properties.text("CLASS"), &.{ "PUBLIC", "PRIVATE", "CONFIDENTIAL" })) |class| if (same(class, "PUBLIC")) "normal" else if (same(class, "CONFIDENTIAL")) "confidential" else "private" else "normal";
    var categories: std.ArrayList([]const u8) = .empty;
    while (properties.take("CATEGORIES")) |entry| {
        for (try format.splitUnescaped(arena, entry.line.value, ',')) |value| try categories.append(arena, try format.unescape(arena, value));
    }
    event.categories = categories.items;
    var attendees: std.ArrayList(Attendee) = .empty;
    for (component.properties.items) |line| {
        if (line.is("ATTENDEE")) {
            const address = try ical.email(line);
            for (attendees.items) |attendee| if (same(attendee.emailAddress.?.address, address)) return error.InvalidCalendarAttendee;
            try attendees.append(arena, .{
                .emailAddress = .{ .address = address, .name = try ical.displayName(arena, line) },
                .type = if (same(line.param("CUTYPE"), "RESOURCE")) "resource" else if (same(line.param("ROLE"), "OPT-PARTICIPANT")) "optional" else "required",
            });
        } else if (line.is("ORGANIZER")) {
            if (event.organizer != null) return error.InvalidCalendarAttendee;
            event.organizer = .{ .emailAddress = .{ .address = try ical.email(line), .name = try ical.displayName(arena, line) } };
        }
    }
    event.attendees = attendees.items;
    if (properties.take("RRULE")) |rule| {
        if (!is_master or properties.take("RRULE") != null) return error.UnsupportedGraphRecurrence;
        event.recurrence = try encodeRecurrence(arena, rule.line.value, start);
        event.type = "seriesMaster";
    }
    if (component.first("RDATE") != null or component.first("EXRULE") != null) return error.UnsupportedGraphRecurrence;
    if (is_master and same(component.value("X-PIMDIR-ONLINE-MEETING"), "TRUE")) {
        event.isOnlineMeeting = true;
        event.onlineMeetingProvider = "teamsForBusiness";
    }
    var extra: format.Document = .{ .arena = arena };
    for (series.components, 0..) |child, child_index| {
        if (child.parent != index) continue;
        if (same(child.name, "VALARM")) {
            if (!event.isReminderOn.?) if (reminderValue(child)) |minutes| {
                event.isReminderOn = true;
                event.reminderMinutesBeforeStart = minutes;
                var original: format.Document = .{ .arena = arena };
                try series.writeTree(&original, child_index);
                try extra.raw(reminder_property, try std.fmt.allocPrint(arena, "{d}|{s}", .{ minutes, try encodeBase64(arena, try original.finish()) }));
                continue;
            };
        } else if (!std.ascii.startsWithIgnoreCase(child.name, "X-")) return error.UnsupportedCalendarComponent;
        try series.writeTree(&extra, child_index);
    }
    // The canonical event makes ordinary formatted fields comparable. The
    // stash retains the UID, unsupported fields, and lossless overlays.
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    const projected_start = try boundary(&zones, event.start.?, null, start.value.date_only);
    var canonical: format.Document = .{ .arena = arena };
    try writeEvent(&canonical, &zones, event, try format.escape(arena, series.uid orelse "local"), projected_start, start_of_series);
    var remainder_properties = properties;
    if (!is_master) {
        var retained: std.ArrayList(cards.Entry) = .empty;
        for (properties.entries) |entry| if (!entry.line.is("UID")) try retained.append(arena, entry);
        remainder_properties.entries = retained.items;
    }
    const remainder = mem.trim(u8, try mem.concat(arena, u8, &.{ try remainder_properties.stash(try canonical.finish(), null), "\n", try extra.finish() }), "\r\n");
    try setStash(arena, &event, remainder);
    return event;
}

fn addOccurrence(arena: Allocator, list: *std.ArrayList(Occurrence), occurrence: Occurrence) !void {
    for (list.items) |existing| {
        if (existing.original != occurrence.original and !mem.eql(u8, existing.date, occurrence.date)) continue;
        // EXDATE and a cancelled VEVENT can name the same occurrence.
        if (existing.desired == null and occurrence.desired == null) return;
        return error.DuplicateCalendarException;
    }
    try list.append(arena, occurrence);
}

pub fn encode(arena: Allocator, io: Io, body: []const u8, floating_zone: []const u8, key: ?[]const u8) !Encoded {
    const series = try ical.Series.parse(arena, body);
    const component = series.event(series.master);
    const recurring = component.first("RRULE") != null;
    const start = try graphBoundary(series, io, component.first("DTSTART") orelse return error.MissingCalendarStart, floating_zone, recurring);
    var master = try encodeOne(series, io, series.master, floating_zone, null, recurring);
    const actual_zone = start.tzid orelse floating_zone;
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    const projected_start = try boundary(&zones, master.start.?, null, start.value.date_only);
    var occurrences: std.ArrayList(Occurrence) = .empty;
    var remainder: format.Document = .{ .arena = arena };
    for (try stash(arena, master)) |raw| if (format.ContentLine.parse(raw) != null) try remainder.line(raw);
    const calendar_body = try series.remainder();
    if (calendar_body.len != 0) try remainder.raw(calendar_property, try encodeBase64(arena, calendar_body));
    if (key) |value| {
        master.transactionId = value;
        try remainder.raw("X-CAIRN-CREATE-ID", value);
    }
    for (component.properties.items) |line| {
        if (!line.is("EXDATE")) continue;
        if (!recurring) return error.UnsupportedGraphRecurrence;
        var values = mem.splitScalar(u8, line.value, ',');
        while (values.next()) |value| {
            var individual = line;
            individual.value = value;
            try addOccurrence(arena, &occurrences, try parseOccurrence(series, io, start, individual, actual_zone));
        }
    }
    for (series.exceptions) |index| {
        if (!recurring) return error.UnsupportedGraphRecurrence;
        const exception = series.event(index);
        var occurrence = try parseOccurrence(series, io, start, exception.first("RECURRENCE-ID").?, actual_zone);
        if (same(exception.value("STATUS"), "CANCELLED")) {
            var original: format.Document = .{ .arena = arena };
            try series.writeTree(&original, index);
            try remainder.raw(cancelled_property, try std.fmt.allocPrint(arena, "{s}|{s}", .{ occurrence.date, try encodeBase64(arena, try original.finish()) }));
        } else {
            occurrence.desired = try encodeOne(series, io, index, actual_zone, projected_start, true);
            occurrence.desired.?.originalStart = try time.DateTime.isoUtc(occurrence.original, arena);
            const value = try stashBody(arena, occurrence.desired.?);
            const moved = try boundary(&zones, occurrence.desired.?.start.?, null, occurrence.desired.?.isAllDay orelse false);
            try remainder.raw(override_property, try std.fmt.allocPrint(arena, "{d}|{s}|{d}", .{ occurrence.original, try encodeBase64(arena, value), moved.instant() }));
        }
        try addOccurrence(arena, &occurrences, occurrence);
    }
    const bytes = try remainder.finish();
    // Exchange's extended property is finite. Preserve the local original
    // instead of silently truncating calendar or exception data.
    if (bytes.len > 64 * 1024) return error.CalendarStashTooLarge;
    try setStash(arena, &master, bytes);
    const scheduled = ical.scheduled(series);
    var has_attendees = (master.attendees.?.len != 0);
    var silent = has_attendees and !scheduled;
    for (series.components) |child| {
        for (child.properties.items) |line| {
            if (!line.is("ATTENDEE")) continue;
            has_attendees = true;
            if (ical.named(line.param("SCHEDULE-AGENT") orelse "SERVER", &.{ "NONE", "CLIENT" })) silent = true;
        }
    }
    return .{ .master = master, .occurrences = occurrences.items, .scheduled = scheduled, .silent = has_attendees and silent };
}

pub fn invalidLocal(err: anyerror) bool {
    return switch (err) {
        error.InvalidPimDocument, error.InvalidPimLine, error.UnsupportedCalendarComponent, error.MultipleCalendarIdentities, error.UnsupportedRecurrenceRange, error.InvalidCalendarAttendee, error.InvalidCalendarBoundary, error.UnsupportedCalendarTimeZone, error.InvalidCalendarDuration, error.InvalidCalendarRange, error.CalendarStashTooLarge, error.UnsupportedCancelledMaster, error.MissingCalendarStart, error.InvalidGraphException, error.UnsupportedGraphRecurrence, error.DuplicateCalendarException => true,
        else => false,
    };
}

pub fn quietMaster(arena: Allocator, expected: Event) !Event {
    var result = expected;
    result.attendees = &.{};
    try setStash(arena, &result, try mem.concat(arena, u8, &.{ try stashBody(arena, expected), "\n" ++ quiet_property ++ ":TRUE" }));
    return result;
}

fn textEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return mem.eql(u8, a orelse "", b orelse "");
}

fn bodyText(arena: Allocator, event: Event) ![]const u8 {
    const body = event.body orelse return "";
    const content = body.content orelse "";
    return if (same(body.contentType, "html")) htmlText(arena, content) else mem.trim(u8, content, " \r\n\t");
}

fn sameDate(zones: *calendar.Zones, expected: Event, observed: Event, start: bool, recurring: bool) !bool {
    const a = (if (start) expected.start else expected.end) orelse return (if (start) observed.start else observed.end) == null;
    const b = (if (start) observed.start else observed.end) orelse return false;
    const x = try boundary(zones, a, if (start) expected.originalStartTimeZone else expected.originalEndTimeZone, expected.isAllDay orelse false);
    const y = try boundary(zones, b, if (start) observed.originalStartTimeZone else observed.originalEndTimeZone, observed.isAllDay orelse false);
    if (x.value.date_only != y.value.date_only) return false;
    if (x.value.date_only) return x.value.wallSeconds() == y.value.wallSeconds();
    if (x.instant() != y.instant()) return false;
    return !recurring or same(x.tzid orelse "UTC", y.tzid orelse "UTC");
}

fn sameStrings(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left) |a| {
        var count: usize = 0;
        for (right) |b| if (same(a, b)) {
            count += 1;
        };
        if (count != 1) return false;
    }
    return true;
}

fn samePattern(expected: ?Recurrence, observed: ?Recurrence) bool {
    const a = expected orelse return observed == null;
    const b = observed orelse return false;
    const x = a.pattern;
    const y = b.pattern;
    if (!same(x.type, y.type) or (x.interval orelse 1) != (y.interval orelse 1)) return false;
    const freq = frequency(x) catch return false;
    switch (freq) {
        .daily => {},
        .weekly => if (!sameStrings(x.daysOfWeek orelse &.{}, y.daysOfWeek orelse &.{}) or !same(x.firstDayOfWeek orelse "monday", y.firstDayOfWeek orelse "sunday")) return false,
        .absoluteMonthly => if (x.dayOfMonth != y.dayOfMonth) return false,
        .relativeMonthly => if (!sameStrings(x.daysOfWeek orelse &.{}, y.daysOfWeek orelse &.{}) or !textEqual(x.index, y.index)) return false,
        .absoluteYearly => if (x.dayOfMonth != y.dayOfMonth or x.month != y.month) return false,
        .relativeYearly => if (!sameStrings(x.daysOfWeek orelse &.{}, y.daysOfWeek orelse &.{}) or !textEqual(x.index, y.index) or x.month != y.month) return false,
    }
    const left = a.range;
    const right = b.range;
    if (!same(left.type, right.type) or !mem.eql(u8, left.startDate, right.startDate)) return false;
    if (same(left.type, "numbered") and left.numberOfOccurrences != right.numberOfOccurrences) return false;
    if (same(left.type, "endDate") and !textEqual(left.endDate, right.endDate)) return false;
    if (left.recurrenceTimeZone != null and right.recurrenceTimeZone != null and !same(zoneName(left.recurrenceTimeZone), zoneName(right.recurrenceTimeZone))) return false;
    return true;
}

fn sameAttendees(left: []const Attendee, right: []const Attendee) bool {
    if (left.len != right.len) return false;
    for (left) |a| {
        const email = a.emailAddress orelse return false;
        var count: usize = 0;
        for (right) |b| {
            const other = b.emailAddress orelse continue;
            if (!same(email.address, other.address orelse "")) continue;
            if (!same(a.type orelse "required", b.type orelse "required")) return false;
            count += 1;
        }
        if (count != 1) return false;
    }
    return true;
}

pub fn organizerAddress(event: Event) ?[]const u8 {
    return ((event.organizer orelse return null).emailAddress orelse return null).address;
}

pub fn hasAttendees(event: Event) bool {
    return if (event.attendees) |attendees| attendees.len != 0 else false;
}

pub fn sameInvitees(left: Event, right: Event) bool {
    const a = if (left.attendees) |value| value else &.{};
    const b = if (right.attendees) |value| value else &.{};
    return sameAttendees(a, b);
}

pub fn withoutInvitees(event: Event) Event {
    var result = event;
    result.attendees = &.{};
    return result;
}

pub fn scheduleChanged(arena: Allocator, io: Io, previous: Event, desired: Event) !bool {
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    return !samePattern(previous.recurrence, desired.recurrence) or !try sameDate(&zones, previous, desired, true, previous.recurrence != null);
}

pub fn cancelledDates(arena: Allocator, master: Event) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    for (master.cancelledOccurrences orelse &.{}) |raw| {
        const date = if (mem.findScalarLast(u8, raw, '.')) |last| raw[last + 1 ..] else raw;
        const value = time.DateTime.parse(date) orelse return error.InvalidGraphException;
        if (!value.date_only) return error.InvalidGraphException;
        try result.append(arena, try value.isoDate(arena));
    }
    return result.items;
}

/// Compare just the server fields this connector can write. Change keys,
/// response status, generated links and an implicit organizer are not
/// independent body edits; those server-only facets are preserved in PATCH.
pub fn matchesCore(arena: Allocator, io: Io, expected: Event, observed: Event, master: bool) !bool {
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    if (!try sameDate(&zones, expected, observed, true, master and expected.recurrence != null) or !try sameDate(&zones, expected, observed, false, master and expected.recurrence != null)) return false;
    if (!textEqual(expected.subject, observed.subject) or !mem.eql(u8, try bodyText(arena, expected), try bodyText(arena, observed))) return false;
    const a = if (expected.location) |location| location.displayName else null;
    const b = if (observed.location) |location| location.displayName else null;
    if (!textEqual(a, b)) return false;
    if (!same(expected.showAs orelse "busy", observed.showAs orelse "busy") or !same(expected.sensitivity orelse "normal", observed.sensitivity orelse "normal") or !same(expected.importance orelse "normal", observed.importance orelse "normal")) return false;
    if ((expected.isCancelled orelse false) != (observed.isCancelled orelse false)) return false;
    if ((expected.isReminderOn orelse false) != (observed.isReminderOn orelse false)) return false;
    if ((expected.isReminderOn orelse false) and expected.reminderMinutesBeforeStart != observed.reminderMinutesBeforeStart) return false;
    if (!sameStrings(expected.categories orelse &.{}, observed.categories orelse &.{}) or !sameAttendees(expected.attendees orelse &.{}, observed.attendees orelse &.{})) return false;
    if (master and !samePattern(expected.recurrence, observed.recurrence)) return false;
    if (organizerAddress(expected)) |address| if (!same(address, organizerAddress(observed) orelse "")) return false;
    if ((expected.isOnlineMeeting orelse false) and !(observed.isOnlineMeeting orelse false) and observed.onlineMeeting == null) return false;
    return true;
}

fn filteredStash(arena: Allocator, event: Event, master: bool) ![]const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    for (try stash(arena, event)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (ical.named(line.name, &.{ "UID", "X-CAIRN-CREATE-ID", quiet_property, calendar_property, override_property })) continue;
        if (!master and line.is(cancelled_property)) continue;
        try result.append(arena, raw);
    }
    return mem.join(arena, "\n", result.items);
}

pub fn matchesStash(arena: Allocator, io: Io, expected: Event, observed: Event, master: bool) !bool {
    if (!try cards.equivalent(arena, try filteredStash(arena, expected, master), try filteredStash(arena, observed, master))) return false;
    if (!master) return true;
    if (expected.iCalUId != null and !mem.eql(u8, try eventUid(arena, expected), try eventUid(arena, observed))) return false;
    if (try cards.equivalent(arena, try storedCalendar(arena, expected), try storedCalendar(arena, observed))) return true;
    // The projection of an unstashed IANA zone contains a synthesized
    // VTIMEZONE. A desired document may include this exact definition.
    const left = try ical.Series.parse(arena, try project(arena, io, expected, &.{}));
    const right = try ical.Series.parse(arena, try project(arena, io, observed, &.{}));
    return cards.equivalent(arena, try left.remainder(), try right.remainder());
}

pub fn matches(arena: Allocator, io: Io, expected: Event, observed: Event, master: bool) !bool {
    return try matchesCore(arena, io, expected, observed, master) and try matchesStash(arena, io, expected, observed, master);
}

fn emptyBody(arena: Allocator) !std.json.Value {
    var object: std.json.ObjectMap = .{};
    try object.put(arena, "contentType", .{ .string = "text" });
    try object.put(arena, "content", .{ .string = "" });
    return .{ .object = object };
}

pub fn writable(arena: Allocator, event: Event, creating: bool, master: bool) !std.json.ObjectMap {
    const bytes = try std.json.Stringify.valueAlloc(arena, event, .{ .emit_null_optional_fields = false });
    var result = (try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})).object;
    for ([_][]const u8{ "id", "iCalUId", "changeKey", "@odata.etag", "createdDateTime", "lastModifiedDateTime", "type", "seriesMasterId", "originalStart", "originalStartTimeZone", "originalEndTimeZone", "organizer", "isCancelled", "webLink", "onlineMeeting", "cancelledOccurrences" }) |field| _ = result.orderedRemove(field);
    if (!creating) _ = result.orderedRemove("transactionId");
    if (!master) {
        _ = result.orderedRemove("recurrence");
        _ = result.orderedRemove("singleValueExtendedProperties");
    }
    if (!(event.isOnlineMeeting orelse false)) {
        _ = result.orderedRemove("isOnlineMeeting");
        _ = result.orderedRemove("onlineMeetingProvider");
    }
    if (event.attendees) |_| {
        if (result.getPtr("attendees")) |attendees| {
            for (attendees.array.items) |*attendee| _ = attendee.object.orderedRemove("status");
        }
    }
    if (!creating) {
        if (!result.contains("subject")) try result.put(arena, "subject", .{ .string = "" });
        if (!result.contains("body")) try result.put(arena, "body", try emptyBody(arena));
        if (!result.contains("location")) {
            var location: std.json.ObjectMap = .{};
            try location.put(arena, "displayName", .{ .string = "" });
            try result.put(arena, "location", .{ .object = location });
        }
        if (master and !result.contains("recurrence")) try result.put(arena, "recurrence", .null);
    }
    return result;
}

fn mergeStash(arena: Allocator, expected: Event, observed: Event, retain_quiet: bool) !Event {
    var merged = expected;
    var doc: format.Document = .{ .arena = arena };
    for (try stash(arena, expected)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (ical.named(line.name, &.{ "X-CAIRN-CREATE-ID", quiet_property })) continue;
        try doc.line(raw);
    }
    if (try creationMarker(arena, observed)) |key| try doc.raw("X-CAIRN-CREATE-ID", key);
    if (retain_quiet and try quiet(arena, observed)) try doc.raw(quiet_property, "TRUE");
    try setStash(arena, &merged, try doc.finish());
    return merged;
}

fn sameFullStash(arena: Allocator, expected: Event, observed: Event) !bool {
    return cards.equivalent(arena, try stashBody(arena, expected), try stashBody(arena, observed));
}

/// Use a PATCH of only managed changed fields, and update only our single
/// extended-property id. An instance carries its stash on the master.
pub fn patch(arena: Allocator, io: Io, expected: Event, observed: Event, master: bool, finish_quiet: bool) !std.json.ObjectMap {
    const desired = if (master) try mergeStash(arena, expected, observed, !finish_quiet) else expected;
    var result = try writes.changed(arena, try writable(arena, desired, false, master), try writable(arena, observed, false, master));
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    if (try sameDate(&zones, expected, observed, true, master and expected.recurrence != null)) _ = result.orderedRemove("start");
    if (try sameDate(&zones, expected, observed, false, master and expected.recurrence != null)) _ = result.orderedRemove("end");
    if (mem.eql(u8, try bodyText(arena, expected), try bodyText(arena, observed))) _ = result.orderedRemove("body");
    if (sameAttendees(if (expected.attendees) |value| value else &.{}, if (observed.attendees) |value| value else &.{})) _ = result.orderedRemove("attendees");
    if (sameStrings(expected.categories orelse &.{}, observed.categories orelse &.{})) _ = result.orderedRemove("categories");
    if (master and samePattern(expected.recurrence, observed.recurrence)) _ = result.orderedRemove("recurrence");
    if ((observed.isOnlineMeeting orelse false) or observed.onlineMeeting != null) {
        _ = result.orderedRemove("isOnlineMeeting");
        _ = result.orderedRemove("onlineMeetingProvider");
    }
    if (master and try sameFullStash(arena, desired, observed)) _ = result.orderedRemove("singleValueExtendedProperties");
    return result;
}

test "Graph recurring event uses the original wall zone, exceptions and stashed identity" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    if (try time.Zone.load(arena, std.testing.io, "America/New_York") == null) return error.SkipZigTest;
    const master: Event = .{
        .id = "series",
        .iCalUId = "graph-uid",
        .changeKey = "v1",
        .subject = "Weekly planning",
        .type = "seriesMaster",
        .start = .{ .dateTime = "2026-10-26T14:00:00.0000000", .timeZone = "UTC" },
        .end = .{ .dateTime = "2026-10-26T14:30:00.0000000", .timeZone = "UTC" },
        .originalStartTimeZone = "Eastern Standard Time",
        .originalEndTimeZone = "Eastern Standard Time",
        .recurrence = .{ .pattern = .{ .type = "weekly", .daysOfWeek = &.{"monday"}, .firstDayOfWeek = "monday" }, .range = .{ .type = "endDate", .startDate = "2026-10-26", .endDate = "2026-12-01" } },
        .cancelledOccurrences = &.{"OID.2026-11-09"},
        .singleValueExtendedProperties = &.{.{ .id = stash_id, .value = "UID:local-series\nX-FIXTURE:retained\nBEGIN:VALARM\nACTION:AUDIO\nTRIGGER:-PT10M\nEND:VALARM" }},
        .organizer = .{ .emailAddress = .{ .address = "Organizer@example.invalid", .name = "A \"Name\"" } },
        .attendees = &.{.{ .emailAddress = .{ .address = "Attendee@example.invalid", .name = "A, Person" }, .type = "optional", .status = .{ .response = "accepted" } }},
    };
    const exceptions: []const Event = &.{.{
        .id = "ex",
        .seriesMasterId = "series",
        .originalStart = "2026-11-02T15:00:00Z",
        .originalStartTimeZone = "Eastern Standard Time",
        .subject = "Moved",
        .start = .{ .dateTime = "2026-11-02T16:00:00.0000000", .timeZone = "UTC" },
    }};
    const body = try project(arena, std.testing.io, master, exceptions);
    const derived = try format.deriveCalendar(arena, std.testing.io, body);
    try std.testing.expectEqualStrings("local-series", derived.link);
    try std.testing.expectEqualStrings("Weekly planning", derived.summary.?.title);
    try std.testing.expectEqualStrings("20261026T100000", derived.summary.?.dtstart.?.value);
    try std.testing.expectEqualStrings("America/New_York", derived.summary.?.dtstart.?.tzid.?);
    try std.testing.expectEqualStrings("2026-10-26T14:00:00Z", derived.sort_key);
    try std.testing.expectEqualStrings("20261202T045959Z", derived.summary.?.until.?);
    const parsed = try format.components(arena, body);
    const event = format.calendarMaster(parsed).?;
    try std.testing.expectEqualStrings("FREQ=WEEKLY;BYDAY=MO;WKST=MO;UNTIL=20261202T045959Z", event.value("RRULE").?);
    try std.testing.expectEqualStrings("20261109T100000", event.value("EXDATE").?);
    try std.testing.expectEqualStrings("A \"Name\"", derived.summary.?.people[0].name.?);
    try std.testing.expectEqualStrings("A, Person", derived.summary.?.people[1].name.?);
    var found = false;
    for (parsed) |component| {
        if (component.value("RECURRENCE-ID")) |recurrence_id| {
            try std.testing.expectEqualStrings("20261102T100000", recurrence_id);
            try std.testing.expectEqualStrings("20261102T110000", component.value("DTSTART").?);
            try std.testing.expectEqualStrings("local-series", component.value("UID").?);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "Graph all-day projection and HTML content remain readable" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const event: Event = .{
        .id = "all-day",
        .iCalUId = "uid",
        .isAllDay = true,
        .subject = "Holiday",
        .start = .{ .dateTime = "2026-12-25T00:00:00", .timeZone = "UTC" },
        .end = .{ .dateTime = "2026-12-26T00:00:00", .timeZone = "UTC" },
        .body = .{ .contentType = "html", .content = "<html><head><title>Ignored</title></head><body><p>Happy &amp; safe</p><p>2026 &#x1F600;</p></body></html>" },
    };
    const raw = try project(arena, std.testing.io, event, &.{});
    const derived = try format.deriveCalendar(arena, std.testing.io, raw);
    try std.testing.expectEqualStrings("20261225", derived.summary.?.dtstart.?.value);
    try std.testing.expect(derived.summary.?.dtstart.?.date);
    try std.testing.expectEqualStrings("20261226", derived.summary.?.dtend.?);
    const parsed = try format.components(arena, raw);
    const master = format.calendarMaster(parsed).?;
    try std.testing.expectEqualStrings("Happy & safe\n2026 😀", (try master.text(arena, "DESCRIPTION")).?);
    try std.testing.expectEqualStrings(event.body.?.content.?, (try master.text(arena, "X-ALT-DESC")).?);
}

test "Graph Exchange UID unwrapping and numbered and unbounded recurrence spans" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const marker = "vCal-Uid\x01\x00\x00\x00";
    const payload = marker ++ "imported-uid\x00";
    var bytes: [24 + payload.len]u8 = @splat(0);
    mem.writeInt(u32, bytes[20..24], payload.len, .little);
    @memcpy(bytes[24..], payload);
    const hex = std.fmt.bytesToHex(bytes, .upper);
    const wrapped = try std.fmt.allocPrint(arena, "040000008200E00074C5B7101A82E008{s}", .{&hex});
    try std.testing.expectEqualStrings("imported-uid", try originalUid(arena, wrapped));
    try std.testing.expectEqualStrings("040000008200E00074C5B7101A82E008ZZ", try originalUid(arena, "040000008200E00074C5B7101A82E008ZZ"));
    const today = time.DateTime.parse("2026-12-30").?;
    const open: Recurrence = .{ .pattern = .{ .type = "weekly" }, .range = .{ .type = "noEnd", .startDate = "2000-01-01" } };
    const span = (try instanceSpan(open, today)).?;
    try std.testing.expectEqualStrings("2021-12-30", try span.first.isoDate(arena));
    try std.testing.expectEqualStrings("2031-12-30", try span.past_last.isoDate(arena));
    const counted: Recurrence = .{
        .pattern = .{ .type = "relativeYearly", .month = 6, .daysOfWeek = &.{ "monday", "tuesday" }, .index = "last", .interval = 2 },
        .range = .{ .type = "numbered", .startDate = "2026-06-30", .numberOfOccurrences = 4 },
    };
    const numbered_span = (try instanceSpan(counted, today)).?;
    try std.testing.expectEqualStrings("2034-07-01", try numbered_span.past_last.isoDate(arena));
    var zones: calendar.Zones = .{ .arena = arena, .io = std.testing.io };
    const start: calendar.Boundary = .{ .value = time.DateTime.parse("20260630").? };
    try std.testing.expectEqualStrings("FREQ=YEARLY;BYMONTH=6;BYDAY=MO,TU;BYSETPOS=-1;INTERVAL=2;COUNT=4", try ruleText(&zones, counted, start));
}

test "Graph reverse event projection preserves series identity, cancellations and per-occurrence stash" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const raw = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:Work\r\nBEGIN:VEVENT\r\nUID:series-write\r\nDTSTART:20261227T130000Z\r\nDURATION:PT30M\r\nSUMMARY:Planning\r\nRRULE:FREQ=DAILY;COUNT=3\r\nX-FIXTURE:master\r\nBEGIN:VALARM\r\nACTION:DISPLAY\r\nTRIGGER:-PT15M\r\nDESCRIPTION:Custom reminder\r\nEND:VALARM\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:series-write\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T150000Z\r\nDTEND:20261228T153000Z\r\nSUMMARY:Moved\r\nX-FIXTURE:exception\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:series-write\r\nRECURRENCE-ID:20261229T130000Z\r\nSTATUS:CANCELLED\r\nX-FIXTURE:cancelled detail\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const encoded = try encode(a, std.testing.io, raw, "UTC", "0123456789abcdef");
    try std.testing.expectEqualStrings("0123456789abcdef", (try creationMarker(a, encoded.master)).?);
    try std.testing.expectEqualStrings("daily", encoded.master.recurrence.?.pattern.type);
    try std.testing.expectEqual(@as(u32, 3), encoded.master.recurrence.?.range.numberOfOccurrences.?);
    try std.testing.expectEqualStrings("2026-12-27T13:30:00", encoded.master.end.?.dateTime);
    var master = encoded.master;
    master.cancelledOccurrences = &.{"OID.2026-12-29"};
    var moved = encoded.occurrences[0].desired.?;
    moved.singleValueExtendedProperties = null;
    const canonical = try project(a, std.testing.io, master, &.{moved});
    try std.testing.expect(mem.find(u8, canonical, "EXDATE:20261229T130000Z") != null);
    try std.testing.expect(mem.find(u8, canonical, "X-WR-CALNAME:Work") != null);
    try std.testing.expect(mem.find(u8, canonical, "DESCRIPTION:Custom reminder") != null);
    try std.testing.expect(mem.find(u8, canonical, "X-FIXTURE:exception") != null);
    try std.testing.expect(mem.find(u8, canonical, "X-FIXTURE:cancelled detail") != null);
    try std.testing.expect(mem.find(u8, canonical, "X-CAIRN-") == null);
    try std.testing.expect(try matches(a, std.testing.io, encoded.master, master, true));
    master.subject = "Remote edit";
    try std.testing.expect(!try matches(a, std.testing.io, encoded.master, master, true));
    _ = try writable(a, encoded.master, true, true);
    const changed = try patch(a, std.testing.io, encoded.master, master, true, false);
    try std.testing.expect(changed.contains("subject"));
    const start: ical.Boundary = .{ .value = time.DateTime.parse("20261227T130000Z").? };
    const nth = try encodeRecurrence(a, "FREQ=MONTHLY;BYDAY=MO,WE;BYSETPOS=-1;INTERVAL=2", start);
    try std.testing.expectEqualStrings("relativeMonthly", nth.pattern.type);
    try std.testing.expectEqualStrings("last", nth.pattern.index.?);
    try std.testing.expectError(error.UnsupportedGraphRecurrence, encodeRecurrence(a, "FREQ=MONTHLY;BYDAY=1MO,1WE", start));
}

test "Graph recurring write keeps Windows-zone wall time and inclusive UTC end semantics" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    if (try time.Zone.load(arena, std.testing.io, "America/New_York") == null) return error.SkipZigTest;
    const raw = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:wall-zone\r\nDTSTART;TZID=Eastern Standard Time:20260308T090000\r\nDTEND;TZID=Eastern Standard Time:20260308T093000\r\nRRULE:FREQ=WEEKLY;BYDAY=SU;UNTIL=20260315T125900Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const encoded = try encode(arena, std.testing.io, raw, "UTC", null);
    try std.testing.expectEqualStrings("America/New_York", encoded.master.start.?.timeZone.?);
    try std.testing.expectEqualStrings("2026-03-08T09:00:00", encoded.master.start.?.dateTime);
    try std.testing.expectEqualStrings("2026-03-14", encoded.master.recurrence.?.range.endDate.?);
}
