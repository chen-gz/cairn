//! Stateful, synthetic Google People and Calendar APIs. Served only through
//! the fixture's loopback CONNECT/TLS peer, with distinct OAuth credentials.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Reply = @import("fake_graph_native.zig").Reply;

const ContactRow = struct {
    resourceName: []const u8,
    etag: ?[]const u8 = null,
    metadata: ?struct { deleted: bool } = null,
};
const CardName = struct { displayName: []const u8 };
const CardEmail = struct { value: []const u8, type: []const u8 };
const CardData = struct { key: []const u8, value: []const u8 };
const Card = struct {
    resourceName: []const u8,
    etag: []const u8,
    names: []const CardName,
    emailAddresses: []const CardEmail,
    clientData: []const CardData,
};
const BatchRow = struct { requestedResourceName: []const u8, person: ?Card = null, httpStatusCode: u16 = 200 };

const Stamp = struct { date: ?[]const u8 = null, dateTime: ?[]const u8 = null, timeZone: ?[]const u8 = null };
const Event = struct {
    id: []const u8,
    etag: []const u8,
    iCalUID: ?[]const u8 = null,
    recurringEventId: ?[]const u8 = null,
    originalStartTime: ?Stamp = null,
    summary: ?[]const u8 = null,
    status: ?[]const u8 = null,
    start: ?Stamp = null,
    end: ?Stamp = null,
    recurrence: ?[]const []const u8 = null,
};

fn json(arena: Allocator, value: anytype) !Reply {
    return .{ .body = try std.json.Stringify.valueAlloc(arena, value, .{}) };
}

fn query(arena: Allocator, path: []const u8, name: []const u8) !?[]const u8 {
    const question = mem.findScalar(u8, path, '?') orelse return null;
    var parts = mem.splitScalar(u8, path[question + 1 ..], '&');
    while (parts.next()) |part| {
        const equals = mem.findScalar(u8, part, '=') orelse continue;
        if (mem.eql(u8, part[0..equals], name)) return try (std.Uri.Component{ .percent_encoded = part[equals + 1 ..] }).toRawMaybeAlloc(arena);
    }
    return null;
}

pub const State = struct {
    people_phase: std.atomic.Value(u32) = .init(1),
    calendar_phase: std.atomic.Value(u32) = .init(1),
    batch_reads: std.atomic.Value(u32) = .init(0),
    single_reads: std.atomic.Value(u32) = .init(0),
    master_reads: std.atomic.Value(u32) = .init(0),
    series_pages: std.atomic.Value(u32) = .init(0),
    people_full_rounds: std.atomic.Value(u32) = .init(0),
    calendar_full_rounds: std.atomic.Value(u32) = .init(0),
    expire_people: std.atomic.Value(bool) = .init(false),
    expire_calendar: std.atomic.Value(bool) = .init(false),
    fail_people_page: std.atomic.Value(bool) = .init(false),
    fail_calendar_page: std.atomic.Value(bool) = .init(false),
    fail_series_page: std.atomic.Value(bool) = .init(false),

    fn card(self: *State, arena: Allocator, name: []const u8) !Card {
        const id = name["people/".len..];
        const changed = self.people_phase.load(.acquire) != 1 and mem.eql(u8, id, "c1");
        const display = if (mem.eql(u8, id, "c1")) (if (changed) "Ada Updated" else "Ada Original") else if (mem.eql(u8, id, "c2")) "Removed" else if (mem.eql(u8, id, "c3")) "New" else return error.InvalidFakeContact;
        const names = try arena.alloc(CardName, 1);
        // The fields are allocated in the request arena, just as the JSON.
        names[0] = .{ .displayName = display };
        const emails = try arena.alloc(CardEmail, 1);
        emails[0] = .{ .value = try std.fmt.allocPrint(arena, "{s}@example.invalid", .{id}), .type = "work" };
        const stash = try arena.alloc(CardData, 1);
        stash[0] = .{ .key = "cardamum.vcard", .value = try std.fmt.allocPrint(arena, "UID:local-{s}\nX-FIXTURE:preserved", .{id}) };
        return .{
            .resourceName = name,
            .etag = if (changed) "c1-two" else "one",
            .names = names,
            .emailAddresses = emails,
            .clientData = stash,
        };
    }

    pub fn people(self: *State, arena: Allocator, method: []const u8, path: []const u8, body: []const u8) !Reply {
        if (!mem.eql(u8, method, "GET") or body.len != 0) return error.UnexpectedGoogleWrite;
        const endpoint = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
        const phase = self.people_phase.load(.acquire);
        if (mem.eql(u8, endpoint, "/v1/people/me/connections")) {
            const fields = (try query(arena, path, "personFields")) orelse return error.InvalidProjection;
            if (!mem.eql(u8, fields, "metadata")) return error.InvalidProjection;
            const token = try query(arena, path, "syncToken");
            const page = try query(arena, path, "pageToken");
            const cursor = if (phase == 1) "people+1/&" else "people+2/&";
            if (token != null and self.expire_people.swap(false, .acq_rel)) return .{ .status = 410, .body = "" };
            if (page) |page_token| {
                if (!mem.eql(u8, page_token, "people-page+2/")) return error.InvalidPageToken;
                if (self.fail_people_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
                const rows: []const ContactRow = if (phase == 1)
                    &.{ .{ .resourceName = "people/c2", .etag = "one" }, .{ .resourceName = "people/cgone", .etag = "gone" } }
                else
                    &.{.{ .resourceName = "people/c3", .etag = "one" }};
                return json(arena, .{ .connections = rows, .nextSyncToken = cursor });
            }
            if (token) |past| {
                if (mem.eql(u8, past, cursor)) return json(arena, .{ .connections = @as([]const ContactRow, &.{}), .nextSyncToken = cursor });
                if (phase != 2 or !mem.eql(u8, past, "people+1/&")) return error.InvalidSyncToken;
                const rows: []const ContactRow = &.{ .{ .resourceName = "people/c1", .etag = "c1-two" }, .{ .resourceName = "people/c2", .metadata = .{ .deleted = true } } };
                return json(arena, .{ .connections = rows, .nextPageToken = "people-page+2/" });
            }
            _ = self.people_full_rounds.fetchAdd(1, .release);
            const rows: []const ContactRow = &.{.{ .resourceName = "people/c1", .etag = if (phase == 1) "one" else "c1-two" }};
            return json(arena, .{ .connections = rows, .nextPageToken = "people-page+2/" });
        }
        if (mem.eql(u8, endpoint, "/v1/people:batchGet")) {
            if (mem.find(u8, path, "clientData") == null) return error.InvalidProjection;
            _ = self.batch_reads.fetchAdd(1, .release);
            var rows: std.ArrayList(BatchRow) = .empty;
            const question = mem.findScalar(u8, path, '?') orelse return error.InvalidRequest;
            var parts = mem.splitScalar(u8, path[question + 1 ..], '&');
            while (parts.next()) |part| {
                if (!mem.startsWith(u8, part, "resourceNames=")) continue;
                const name = try (std.Uri.Component{ .percent_encoded = part["resourceNames=".len..] }).toRawMaybeAlloc(arena);
                if (mem.eql(u8, name, "people/c2")) continue; // Test fallback to a single GET.
                if (mem.eql(u8, name, "people/cgone")) {
                    try rows.append(arena, .{ .requestedResourceName = name, .httpStatusCode = 404 });
                } else try rows.append(arena, .{ .requestedResourceName = name, .person = try self.card(arena, name) });
            }
            return json(arena, .{ .responses = rows.items });
        }
        if (mem.eql(u8, endpoint, "/v1/people/c2")) {
            _ = self.single_reads.fetchAdd(1, .release);
            return json(arena, try self.card(arena, "people/c2"));
        }
        return error.UnexpectedPeopleRequest;
    }

    fn master() Event {
        return .{
            .id = "series",
            .etag = "master-one",
            .iCalUID = "series@fixture",
            .summary = "Weekly planning",
            .start = .{ .dateTime = "2026-10-26T14:00:00Z", .timeZone = "America/New_York" },
            .end = .{ .dateTime = "2026-10-26T14:30:00Z", .timeZone = "America/New_York" },
            .recurrence = &.{"RRULE:FREQ=WEEKLY;COUNT=4"},
        };
    }

    fn moved(phase: u32) Event {
        return .{
            .id = "ex1",
            .etag = if (phase == 1) "ex-one" else "ex-two",
            .recurringEventId = "series",
            .originalStartTime = .{ .dateTime = "2026-11-02T15:00:00Z", .timeZone = "America/New_York" },
            .summary = if (phase == 1) "Moved first" else "Moved twice",
            .start = .{ .dateTime = if (phase == 1) "2026-11-02T16:00:00Z" else "2026-11-02T17:00:00Z", .timeZone = "America/New_York" },
        };
    }

    const cancelled: Event = .{
        .id = "ex2",
        .etag = "ex-cancelled",
        .recurringEventId = "series",
        .status = "cancelled",
        .originalStartTime = .{ .dateTime = "2026-11-09T15:00:00Z", .timeZone = "America/New_York" },
    };

    fn allDay(id: []const u8, uid: []const u8, title: []const u8) Event {
        return .{ .id = id, .etag = "one", .iCalUID = uid, .summary = title, .start = .{ .date = "2026-12-25" }, .end = .{ .date = "2026-12-26" } };
    }

    pub fn calendar(self: *State, arena: Allocator, method: []const u8, path: []const u8, body: []const u8) !Reply {
        if (!mem.eql(u8, method, "GET") or body.len != 0) return error.UnexpectedGoogleWrite;
        const endpoint = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
        const phase = self.calendar_phase.load(.acquire);
        const page = try query(arena, path, "pageToken");
        if (mem.eql(u8, endpoint, "/calendar/v3/users/me/calendarList")) {
            if (!mem.eql(u8, (try query(arena, path, "showHidden")) orelse "", "true")) return error.HiddenCalendarsMissing;
            if (page != null) return json(arena, .{ .items = &.{.{ .id = "other", .summary = "Other" }} });
            return json(arena, .{ .items = &.{.{ .id = "primary", .summary = "Calendar", .primary = true }}, .nextPageToken = "calendar-list+2/" });
        }
        if (mem.eql(u8, endpoint, "/calendar/v3/calendars/other/events")) {
            const rows: []const Event = if (try query(arena, path, "syncToken") == null) &.{allDay("other-event", "other@fixture", "Other")} else &.{};
            return json(arena, .{ .items = rows, .nextSyncToken = "other-sync" });
        }
        if (mem.eql(u8, endpoint, "/calendar/v3/calendars/primary/events/series")) {
            _ = self.master_reads.fetchAdd(1, .release);
            return json(arena, master());
        }
        if (mem.eql(u8, endpoint, "/calendar/v3/calendars/primary/events")) {
            if (try query(arena, path, "iCalUID")) |uid| {
                if (!mem.eql(u8, uid, "series@fixture")) return error.InvalidSeriesUid;
                _ = self.series_pages.fetchAdd(1, .release);
                if (page != null) {
                    if (self.fail_series_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
                    return json(arena, .{ .items = &.{cancelled} });
                }
                return json(arena, .{ .items = &.{ master(), moved(phase) }, .nextPageToken = "instances+2/" });
            }
            const token = try query(arena, path, "syncToken");
            const cursor = if (phase == 1) "calendar+1/&" else "calendar+2/&";
            if (token != null and self.expire_calendar.swap(false, .acq_rel)) return .{ .status = 410, .body = "" };
            if (page) |page_token| {
                if (!mem.eql(u8, page_token, "event-page+2/")) return error.InvalidPageToken;
                if (self.fail_calendar_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
                const rows: []const Event = if (phase == 1)
                    &.{ moved(phase), cancelled, allDay("old", "old@fixture", "Old") }
                else if (token != null)
                    &.{ allDay("new", "new@fixture", "New"), .{ .id = "old", .etag = "removed", .status = "cancelled" } }
                else
                    &.{ moved(phase), cancelled, allDay("new", "new@fixture", "New") };
                return json(arena, .{ .items = rows, .nextSyncToken = cursor });
            }
            if (token) |past| {
                if (mem.eql(u8, past, cursor)) return json(arena, .{ .items = @as([]const Event, &.{}), .nextSyncToken = cursor });
                if (phase != 2 or !mem.eql(u8, past, "calendar+1/&")) return error.InvalidSyncToken;
                return json(arena, .{ .items = &.{moved(phase)}, .nextPageToken = "event-page+2/" });
            }
            _ = self.calendar_full_rounds.fetchAdd(1, .release);
            return json(arena, .{ .items = &.{ master(), allDay("holiday", "holiday@fixture", "Holiday") }, .nextPageToken = "event-page+2/" });
        }
        return error.UnexpectedCalendarRequest;
    }
};
