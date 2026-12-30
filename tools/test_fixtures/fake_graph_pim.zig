//! Synthetic Microsoft Graph personal-information resources for TLS tests.
const std = @import("std");
const native = @import("fake_graph_native.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const base = "https://graph.microsoft.com/v1.0/me";
const root = "/v1.0/me";
const Reply = native.Reply;

const Row = struct {
    id: []const u8,
    changeKey: ?[]const u8 = null,
    @"@removed": ?struct { reason: []const u8 } = null,
};

const EventRow = struct {
    id: []const u8,
    changeKey: []const u8,
    type: []const u8 = "singleInstance",
    seriesMasterId: ?[]const u8 = null,
};

pub const State = struct {
    phase: std.atomic.Value(u32) = .init(1),
    contact_reads: std.atomic.Value(u32) = .init(0),
    initial_rounds: std.atomic.Value(u32) = .init(0),
    fail_page: std.atomic.Value(bool) = .init(false),
    expire: std.atomic.Value(bool) = .init(false),
    hostile: std.atomic.Value(bool) = .init(false),
    calendar_phase: std.atomic.Value(u32) = .init(1),
    calendar_reads: std.atomic.Value(u32) = .init(0),
    instance_reads: std.atomic.Value(u32) = .init(0),
    fail_calendar_page: std.atomic.Value(bool) = .init(false),
    fail_instance_page: std.atomic.Value(bool) = .init(false),
    hostile_calendar: std.atomic.Value(bool) = .init(false),

    pub fn matches(path: []const u8) bool {
        return mem.startsWith(u8, path, root ++ "/contacts") or mem.startsWith(u8, path, root ++ "/contactFolders") or mem.startsWith(u8, path, root ++ "/calendars") or mem.startsWith(u8, path, root ++ "/events/");
    }

    pub fn respond(self: *State, arena: Allocator, method: []const u8, path: []const u8, body: []const u8) !Reply {
        if (!mem.eql(u8, method, "GET") or body.len != 0) return error.UnexpectedPimWrite;
        const endpoint = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
        if (mem.startsWith(u8, endpoint, root ++ "/calendars") or mem.startsWith(u8, endpoint, root ++ "/events/")) return self.respondCalendar(arena, path, endpoint);
        const phase = self.phase.load(.acquire);
        if (mem.eql(u8, endpoint, root ++ "/contactFolders")) {
            return json(arena, .{ .value = &.{.{ .id = "work", .displayName = "Work contacts" }} });
        }
        if (mem.eql(u8, endpoint, root ++ "/contactFolders/work/childFolders")) {
            return json(arena, .{ .value = &.{.{ .id = "nested", .displayName = "Nested contacts" }} });
        }
        if (mem.eql(u8, endpoint, root ++ "/contactFolders/nested/childFolders")) {
            return json(arena, .{ .value = @as([]const Row, &.{}) });
        }
        if (mem.endsWith(u8, endpoint, "/contacts/delta")) {
            const default = mem.eql(u8, endpoint, root ++ "/contacts/delta");
            const suffix = endpoint[root.len..];
            const cursor = try std.fmt.allocPrint(arena, "{s}{s}?$deltatoken=p{d}", .{ base, suffix, phase });
            if (!default) {
                const rows: []const Row = if (mem.find(u8, endpoint, "/nested/") != null and mem.find(u8, path, "$deltatoken") == null)
                    &.{.{ .id = "c3", .changeKey = "one" }}
                else
                    &.{};
                return json(arena, .{ .value = rows, .@"@odata.deltaLink" = cursor });
            }
            if (mem.find(u8, path, "$deltatoken") != null) {
                if (self.expire.swap(false, .acq_rel)) return .{ .status = 410, .body = "" };
                if (self.hostile.swap(false, .acq_rel)) return json(arena, .{ .value = @as([]const Row, &.{}), .@"@odata.nextLink" = "https://untrusted.invalid/v1.0/me/contacts/delta?token=x" });
                if (phase == 2 and mem.find(u8, path, "p1") != null) {
                    const rows: []const Row = &.{ .{ .id = "c1", .changeKey = "two" }, .{ .id = "c2", .@"@removed" = .{ .reason = "deleted" } } };
                    return json(arena, .{ .value = rows, .@"@odata.nextLink" = base ++ "/contacts/delta?$skiptoken=incremental" });
                }
                return json(arena, .{ .value = @as([]const Row, &.{}), .@"@odata.deltaLink" = cursor });
            }
            if (mem.find(u8, path, "$skiptoken") != null) {
                if (self.fail_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
                const rows: []const Row = if (phase == 1) &.{.{ .id = "c2", .changeKey = "one" }} else &.{};
                return json(arena, .{ .value = rows, .@"@odata.deltaLink" = cursor });
            }
            _ = self.initial_rounds.fetchAdd(1, .release);
            const rows: []const Row = &.{.{ .id = "c1", .changeKey = if (phase == 1) "one" else "two" }};
            return json(arena, .{ .value = rows, .@"@odata.nextLink" = base ++ "/contacts/delta?$skiptoken=initial" });
        }
        if (mem.startsWith(u8, endpoint, root ++ "/contacts/")) {
            if (mem.find(u8, path, "cardamum-vcard") == null) return error.StashNotExpanded;
            const id = endpoint[(root ++ "/contacts/").len..];
            if (phase == 2 and mem.eql(u8, id, "c2")) return .{ .status = 404, .body = "" };
            const changed = phase == 2 and mem.eql(u8, id, "c1");
            const name = if (mem.eql(u8, id, "c1")) (if (changed) "Ada Updated" else "Ada Original") else if (mem.eql(u8, id, "c2")) "Removed" else if (mem.eql(u8, id, "c3")) "Nested" else return error.UnknownContact;
            _ = self.contact_reads.fetchAdd(1, .release);
            return json(arena, .{
                .id = id,
                .changeKey = if (changed) "two" else "one",
                .displayName = name,
                .emailAddresses = &.{.{ .address = try std.fmt.allocPrint(arena, "{s}@example.invalid", .{id}) }},
                .singleValueExtendedProperties = &.{.{
                    .id = "String {c8e5e5cf-3f6c-4f0a-9d4e-52f1e7b2a9d3} Name cardamum-vcard",
                    .value = try std.fmt.allocPrint(arena, "UID:uid-{s}\nX-FIXTURE:preserved", .{id}),
                }},
            });
        }
        return error.UnexpectedPimRequest;
    }

    fn respondCalendar(self: *State, arena: Allocator, path: []const u8, endpoint: []const u8) !Reply {
        const phase = self.calendar_phase.load(.acquire);
        if (mem.eql(u8, endpoint, root ++ "/calendars")) {
            if (phase == 3) return json(arena, .{ .value = &.{.{ .id = "primary", .name = "Calendar", .isDefaultCalendar = true }} });
            if (mem.find(u8, path, "$skiptoken") != null) return json(arena, .{ .value = &.{.{ .id = "other", .name = "Other", .isDefaultCalendar = false }} });
            return json(arena, .{ .value = &.{.{ .id = "primary", .name = "Calendar", .isDefaultCalendar = true }}, .@"@odata.nextLink" = base ++ "/calendars?$skiptoken=other" });
        }
        if (mem.eql(u8, endpoint, root ++ "/calendars/other/events")) {
            const rows: []const EventRow = &.{.{ .id = "other-event", .changeKey = "one" }};
            return json(arena, .{ .value = rows });
        }
        if (mem.eql(u8, endpoint, root ++ "/calendars/primary/events")) {
            if (mem.find(u8, path, "$skiptoken") != null) {
                if (self.fail_calendar_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
                const rows: []const EventRow = if (phase == 1)
                    &.{ .{ .id = "removed", .changeKey = "one" }, .{ .id = "z-vanish", .changeKey = "one" } }
                else
                    &.{ .{ .id = "z-new", .changeKey = "one" }, .{ .id = "z-vanish", .changeKey = "two" } };
                return json(arena, .{ .value = rows });
            }
            const rows: []const EventRow = &.{
                .{ .id = "all-day", .changeKey = "one" },
                .{ .id = "series", .changeKey = "master-one", .type = "seriesMaster" },
                .{ .id = "instance-listed", .changeKey = "one", .type = "occurrence", .seriesMasterId = "series" },
            };
            const next = if (self.hostile_calendar.swap(false, .acq_rel)) "https://untrusted.invalid/v1.0/me/calendars/primary/events?next=x" else base ++ "/calendars/primary/events?$skiptoken=2";
            return json(arena, .{ .value = rows, .@"@odata.nextLink" = next });
        }
        if (mem.eql(u8, endpoint, root ++ "/events/series/instances")) {
            _ = self.instance_reads.fetchAdd(1, .release);
            if (mem.find(u8, path, "$skiptoken") != null) {
                if (self.fail_instance_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
                const changed = phase != 1;
                return json(arena, .{ .value = &.{.{
                    .id = "exception",
                    .type = "exception",
                    .seriesMasterId = "series",
                    .changeKey = if (changed) "ex-two" else "ex-one",
                    .originalStart = "2026-11-02T15:00:00Z",
                    .subject = if (changed) "Moved twice" else "Moved first",
                    .start = .{ .dateTime = if (changed) "2026-11-02T17:00:00.0000000" else "2026-11-02T16:00:00.0000000", .timeZone = "UTC" },
                    .end = .{ .dateTime = if (changed) "2026-11-02T17:30:00.0000000" else "2026-11-02T16:30:00.0000000", .timeZone = "UTC" },
                    .originalStartTimeZone = "Eastern Standard Time",
                    .originalEndTimeZone = "Eastern Standard Time",
                }} });
            }
            if (mem.find(u8, path, "originalStart") == null or mem.find(u8, path, "startDateTime=") == null or mem.find(u8, path, "endDateTime=") == null) return error.MissingInstanceProjection;
            return json(arena, .{ .value = &.{.{ .id = "ordinary", .type = "occurrence", .seriesMasterId = "series" }}, .@"@odata.nextLink" = base ++ "/events/series/instances?$skiptoken=exceptions" });
        }
        if (mem.eql(u8, endpoint, root ++ "/events/series")) {
            if (mem.find(u8, path, "pimalaya-ical") == null or mem.find(u8, path, "cancelledOccurrences") == null) return error.MissingEventProjection;
            _ = self.calendar_reads.fetchAdd(1, .release);
            return json(arena, .{
                .id = "series",
                .iCalUId = "graph-uid",
                .changeKey = "master-one",
                .type = "seriesMaster",
                .subject = "Weekly planning",
                .start = .{ .dateTime = "2026-10-26T14:00:00.0000000", .timeZone = "UTC" },
                .end = .{ .dateTime = "2026-10-26T14:30:00.0000000", .timeZone = "UTC" },
                .originalStartTimeZone = "Eastern Standard Time",
                .originalEndTimeZone = "Eastern Standard Time",
                .recurrence = .{ .pattern = .{ .type = "weekly", .interval = 1, .daysOfWeek = &.{"monday"}, .firstDayOfWeek = "monday" }, .range = .{ .type = "endDate", .startDate = "2026-10-26", .endDate = "2026-12-01" } },
                .cancelledOccurrences = &.{"OID.2026-11-09"},
                .singleValueExtendedProperties = &.{.{ .id = "String {c8e5e5cf-3f6c-4f0a-9d4e-52f1e7b2a9d3} Name pimalaya-ical", .value = "UID:local-series\nX-FIXTURE:retained" }},
                .organizer = .{ .emailAddress = .{ .address = "organizer@example.invalid", .name = "Organizer" } },
                .attendees = &.{.{ .emailAddress = .{ .address = "attendee@example.invalid" }, .status = .{ .response = "accepted" } }},
            });
        }
        if (mem.startsWith(u8, endpoint, root ++ "/events/")) {
            const id = endpoint[(root ++ "/events/").len..];
            _ = self.calendar_reads.fetchAdd(1, .release);
            if (phase != 1 and mem.eql(u8, id, "z-vanish")) return .{ .status = 404, .body = "" };
            const subject = if (mem.eql(u8, id, "all-day")) "Holiday" else if (mem.eql(u8, id, "removed")) "Removed" else if (mem.eql(u8, id, "other-event")) "Other" else if (mem.eql(u8, id, "z-new")) "New" else if (mem.eql(u8, id, "z-vanish")) "Vanished" else return error.UnknownEvent;
            return json(arena, .{
                .id = id,
                .iCalUId = try std.fmt.allocPrint(arena, "uid-{s}", .{id}),
                .changeKey = "one",
                .type = "singleInstance",
                .subject = subject,
                .isAllDay = true,
                .start = .{ .dateTime = "2026-12-25T00:00:00", .timeZone = "UTC" },
                .end = .{ .dateTime = "2026-12-26T00:00:00", .timeZone = "UTC" },
            });
        }
        return error.UnexpectedCalendarRequest;
    }
};

fn json(arena: Allocator, value: anytype) !Reply {
    return .{ .body = try std.json.Stringify.valueAlloc(arena, value, .{}) };
}
