//! Google Calendar structured event projection, preserving the event series
//! identity and the Calendula private extended-property remainder.
const std = @import("std");
const format = @import("pim_format.zig");
const time = @import("pim_time.zig");
const calendar = @import("pim_calendar.zig");
const ical = @import("ical_write.zig");
const cards = @import("vcard_write.zig");
const writes = @import("pim_write.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const event_stash = "calendula.ical.";
pub const calendar_stash = "calendula.vcal.";
const creation_key = "cairn.creation";
pub const quiet_key = "cairn.quiet";
const schedule_property = "X-CAIRN-SCHEDULE-AGENT";
const reminder_property = "X-CAIRN-REMINDER";

pub const DateTime = struct {
    date: ?[]const u8 = null,
    dateTime: ?[]const u8 = null,
    timeZone: ?[]const u8 = null,
};
const Person = struct { email: ?[]const u8 = null, displayName: ?[]const u8 = null };
const Attendee = struct {
    email: ?[]const u8 = null,
    displayName: ?[]const u8 = null,
    responseStatus: ?[]const u8 = null,
    optional: ?bool = null,
    resource: ?bool = null,
    comment: ?[]const u8 = null,
    additionalGuests: ?u32 = null,
};
const EntryPoint = struct { entryPointType: ?[]const u8 = null, uri: ?[]const u8 = null, label: ?[]const u8 = null };
const Reminder = struct { method: ?[]const u8 = null, minutes: ?u32 = null };
const Reminders = struct { useDefault: ?bool = null, overrides: ?[]const Reminder = null };
const Extension = struct { private: ?std.json.ArrayHashMap([]const u8) = null, shared: ?std.json.ArrayHashMap([]const u8) = null };
const Conference = struct {
    entryPoints: ?[]const EntryPoint = null,
    createRequest: ?struct {
        requestId: ?[]const u8 = null,
        conferenceSolutionKey: ?struct { type: []const u8 } = null,
        status: ?struct { statusCode: ?[]const u8 = null } = null,
    } = null,
};

pub const Event = struct {
    id: []const u8,
    etag: ?[]const u8 = null,
    iCalUID: ?[]const u8 = null,
    recurringEventId: ?[]const u8 = null,
    originalStartTime: ?DateTime = null,
    summary: ?[]const u8 = null,
    description: ?[]const u8 = null,
    location: ?[]const u8 = null,
    status: ?[]const u8 = null,
    transparency: ?[]const u8 = null,
    visibility: ?[]const u8 = null,
    sequence: ?i64 = null,
    created: ?[]const u8 = null,
    updated: ?[]const u8 = null,
    start: ?DateTime = null,
    end: ?DateTime = null,
    recurrence: ?[]const []const u8 = null,
    organizer: ?Person = null,
    attendees: ?[]const Attendee = null,
    htmlLink: ?[]const u8 = null,
    hangoutLink: ?[]const u8 = null,
    conferenceData: ?Conference = null,
    reminders: ?Reminders = null,
    extendedProperties: ?Extension = null,

    pub fn cancelled(self: Event) bool {
        return same(self.status, "cancelled");
    }

    pub fn recurring(self: Event) bool {
        return if (self.recurrence) |rows| rows.len != 0 else false;
    }
};

fn same(value: ?[]const u8, expected: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value orelse "", expected);
}

fn projectBoundary(zones: *calendar.Zones, value: DateTime) !calendar.Boundary {
    if (value.date) |date| {
        var parsed = time.DateTime.parse(date) orelse return error.InvalidGoogleEventTime;
        parsed.date_only = true;
        return .{ .value = parsed };
    }
    var parsed = time.DateTime.parse(value.dateTime orelse return error.InvalidGoogleEventTime) orelse return error.InvalidGoogleEventTime;
    parsed.date_only = false;
    if (value.timeZone) |name| {
        if (!calendar.isUtc(name)) {
            const zone = try zones.load(name);
            if (parsed.offset != null) {
                if (zone) |known| {
                    parsed = known.wall(parsed.unix());
                } else return .{ .value = time.DateTime.fromUnix(parsed.unix()) };
            }
            try zones.use(name, parsed.year);
            return .{ .value = parsed, .tzid = name, .zone = zone };
        }
        return .{ .value = time.DateTime.fromUnix(parsed.unix()) };
    }
    return if (parsed.offset != null) .{ .value = time.DateTime.fromUnix(parsed.unix()) } else .{ .value = parsed, .floating = true };
}

const Chunk = struct { index: u32, value: []const u8 };

fn chunkLess(_: void, a: Chunk, b: Chunk) bool {
    return a.index < b.index;
}

fn stash(arena: Allocator, event: Event, prefix: []const u8) ![]const []const u8 {
    const properties = event.extendedProperties orelse return &.{};
    const private = properties.private orelse return &.{};
    var chunks: std.ArrayList(Chunk) = .empty;
    for (private.map.keys(), private.map.values()) |key, value| {
        if (!mem.startsWith(u8, key, prefix)) continue;
        const index = std.fmt.parseInt(u32, key[prefix.len..], 10) catch continue;
        try chunks.append(arena, .{ .index = index, .value = value });
    }
    mem.sort(Chunk, chunks.items, {}, chunkLess);
    var joined: std.ArrayList(u8) = .empty;
    for (chunks.items) |chunk| try joined.appendSlice(arena, chunk.value);
    return format.unfold(arena, joined.items);
}

fn personLine(doc: *format.Document, name: []const u8, email: ?[]const u8, display: ?[]const u8, additional: []const u8) !void {
    const address = mem.trim(u8, email orelse "", " \t");
    if (address.len == 0 or mem.findAny(u8, address, "\r\n\x00") != null) return;
    const head = if (display) |full|
        try std.fmt.allocPrint(doc.arena, "{s};CN={s}{s}", .{ name, try calendar.parameter(doc.arena, full), additional })
    else
        try mem.concat(doc.arena, u8, &.{ name, additional });
    try doc.raw(head, try std.fmt.allocPrint(doc.arena, "mailto:{s}", .{address}));
}

fn attendeeLine(doc: *format.Document, attendee: Attendee, schedule: []const u8) !void {
    const response: ?[]const u8 = if (same(attendee.responseStatus, "accepted"))
        "ACCEPTED"
    else if (same(attendee.responseStatus, "declined"))
        "DECLINED"
    else if (same(attendee.responseStatus, "tentative"))
        "TENTATIVE"
    else if (same(attendee.responseStatus, "needsAction"))
        "NEEDS-ACTION"
    else
        null;
    const role = if (attendee.optional orelse false) ";ROLE=OPT-PARTICIPANT" else ";ROLE=REQ-PARTICIPANT";
    const extra = try mem.concat(doc.arena, u8, &.{
        if (response) |status| try std.fmt.allocPrint(doc.arena, ";PARTSTAT={s}", .{status}) else "",
        role,
        if (attendee.resource orelse false) ";CUTYPE=RESOURCE" else "",
        schedule,
    });
    try personLine(doc, "ATTENDEE", attendee.email, attendee.displayName, extra);
}

fn base64(arena: Allocator, raw: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(raw.len)), raw);
}

fn unbase64(arena: Allocator, raw: []const u8) !?[]const u8 {
    const decoder = std.base64.standard.Decoder;
    const result = try arena.alloc(u8, decoder.calcSizeForSlice(raw) catch return null);
    decoder.decode(result, raw) catch return null;
    return result;
}

fn scheduleAgent(arena: Allocator, remainder: []const []const u8, name: []const u8, email: ?[]const u8) ![]const u8 {
    for (remainder) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(schedule_property)) continue;
        var pieces = mem.splitScalar(u8, line.value, '|');
        if (!std.ascii.eqlIgnoreCase(pieces.next() orelse continue, name)) continue;
        const address = (try unbase64(arena, pieces.next() orelse continue)) orelse continue;
        if (!std.ascii.eqlIgnoreCase(address, email orelse "")) continue;
        const agent = pieces.next() orelse continue;
        if (pieces.next() != null or !ical.named(agent, &.{ "NONE", "CLIENT", "SERVER" })) continue;
        return std.fmt.allocPrint(arena, ";SCHEDULE-AGENT={s}", .{agent});
    }
    return "";
}

fn reminderRemainder(doc: *format.Document, remainder: []const []const u8, reminder: Reminder) !bool {
    for (remainder) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(reminder_property)) continue;
        var parts = mem.splitScalar(u8, line.value, '|');
        if (!mem.eql(u8, parts.next() orelse continue, reminder.method orelse "")) continue;
        const minutes = std.fmt.parseInt(u32, parts.next() orelse continue, 10) catch continue;
        if (minutes != reminder.minutes) continue;
        const body = (try unbase64(doc.arena, parts.next() orelse continue)) orelse continue;
        if (parts.next() != null) continue;
        const parsed = format.components(doc.arena, body) catch |err| switch (err) {
            error.InvalidPimDocument => continue,
            else => return err,
        };
        if (parsed.len != 1 or !std.ascii.eqlIgnoreCase(parsed[0].name, "VALARM")) continue;
        const mapped = alarm(parsed[0]) orelse continue;
        if (mapped.minutes != reminder.minutes or !mem.eql(u8, mapped.method.?, reminder.method.?)) continue;
        try format.appendRemainder(doc, try format.unfold(doc.arena, body), &.{"VALARM"}, &.{});
        return true;
    }
    return false;
}

fn dateStamp(doc: *format.Document, name: []const u8, raw: ?[]const u8) !void {
    if (time.DateTime.parse(raw orelse "")) |stamp| try doc.raw(name, try time.DateTime.fromUnix(stamp.unix()).ical(doc.arena, true));
}

fn conferenceLine(doc: *format.Document, entry: EntryPoint) !void {
    const uri = entry.uri orelse return;
    if (uri.len == 0 or mem.findAny(u8, uri, "\r\n\x00") != null) return;
    const features = if (same(entry.entryPointType, "video")) ";FEATURE=AUDIO,VIDEO" else if (same(entry.entryPointType, "phone")) ";FEATURE=PHONE" else if (same(entry.entryPointType, "sip")) ";FEATURE=AUDIO" else "";
    const label = if (entry.label) |name| try std.fmt.allocPrint(doc.arena, ";LABEL={s}", .{try calendar.parameter(doc.arena, name)}) else "";
    const head = try mem.concat(doc.arena, u8, &.{ "CONFERENCE;VALUE=URI", features, label });
    try doc.raw(head, uri);
}

fn writeEvent(doc: *format.Document, zones: *calendar.Zones, event: Event, uid: []const u8, master_start: ?calendar.Boundary) !void {
    var part: format.Document = .{ .arena = doc.arena };
    try writeEventProperties(&part, zones, event, uid, master_start);
    try doc.bytes.appendSlice(doc.arena, try cards.restore(doc.arena, try part.finish()));
}

fn writeEventProperties(doc: *format.Document, zones: *calendar.Zones, event: Event, uid: []const u8, master_start: ?calendar.Boundary) !void {
    const remainder = try stash(doc.arena, event, event_stash);
    try doc.line("BEGIN:VEVENT");
    try doc.text("UID", uid);
    const start = if (event.start) |boundary| try projectBoundary(zones, boundary) else null;
    if (start == null and master_start == null and !event.cancelled()) return error.InvalidGoogleEventTime;
    const stamp = event.updated orelse event.created;
    if (stamp != null) {
        try dateStamp(doc, "DTSTAMP", stamp);
    } else if (start) |boundary| {
        try doc.raw("DTSTAMP", try time.DateTime.fromUnix(boundary.instant()).ical(doc.arena, true));
    }
    if (start) |boundary| try boundary.write(doc, "DTSTART");
    if (event.end) |value| {
        const finish = try projectBoundary(zones, value);
        if (start == null or finish.value.date_only or finish.instant() != start.?.instant()) try finish.write(doc, "DTEND");
    }
    if (event.originalStartTime) |original| {
        var boundary = try projectBoundary(zones, original);
        if (master_start) |master| {
            if (master.zone != null and !boundary.value.date_only and boundary.tzid == null and !boundary.floating) boundary = master.inZone(boundary.instant());
        }
        try boundary.write(doc, "RECURRENCE-ID");
    } else if (master_start != null) return error.InvalidGoogleException;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "SUMMARY", event.summary }, .{ "DESCRIPTION", event.description }, .{ "LOCATION", event.location },
    }) |entry| {
        if (entry[1]) |value| try doc.text(entry[0], value);
    }
    if (same(event.status, "confirmed") or same(event.status, "tentative") or same(event.status, "cancelled")) try doc.raw("STATUS", try std.ascii.allocUpperString(doc.arena, event.status.?));
    if (same(event.transparency, "opaque") or same(event.transparency, "transparent")) try doc.raw("TRANSP", try std.ascii.allocUpperString(doc.arena, event.transparency.?));
    if (same(event.visibility, "public") or same(event.visibility, "private") or same(event.visibility, "confidential")) try doc.raw("CLASS", try std.ascii.allocUpperString(doc.arena, event.visibility.?));
    if (event.sequence) |sequence| try doc.raw("SEQUENCE", try std.fmt.allocPrint(doc.arena, "{d}", .{sequence}));
    try dateStamp(doc, "CREATED", event.created);
    try dateStamp(doc, "LAST-MODIFIED", event.updated);
    if (event.organizer) |organizer| try personLine(doc, "ORGANIZER", organizer.email, organizer.displayName, try scheduleAgent(doc.arena, remainder, "ORGANIZER", organizer.email));
    for (event.attendees orelse &.{}) |attendee| try attendeeLine(doc, attendee, try scheduleAgent(doc.arena, remainder, "ATTENDEE", attendee.email));
    try doc.optionalText("X-GOOGLE-HTML-LINK", event.htmlLink);
    try doc.optionalText("X-GOOGLE-HANGOUT-LINK", event.hangoutLink);
    if (event.conferenceData) |conference| {
        for (conference.entryPoints orelse &.{}) |entry| try conferenceLine(doc, entry);
        if (conference.createRequest != null and (if (conference.entryPoints) |points| points.len == 0 else true)) try doc.line("X-PIMDIR-ONLINE-MEETING:TRUE");
    }
    for (event.recurrence orelse &.{}) |raw| {
        for (try format.unfold(doc.arena, raw)) |line| {
            const parsed = format.ContentLine.parse(line) orelse continue;
            if (parsed.is("RRULE") or parsed.is("RDATE") or parsed.is("EXDATE") or parsed.is("EXRULE")) try doc.line(line);
        }
    }
    try format.appendRemainder(doc, remainder, &.{"VALARM"}, &.{ "DTEND", "DURATION", "UID", "RECURRENCE-ID", "X-GOOGLE-HTML-LINK", "X-GOOGLE-HANGOUT-LINK", "CONFERENCE", "X-GOOGLE-CONFERENCE", schedule_property, reminder_property });
    if (event.reminders) |reminders| {
        if (!(reminders.useDefault orelse false)) {
            for (reminders.overrides orelse &.{}) |reminder| {
                const action = if (same(reminder.method, "email")) "EMAIL" else if (same(reminder.method, "popup")) "DISPLAY" else continue;
                const minutes = reminder.minutes orelse continue;
                if (try reminderRemainder(doc, remainder, reminder)) continue;
                try doc.line("BEGIN:VALARM");
                try doc.raw("ACTION", action);
                try doc.raw("TRIGGER", try std.fmt.allocPrint(doc.arena, "-PT{d}M", .{minutes}));
                try doc.line("DESCRIPTION:Reminder");
                try doc.line("END:VALARM");
            }
        }
    }
    try doc.line("END:VEVENT");
}

fn eventLess(_: void, left: Event, right: Event) bool {
    return mem.order(u8, left.id, right.id) == .lt;
}

/// Google stores a series as separate master and exception rows, while
/// pimdir stores them as one resource. The ordered etag join is also the
/// revision format used by the upstream Neverest.
pub fn revision(arena: Allocator, master: Event, overrides: []const Event) ![]const u8 {
    const ordered = try arena.dupe(Event, overrides);
    mem.sort(Event, ordered, {}, eventLess);
    const parts = try arena.alloc([]const u8, ordered.len + 1);
    parts[0] = master.etag orelse "";
    for (ordered, 1..) |instance, index| parts[index] = instance.etag orelse "";
    return mem.join(arena, " ", parts);
}

pub fn project(arena: Allocator, io: Io, master: Event, overrides: []const Event) ![]const u8 {
    if (master.id.len == 0 or master.recurringEventId != null or master.cancelled()) return error.InvalidGoogleEvent;
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    const start = try projectBoundary(&zones, master.start orelse return error.InvalidGoogleEventTime);
    const uid = master.iCalUID orelse master.id;
    var events: format.Document = .{ .arena = arena };
    try writeEvent(&events, &zones, master, uid, null);
    const ordered = try arena.dupe(Event, overrides);
    mem.sort(Event, ordered, {}, eventLess);
    for (ordered) |exception| {
        if (!mem.eql(u8, exception.recurringEventId orelse "", master.id)) return error.InvalidGoogleException;
        try writeEvent(&events, &zones, exception, uid, start);
    }
    const event_bytes = try events.finish();
    // A non-boundary recurrence or extension can be another source of a
    // TZID. Define it as well unless the server-side stash already does.
    for (try format.unfold(arena, event_bytes)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (line.param("TZID")) |name| try zones.use(name, start.value.year);
    }
    var remainder_doc: format.Document = .{ .arena = arena };
    try remainder_doc.line("BEGIN:VCALENDAR");
    try format.appendRemainder(&remainder_doc, try stash(arena, master, calendar_stash), &.{"VTIMEZONE"}, &.{ "VERSION", "PRODID", "CALSCALE" });
    try remainder_doc.line("END:VCALENDAR");
    const remainder = try remainder_doc.finish();
    const parsed = try format.components(arena, remainder);
    for (parsed) |component| {
        if (std.ascii.eqlIgnoreCase(component.name, "VTIMEZONE")) {
            if (component.value("TZID")) |name| zones.suppress(name);
        }
    }
    var doc: format.Document = .{ .arena = arena };
    try doc.line("BEGIN:VCALENDAR");
    try doc.line("VERSION:2.0");
    try doc.line("PRODID:-//Cairn//Neverest native Google//EN");
    try zones.write(&doc);
    try doc.bytes.appendSlice(arena, remainder["BEGIN:VCALENDAR\r\n".len .. remainder.len - "END:VCALENDAR\r\n".len]);
    try doc.bytes.appendSlice(arena, event_bytes);
    try doc.line("END:VCALENDAR");
    return doc.finish();
}

pub const Encoded = struct {
    master: Event,
    overrides: []Event,
    scheduled: bool,
    meeting: bool,
};

pub fn invalidLocal(err: anyerror) bool {
    return switch (err) {
        error.InvalidPimDocument, error.InvalidPimLine, error.UnsupportedCalendarComponent, error.MultipleCalendarIdentities, error.UnsupportedRecurrenceRange, error.InvalidCalendarAttendee, error.InvalidCalendarBoundary, error.UnsupportedCalendarTimeZone, error.InvalidCalendarDuration, error.InvalidCalendarRange, error.CalendarStashTooLarge, error.UnsupportedCancelledMaster, error.InvalidCalendarSequence, error.MissingCalendarStart, error.TooManyCalendarReminders, error.DuplicateCalendarReminder, error.InvalidGoogleException, error.DuplicateCalendarException => true,
        else => false,
    };
}

pub fn marker(event: Event) ?[]const u8 {
    const properties = event.extendedProperties orelse return null;
    const private = properties.private orelse return null;
    const value = private.map.get(creation_key) orelse return null;
    if (value.len != 16) return null;
    for (value) |b| if (!std.ascii.isHex(b) or std.ascii.isUpper(b)) return null;
    return value;
}

pub fn quiet(event: Event) bool {
    const properties = event.extendedProperties orelse return false;
    const private = properties.private orelse return false;
    return mem.eql(u8, private.map.get(quiet_key) orelse "", "1");
}

pub fn quietMaster(arena: Allocator, event: Event) !Event {
    var result = event;
    result.attendees = &.{};
    var private: std.json.ArrayHashMap([]const u8) = .{};
    if (event.extendedProperties) |extension| if (extension.private) |current| {
        for (current.map.keys(), current.map.values()) |name, value| try private.map.put(arena, name, value);
    };
    try private.map.put(arena, quiet_key, "1");
    result.extendedProperties = .{ .private = private };
    return result;
}

fn dateTime(arena: Allocator, boundary: ical.Boundary) !DateTime {
    if (boundary.value.date_only) return .{ .date = try boundary.value.isoDate(arena) };
    if (boundary.tzid) |zone| {
        if (!calendar.isUtc(zone)) return .{ .dateTime = try boundary.isoLocal(arena), .timeZone = zone };
    }
    return .{ .dateTime = try time.DateTime.isoUtc(boundary.instant(), arena), .timeZone = boundary.tzid };
}

fn alarm(component: format.Component) ?Reminder {
    const action = component.value("ACTION") orelse return null;
    const method = if (same(action, "DISPLAY")) "popup" else if (same(action, "EMAIL")) "email" else return null;
    const trigger = component.first("TRIGGER") orelse return null;
    if (trigger.param("RELATED")) |related| if (!same(related, "START")) return null;
    if (component.first("REPEAT") != null or component.first("DURATION") != null or !mem.startsWith(u8, trigger.value, "-")) return null;
    const duration = ical.duration(trigger.value[1..]) orelse return null;
    const seconds = duration.days * 86400 + duration.seconds;
    if (seconds < 0 or @mod(seconds, 60) != 0 or seconds > 40320 * 60) return null;
    return .{ .method = method, .minutes = @intCast(@divExact(seconds, 60)) };
}

fn optionalEnum(value: ?[]const u8, allowed: []const []const u8) ?[]const u8 {
    const text = value orelse return null;
    for (allowed) |candidate| if (same(text, candidate)) return candidate;
    return null;
}

fn scheduleStash(doc: *format.Document, line: format.ContentLine) !void {
    const raw = line.param("SCHEDULE-AGENT") orelse return;
    const agent = optionalEnum(raw, &.{ "NONE", "CLIENT", "SERVER" }) orelse return error.InvalidCalendarAttendee;
    try doc.raw(schedule_property, try std.fmt.allocPrint(doc.arena, "{s}|{s}|{s}", .{ line.name, try base64(doc.arena, try ical.email(line)), agent }));
}

// Google private properties accept values up to 1024 bytes and an aggregate
// of roughly 32 KiB. Refuse an oversized remainder before transmitting it.
fn stashChunks(arena: Allocator, private: *std.json.ArrayHashMap([]const u8), prefix: []const u8, raw: []const u8, room: *usize) !void {
    if (raw.len > room.*) return error.CalendarStashTooLarge;
    room.* -= raw.len;
    var offset: usize = 0;
    var index: usize = 0;
    while (offset < raw.len) : (index += 1) {
        var end = @min(offset + 1024, raw.len);
        while (end < raw.len and (raw[end] & 0xc0) == 0x80) end -= 1;
        if (end == offset) return error.InvalidPimDocument;
        try private.map.put(arena, try std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, index }), raw[offset..end]);
        offset = end;
    }
}

fn encodeOne(series: ical.Series, io: Io, index: usize, floating_zone: []const u8, recurring: bool, key: ?[]const u8, master_start: ?calendar.Boundary) !Event {
    const arena = series.arena;
    const component = series.event(index);
    const is_master = index == series.master;
    const properties = try series.properties(index, &.{ "UID", "RECURRENCE-ID", "DTSTART", "DTEND", "DURATION", "DTSTAMP", "CREATED", "LAST-MODIFIED", "ORGANIZER", "ATTENDEE", "X-PIMDIR-ONLINE-MEETING", "CONFERENCE", "X-GOOGLE-HTML-LINK", "X-GOOGLE-HANGOUT-LINK", "X-GOOGLE-CONFERENCE", schedule_property, reminder_property, "X-CAIRN-CREATE-ID", "X-CAIRN-ORIGINAL-LINE" });
    var event: Event = .{
        .id = if (is_master) "local" else try std.fmt.allocPrint(arena, "exception-{d}", .{index}),
        .iCalUID = series.uid,
        .recurringEventId = if (is_master) null else "local",
        .summary = try properties.text("SUMMARY"),
        .description = try properties.text("DESCRIPTION"),
        .location = try properties.text("LOCATION"),
        .status = optionalEnum(try properties.text("STATUS"), &.{ "confirmed", "tentative", "cancelled" }),
        .transparency = optionalEnum(try properties.text("TRANSP"), &.{ "opaque", "transparent" }),
        .visibility = optionalEnum(try properties.text("CLASS"), &.{ "public", "private", "confidential" }),
    };
    if (is_master and event.cancelled()) return error.UnsupportedCancelledMaster;
    if (try properties.text("SEQUENCE")) |value| {
        event.sequence = std.fmt.parseInt(i64, value, 10) catch return error.InvalidCalendarSequence;
        if (event.sequence.? < 0) return error.InvalidCalendarSequence;
    }
    if (component.first("DTSTART")) |line| {
        const start = try ical.boundary(series, io, line, floating_zone, recurring);
        const end = try ical.endBoundary(series, io, component, start, floating_zone, recurring);
        event.start = try dateTime(arena, start);
        event.end = try dateTime(arena, end);
    } else if (!event.cancelled()) return error.MissingCalendarStart;
    if (component.first("RECURRENCE-ID")) |line| event.originalStartTime = try dateTime(arena, try ical.boundary(series, io, line, floating_zone, recurring));
    var extra: format.Document = .{ .arena = arena };
    var attendees: std.ArrayList(Attendee) = .empty;
    for (component.properties.items) |line| {
        if (line.is("ORGANIZER")) {
            if (event.organizer != null) return error.InvalidCalendarAttendee;
            event.organizer = .{ .email = try ical.email(line), .displayName = try ical.displayName(arena, line) };
            try scheduleStash(&extra, line);
        } else if (line.is("ATTENDEE")) {
            const email = try ical.email(line);
            for (attendees.items) |old| if (std.ascii.eqlIgnoreCase(old.email.?, email)) return error.InvalidCalendarAttendee;
            try attendees.append(arena, .{
                .email = email,
                .displayName = try ical.displayName(arena, line),
                .responseStatus = if (same(line.param("PARTSTAT"), "NEEDS-ACTION")) "needsAction" else optionalEnum(line.param("PARTSTAT"), &.{ "accepted", "declined", "tentative" }),
                .optional = same(line.param("ROLE"), "OPT-PARTICIPANT"),
                .resource = same(line.param("CUTYPE"), "RESOURCE"),
            });
            try scheduleStash(&extra, line);
        }
    }
    event.attendees = attendees.items;
    var rules: std.ArrayList([]const u8) = .empty;
    for (properties.entries) |*entry| {
        if (ical.named(entry.line.name, &.{ "RRULE", "RDATE", "EXDATE", "EXRULE" })) {
            if (!is_master) return error.UnsupportedRecurrenceRange;
            try rules.append(arena, entry.raw);
            entry.used = true;
        }
    }
    event.recurrence = rules.items;
    var alarms: std.ArrayList(Reminder) = .empty;
    for (series.components, 0..) |child, child_index| {
        if (child.parent != index) continue;
        if (std.ascii.eqlIgnoreCase(child.name, "VALARM")) {
            if (alarm(child)) |reminder| {
                if (alarms.items.len >= 5) return error.TooManyCalendarReminders;
                for (alarms.items) |old| if (old.minutes == reminder.minutes and same(old.method, reminder.method.?)) return error.DuplicateCalendarReminder;
                try alarms.append(arena, reminder);
                var original: format.Document = .{ .arena = arena };
                try series.writeTree(&original, child_index);
                try extra.raw(reminder_property, try std.fmt.allocPrint(arena, "{s}|{d}|{s}", .{ reminder.method.?, reminder.minutes.?, try base64(arena, try original.finish()) }));
                continue;
            }
        } else if (!std.ascii.startsWithIgnoreCase(child.name, "X-")) return error.UnsupportedCalendarComponent;
        try series.writeTree(&extra, child_index);
    }
    event.reminders = .{ .useDefault = alarms.items.len == 0, .overrides = alarms.items };
    if (is_master and same(component.value("X-PIMDIR-ONLINE-MEETING"), "TRUE")) {
        var hash: [32]u8 = undefined;
        const identity = try mem.concat(arena, u8, &.{ series.uid orelse "", component.value("DTSTAMP") orelse "", key orelse "" });
        std.crypto.hash.Blake3.hash(identity, &hash, .{});
        event.conferenceData = .{ .createRequest = .{ .requestId = try arena.dupe(u8, &std.fmt.bytesToHex(hash[0..16].*, .lower)), .conferenceSolutionKey = .{ .type = "hangoutsMeet" } } };
    }
    // Add the non-provider properties and exact formatting to this event's
    // own stash, so an exception can never replace a line on the master.
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    var canonical: format.Document = .{ .arena = arena };
    try writeEvent(&canonical, &zones, event, series.uid orelse "local", master_start);
    const remainder = mem.trim(u8, try mem.concat(arena, u8, &.{ try properties.stash(try canonical.finish(), null), "\n", try extra.finish() }), "\r\n");
    var private: std.json.ArrayHashMap([]const u8) = .{};
    var room: usize = 30_000;
    try stashChunks(arena, &private, event_stash, remainder, &room);
    if (is_master) {
        try stashChunks(arena, &private, calendar_stash, try series.remainder(), &room);
        if (key) |creation| try private.map.put(arena, creation_key, creation);
    }
    event.extendedProperties = .{ .private = private };
    return event;
}

pub fn encode(arena: Allocator, io: Io, raw: []const u8, floating_zone: []const u8, key: ?[]const u8) !Encoded {
    const series = try ical.Series.parse(arena, raw);
    const component = series.event(series.master);
    const recurring = component.first("RRULE") != null or component.first("RDATE") != null or series.exceptions.len != 0;
    const master = try encodeOne(series, io, series.master, floating_zone, recurring, key, null);
    if (series.exceptions.len != 0 and !master.recurring()) return error.UnsupportedRecurrenceRange;
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    const start = try projectBoundary(&zones, master.start orelse return error.MissingCalendarStart);
    const overrides = try arena.alloc(Event, series.exceptions.len);
    for (series.exceptions, overrides, 0..) |index, *exception, position| {
        exception.* = try encodeOne(series, io, index, floating_zone, recurring, null, start);
        const original = exception.originalStartTime orelse return error.InvalidGoogleException;
        for (overrides[0..position]) |old| {
            if (try equivalentBoundary(&zones, original, old.originalStartTime.?)) return error.DuplicateCalendarException;
        }
    }
    return .{ .master = master, .overrides = overrides, .scheduled = ical.scheduled(series), .meeting = master.conferenceData != null };
}

/// Only writable event fields are serialized. Provider-only fields such as
/// HTML links, attendee IDs, and conference entry points are kept by PATCH.
pub fn writable(arena: Allocator, event: Event, creating: bool) !std.json.ObjectMap {
    const raw = try std.json.Stringify.valueAlloc(arena, event, .{ .emit_null_optional_fields = false });
    var result = (try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})).object;
    for ([_][]const u8{ "id", "etag", "recurringEventId", "originalStartTime", "created", "updated", "htmlLink", "hangoutLink" }) |field| _ = result.orderedRemove(field);
    if (!creating) {
        _ = result.orderedRemove("iCalUID");
        _ = result.orderedRemove("organizer");
    }
    if (event.conferenceData == null) _ = result.orderedRemove("conferenceData");
    if (!creating) {
        for ([_][]const u8{ "summary", "description", "location" }) |field| if (!result.contains(field)) try result.put(arena, field, .{ .string = "" });
        if (!result.contains("status")) try result.put(arena, "status", .{ .string = "confirmed" });
        if (!result.contains("transparency")) try result.put(arena, "transparency", .{ .string = "opaque" });
        if (!result.contains("visibility")) try result.put(arena, "visibility", .{ .string = "default" });
    }
    return result;
}

fn equivalentBoundary(zones: *calendar.Zones, expected: DateTime, observed: DateTime) !bool {
    const a = try projectBoundary(zones, expected);
    const b = try projectBoundary(zones, observed);
    if (a.value.date_only != b.value.date_only) return false;
    if (a.value.date_only) return a.value.wallSeconds() == b.value.wallSeconds();
    return a.instant() == b.instant();
}

pub fn sameOccurrence(arena: Allocator, io: Io, left: DateTime, right: DateTime) !bool {
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    return equivalentBoundary(&zones, left, right);
}

pub fn occurrenceInstant(arena: Allocator, io: Io, value: DateTime) !i64 {
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    return (try projectBoundary(&zones, value)).instant();
}

/// An EXDATE names an occurrence in the master's wall clock, even if the
/// instance returned by Google carries an explicit UTC offset.
pub fn excluded(arena: Allocator, io: Io, master: Event, occurrence: Event) !bool {
    const original = occurrence.originalStartTime orelse return error.InvalidGoogleException;
    for (master.recurrence orelse &.{}) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is("EXDATE")) continue;
        var values = mem.splitScalar(u8, line.value, ',');
        while (values.next()) |value| {
            const parsed = time.DateTime.parse(value) orelse continue;
            const boundary = if (parsed.date_only) DateTime{ .date = try parsed.isoDate(arena) } else if (parsed.offset != null) DateTime{ .dateTime = try time.DateTime.isoUtc(parsed.unix(), arena) } else blk: {
                const local: ical.Boundary = .{ .value = parsed };
                break :blk DateTime{ .dateTime = try local.isoLocal(arena), .timeZone = line.param("TZID") orelse if (master.start) |start| start.timeZone orelse "UTC" else "UTC" };
            };
            if (try sameOccurrence(arena, io, boundary, original)) return true;
        }
    }
    return false;
}

fn sameDate(zones: *calendar.Zones, expected: ?DateTime, observed: ?DateTime, require_zone: bool) !bool {
    const a = expected orelse return observed == null;
    const b = observed orelse return false;
    if (!try equivalentBoundary(zones, a, b)) return false;
    if (require_zone and a.date == null) {
        const left = a.timeZone orelse "UTC";
        const right = b.timeZone orelse "UTC";
        if (!same(left, right) and !(calendar.isUtc(left) and calendar.isUtc(right))) return false;
    }
    return true;
}

fn textEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return mem.eql(u8, a orelse "", b orelse "");
}

fn statusEqual(a: ?[]const u8, b: ?[]const u8, default: []const u8) bool {
    return same(a orelse default, b orelse default);
}

fn stringsLess(_: void, a: []const u8, b: []const u8) bool {
    return mem.order(u8, a, b) == .lt;
}

fn normalizedRule(arena: Allocator, raw: []const u8) ![]const u8 {
    const line = format.ContentLine.parse(raw) orelse return raw;
    if (!line.is("RRULE") and !line.is("EXRULE")) return raw;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = mem.splitScalar(u8, line.value, ';');
    while (it.next()) |part| {
        if (same(part, "INTERVAL=1") or same(part, "WKST=MO")) continue;
        try parts.append(arena, try std.ascii.allocUpperString(arena, part));
    }
    mem.sort([]const u8, parts.items, {}, stringsLess);
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ try std.ascii.allocUpperString(arena, line.name), try mem.join(arena, ";", parts.items) });
}

fn sameRules(arena: Allocator, expected: []const []const u8, observed: []const []const u8) !bool {
    if (expected.len != observed.len) return false;
    const a = try arena.alloc([]const u8, expected.len);
    const b = try arena.alloc([]const u8, observed.len);
    for (expected, a) |raw, *out| out.* = try normalizedRule(arena, raw);
    for (observed, b) |raw, *out| out.* = try normalizedRule(arena, raw);
    mem.sort([]const u8, a, {}, stringsLess);
    mem.sort([]const u8, b, {}, stringsLess);
    for (a, b) |left, right| if (!mem.eql(u8, left, right)) return false;
    return true;
}

fn sameAttendees(expected: []const Attendee, observed: []const Attendee) bool {
    if (expected.len != observed.len) return false;
    for (expected) |left| {
        var count: usize = 0;
        for (observed) |right| {
            if (!same(left.email, right.email orelse "")) continue;
            if ((left.optional orelse false) != (right.optional orelse false) or (left.resource orelse false) != (right.resource orelse false)) return false;
            if (!statusEqual(left.responseStatus, right.responseStatus, "needsAction")) return false;
            if (left.displayName != null and !textEqual(left.displayName, right.displayName)) return false;
            count += 1;
        }
        if (count != 1) return false;
    }
    return true;
}

fn sameReminders(expected: ?Reminders, observed: ?Reminders) bool {
    const a = expected orelse Reminders{ .useDefault = true };
    const b = observed orelse Reminders{ .useDefault = true };
    if ((a.useDefault orelse true) != (b.useDefault orelse true)) return false;
    if (a.useDefault orelse true) return true;
    const left = a.overrides orelse &.{};
    const right = b.overrides orelse &.{};
    if (left.len != right.len) return false;
    for (left) |x| {
        for (right) |y| if (x.minutes == y.minutes and textEqual(x.method, y.method)) break else {} else return false;
    }
    return true;
}

fn sameStash(arena: Allocator, expected: Event, observed: Event, prefix: []const u8) !bool {
    var a: std.ArrayList([]const u8) = .empty;
    var b: std.ArrayList([]const u8) = .empty;
    for (try stash(arena, expected, prefix)) |raw| if (format.ContentLine.parse(raw) != null) try a.append(arena, raw);
    for (try stash(arena, observed, prefix)) |raw| if (format.ContentLine.parse(raw) != null) try b.append(arena, raw);
    return cards.equivalent(arena, try mem.join(arena, "\n", a.items), try mem.join(arena, "\n", b.items));
}

fn ownedKey(key: []const u8) bool {
    return mem.startsWith(u8, key, event_stash) or mem.startsWith(u8, key, calendar_stash);
}

fn privateValues(event: Event) ?std.json.ArrayHashMap([]const u8) {
    return (event.extendedProperties orelse return null).private;
}

pub fn privatePatch(arena: Allocator, expected: Event, observed: Event) !std.json.ObjectMap {
    var values: std.json.ObjectMap = .{};
    const desired = privateValues(expected) orelse std.json.ArrayHashMap([]const u8){};
    const current = privateValues(observed) orelse std.json.ArrayHashMap([]const u8){};
    for (desired.map.keys(), desired.map.values()) |key, value| {
        if (ownedKey(key) and !textEqual(value, current.map.get(key))) try values.put(arena, key, .{ .string = value });
    }
    for (current.map.keys()) |key| {
        if (ownedKey(key) and !desired.map.contains(key)) try values.put(arena, key, .null);
    }
    return values;
}

/// Merge only the intended writable changes and owned private keys. The
/// Google PATCH semantics preserve all unrelated private/shared properties.
pub fn patch(arena: Allocator, io: Io, expected: Event, observed: Event, master: bool) !std.json.ObjectMap {
    var desired = expected;
    if (expected.attendees) |attendees| {
        const merged = try arena.dupe(Attendee, attendees);
        for (merged) |*entry| for (observed.attendees orelse &.{}) |old| {
            if (!same(entry.email, old.email orelse "")) continue;
            entry.comment = old.comment;
            entry.additionalGuests = old.additionalGuests;
            break;
        };
        desired.attendees = merged;
    }
    var result = try writes.changed(arena, try writable(arena, desired, false), try writable(arena, observed, false));
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    if (try sameDate(&zones, expected.start, observed.start, master and expected.recurring())) _ = result.orderedRemove("start");
    if (try sameDate(&zones, expected.end, observed.end, master and expected.recurring())) _ = result.orderedRemove("end");
    if (sameAttendees(expected.attendees orelse &.{}, observed.attendees orelse &.{})) _ = result.orderedRemove("attendees");
    if (try sameRules(arena, expected.recurrence orelse &.{}, observed.recurrence orelse &.{})) _ = result.orderedRemove("recurrence");
    if (sameReminders(expected.reminders, observed.reminders)) _ = result.orderedRemove("reminders");
    if (expected.conferenceData == null or observed.conferenceData != null) _ = result.orderedRemove("conferenceData");
    _ = result.orderedRemove("extendedProperties");
    const values = try privatePatch(arena, expected, observed);
    if (values.count() != 0) {
        var extension: std.json.ObjectMap = .{};
        try extension.put(arena, "private", .{ .object = values });
        try result.put(arena, "extendedProperties", .{ .object = extension });
    }
    return result;
}

/// Compare server-owned fields representing the intended resource. Provider
/// timestamps, generated links and implicit organizers do not constitute an
/// independent edit. A named zone remains significant for a recurring event.
pub fn matches(arena: Allocator, io: Io, expected: Event, observed: Event, master: bool) !bool {
    if (expected.iCalUID) |uid| if (!textEqual(uid, observed.iCalUID)) return false;
    if (!statusEqual(expected.status, observed.status, "confirmed")) return false;
    var zones: calendar.Zones = .{ .arena = arena, .io = io };
    if (!try sameDate(&zones, expected.originalStartTime, observed.originalStartTime, false)) return false;
    if (expected.cancelled() and expected.start == null) return true;
    if (!try sameDate(&zones, expected.start, observed.start, master and expected.recurring()) or !try sameDate(&zones, expected.end, observed.end, master and expected.recurring())) return false;
    if (!textEqual(expected.summary, observed.summary) or !textEqual(expected.description, observed.description) or !textEqual(expected.location, observed.location)) return false;
    if (!statusEqual(expected.transparency, observed.transparency, "opaque") or !statusEqual(expected.visibility, observed.visibility, "default")) return false;
    if (!try sameRules(arena, expected.recurrence orelse &.{}, observed.recurrence orelse &.{})) return false;
    if (expected.organizer) |left| {
        const right = observed.organizer orelse return false;
        if (!same(left.email, right.email orelse "")) return false;
    }
    if (!sameAttendees(expected.attendees orelse &.{}, observed.attendees orelse &.{}) or !sameReminders(expected.reminders, observed.reminders)) return false;
    if (expected.conferenceData != null) {
        const conference = observed.conferenceData orelse return false;
        if (conference.createRequest) |request| if (request.status) |status| {
            if (same(status.statusCode, "failure")) return false;
        };
    }
    if (!try sameStash(arena, expected, observed, event_stash)) return false;
    if (master and !try sameStash(arena, expected, observed, calendar_stash)) {
        // A document received from the server can contain a synthesized
        // IANA definition that did not exist in the server's private stash.
        const a = try ical.Series.parse(arena, try project(arena, io, expected, &.{}));
        const b = try ical.Series.parse(arena, try project(arena, io, observed, &.{}));
        if (!try cards.equivalent(arena, try a.remainder(), try b.remainder())) return false;
    }
    return true;
}

test "Google calendar projection preserves stashed components and cancelled exceptions" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    if (try time.Zone.load(arena, std.testing.io, "America/New_York") == null) return error.SkipZigTest;
    const master = try std.json.parseFromSliceLeaky(Event, arena,
        \\{"id":"series","etag":"master","iCalUID":"series@test","summary":"Weekly","start":{"dateTime":"2026-10-26T14:00:00Z","timeZone":"America/New_York"},"end":{"dateTime":"2026-10-26T14:30:00Z","timeZone":"America/New_York"},"recurrence":["RRULE:FREQ=WEEKLY;COUNT=4"],"extendedProperties":{"private":{"calendula.ical.1":"ed\n","calendula.ical.0":"X-FIXTURE:preserv","calendula.vcal.0":"X-CALENDAR:retained\n"}}}
    , .{});
    const exceptions: []const Event = &.{
        .{ .id = "z", .etag = "z-revision", .recurringEventId = "series", .originalStartTime = .{ .dateTime = "2026-11-09T15:00:00Z" }, .status = "cancelled" },
        .{ .id = "a", .etag = "a-revision", .recurringEventId = "series", .originalStartTime = .{ .dateTime = "2026-11-02T15:00:00Z" }, .start = .{ .dateTime = "2026-11-02T16:00:00Z", .timeZone = "America/New_York" }, .summary = "Moved" },
    };
    const raw = try project(arena, std.testing.io, master, exceptions);
    try std.testing.expectEqualStrings("master a-revision z-revision", try revision(arena, master, exceptions));
    const summary = try format.deriveCalendar(arena, std.testing.io, raw);
    try std.testing.expectEqualStrings("series@test", summary.link);
    try std.testing.expectEqualStrings("20261026T100000", summary.summary.?.dtstart.?.value);
    try std.testing.expectEqualStrings("2026-10-26T14:00:00Z", summary.sort_key);
    try std.testing.expect(mem.find(u8, raw, "RECURRENCE-ID;TZID=America/New_York:20261109T100000") != null);
    try std.testing.expect(mem.find(u8, raw, "STATUS:CANCELLED") != null);
    try std.testing.expect(mem.find(u8, raw, "X-FIXTURE:preserved") != null);
    try std.testing.expect(mem.find(u8, raw, "X-CALENDAR:retained") != null);
}

test "Google reverse event projection retains scheduling, alarms, exception identity and opaque properties" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const raw = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:Fixture\r\nBEGIN:VEVENT\r\nUID:series@fixture\r\nDTSTART:20261227T130000Z\r\nDURATION:PT45M\r\nSUMMARY:Meeting\r\nRRULE:FREQ=DAILY;COUNT=3\r\nORGANIZER;SCHEDULE-AGENT=NONE:mailto:fixture@example.invalid\r\nATTENDEE;SCHEDULE-AGENT=NONE;PARTSTAT=NEEDS-ACTION:mailto:friend@example.invalid\r\nX-FIXTURE:opaque\r\nBEGIN:VALARM\r\nACTION:DISPLAY\r\nTRIGGER:-PT10M\r\nDESCRIPTION:Custom description\r\nEND:VALARM\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:series@fixture\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T150000Z\r\nDTEND:20261228T154500Z\r\nSUMMARY:Moved\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const encoded = try encode(arena, std.testing.io, raw, "UTC", "0123456789abcdef");
    try std.testing.expect(!encoded.scheduled);
    try std.testing.expectEqualStrings("0123456789abcdef", marker(encoded.master).?);
    try std.testing.expectEqual(@as(usize, 1), encoded.overrides.len);
    try std.testing.expectEqualStrings("2026-12-27T13:45:00Z", encoded.master.end.?.dateTime.?);
    const projected = try project(arena, std.testing.io, encoded.master, encoded.overrides);
    try std.testing.expect(mem.find(u8, projected, "SCHEDULE-AGENT=NONE") != null);
    try std.testing.expect(mem.find(u8, projected, "DESCRIPTION:Custom description") != null);
    try std.testing.expect(mem.find(u8, projected, "X-FIXTURE:opaque") != null);
    try std.testing.expect(mem.find(u8, projected, "RECURRENCE-ID:20261228T130000Z") != null);
    try std.testing.expect(mem.find(u8, projected, "X-CAIRN-") == null);
    var observed = encoded.master;
    observed.created = "2026-12-01T00:00:00Z";
    observed.updated = "2026-12-02T00:00:00Z";
    try std.testing.expect(try matches(arena, std.testing.io, encoded.master, observed, true));
    observed.summary = "Independent server edit";
    try std.testing.expect(!try matches(arena, std.testing.io, encoded.master, observed, true));
    _ = try writable(arena, encoded.master, true);
}
