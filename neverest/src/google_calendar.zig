//! Google Calendar sync-token connector. The local identity is a calendar
//! event/master id, with one body for its entire recurring series.
const std = @import("std");
const google = @import("google_http.zig");
const event = @import("google_event.zig");
const local = @import("store.zig");
const pim = @import("pim_store.zig");
const placements = @import("placements.zig");
const writes = @import("pim_write.zig");
const remote = @import("remote_http.zig");
const time = @import("pim_time.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const base = "https://www.googleapis.com/calendar/v3/";
pub const credential = "gcal.auth.token";
pub const source = "gcal";
const listing_limit = 64 * 1024 * 1024;

const CalendarRow = struct {
    id: []const u8,
    summary: ?[]const u8 = null,
    summaryOverride: ?[]const u8 = null,
    primary: ?bool = null,
    timeZone: ?[]const u8 = null,
};
const CalendarPage = struct { items: ?[]const CalendarRow = null, nextPageToken: ?[]const u8 = null };

fn nextPage(arena: Allocator, current: ?[]const u8, followed: *std.StringHashMapUnmanaged(void)) !?[]const u8 {
    const token = current orelse return null;
    if (token.len == 0) return error.InvalidGoogleResponse;
    const retained = try arena.dupe(u8, token);
    if ((try followed.getOrPut(arena, retained)).found_existing) return error.GooglePagingLoop;
    return retained;
}

pub fn listCalendars(gpa: Allocator, arena: Allocator, client: *google.Client) ![]const local.Collection {
    var collections: std.ArrayList(local.Collection) = .empty;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var token: ?[]const u8 = null;
    var primary_found = false;
    while (true) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var url: Io.Writer.Allocating = .init(a);
        try url.writer.writeAll(base ++ "users/me/calendarList?showHidden=true");
        try google.appendQuery(&url.writer, a, "pageToken", token);
        const response = try client.get(a, url.written());
        try response.expect(200);
        const page = try response.json(CalendarPage, a);
        for (page.items orelse &.{}) |row| {
            const id = try arena.dupe(u8, row.id);
            if (id.len == 0 or (try ids.getOrPut(arena, id)).found_existing) return error.GoogleCollectionIdentityCollision;
            const primary = row.primary orelse false;
            if (primary and primary_found) return error.GoogleCollectionIdentityCollision;
            if (primary) primary_found = true;
            try collections.append(arena, .{
                .source = source,
                .kind = .calendar,
                .remote_id = id,
                .name = try arena.dupe(u8, row.summaryOverride orelse row.summary orelse id),
                .role = if (primary) "default" else null,
                .time_zone = if (row.timeZone) |calendar_zone| try arena.dupe(u8, calendar_zone) else null,
            });
        }
        token = try nextPage(arena, page.nextPageToken, &followed) orelse break;
    }
    return collections.toOwnedSlice(arena);
}

const Page = struct { items: ?[]const event.Event = null, nextPageToken: ?[]const u8 = null, nextSyncToken: ?[]const u8 = null };
const Group = struct { master: ?event.Event = null, overrides: std.ArrayList(event.Event) = .empty };
const Delta = struct { groups: std.StringHashMapUnmanaged(Group), checkpoint: []const u8, full: bool };

fn eventUrl(arena: Allocator, collection: local.Collection) ![]const u8 {
    return std.fmt.allocPrint(arena, base ++ "calendars/{s}/events", .{try google.value(arena, collection.remote_id)});
}

fn enumerate(arena: Allocator, client: *google.Client, collection: local.Collection, held: ?[]const u8) !Delta {
    const endpoint = try eventUrl(arena, collection);
    var token = if (held) |bytes| if (bytes.len != 0 and std.unicode.utf8ValidateSlice(bytes)) bytes else null else null;
    var page_token: ?[]const u8 = null;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var rows: std.StringHashMapUnmanaged(event.Event) = .empty;
    var checkpoint: []const u8 = undefined;
    while (true) {
        var url: Io.Writer.Allocating = .init(arena);
        try url.writer.print("{s}?maxResults=2500&showDeleted=true", .{endpoint});
        try google.appendQuery(&url.writer, arena, "syncToken", token);
        try google.appendQuery(&url.writer, arena, "pageToken", page_token);
        const response = try client.request(arena, .GET, url.written(), null, listing_limit);
        if (response.status == 410 and token != null) {
            token = null;
            page_token = null;
            followed.clearRetainingCapacity();
            rows.clearRetainingCapacity();
            continue;
        }
        try response.expect(200);
        // The entire set is needed to group a master's exceptions across
        // pages. Strings can reference the response bytes in this arena.
        const page = try std.json.parseFromSliceLeaky(Page, arena, response.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
        for (page.items orelse &.{}) |row| {
            if (row.id.len == 0) return error.InvalidGoogleEvent;
            try rows.put(arena, row.id, row);
        }
        if (page.nextPageToken != null) {
            if (page.nextSyncToken != null) return error.InvalidGoogleResponse;
            page_token = try nextPage(arena, page.nextPageToken, &followed);
            continue;
        }
        checkpoint = page.nextSyncToken orelse return error.InvalidGoogleResponse;
        if (checkpoint.len == 0) return error.InvalidGoogleResponse;
        break;
    }
    var groups: std.StringHashMapUnmanaged(Group) = .empty;
    var iterator = rows.valueIterator();
    while (iterator.next()) |row| {
        const id = row.recurringEventId orelse row.id;
        if (id.len == 0) return error.InvalidGoogleEvent;
        const entry = try groups.getOrPut(arena, id);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        if (row.recurringEventId != null) {
            try entry.value_ptr.overrides.append(arena, row.*);
        } else entry.value_ptr.master = row.*;
    }
    return .{ .groups = groups, .checkpoint = checkpoint, .full = token == null };
}

fn readSeries(arena: Allocator, client: *google.Client, collection: local.Collection, id: []const u8) !?Group {
    const endpoint = try eventUrl(arena, collection);
    const master_url = try std.fmt.allocPrint(arena, "{s}/{s}", .{ endpoint, try google.value(arena, id) });
    const response = try client.get(arena, master_url);
    if (response.status == 404 or response.status == 410) return null;
    try response.expect(200);
    const master = try response.json(event.Event, arena);
    if (!mem.eql(u8, master.id, id) or master.recurringEventId != null) return error.InvalidGoogleEvent;
    if (master.cancelled()) return null;
    var group: Group = .{ .master = master };
    if (!master.recurring()) return group;
    const uid = master.iCalUID orelse return error.InvalidGoogleEvent;
    var rows: std.StringHashMapUnmanaged(event.Event) = .empty;
    var token: ?[]const u8 = null;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        var url: Io.Writer.Allocating = .init(arena);
        try url.writer.print("{s}?showDeleted=true&maxResults=2500", .{endpoint});
        try google.appendQuery(&url.writer, arena, "iCalUID", uid);
        try google.appendQuery(&url.writer, arena, "pageToken", token);
        const page_response = try client.request(arena, .GET, url.written(), null, listing_limit);
        try page_response.expect(200);
        const page = try std.json.parseFromSliceLeaky(Page, arena, page_response.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
        for (page.items orelse &.{}) |row| {
            if (mem.eql(u8, row.recurringEventId orelse "", id)) {
                if (row.id.len == 0) return error.InvalidGoogleException;
                try rows.put(arena, row.id, row);
            }
        }
        token = try nextPage(arena, page.nextPageToken, &followed) orelse break;
    }
    var values = rows.valueIterator();
    while (values.next()) |row| try group.overrides.append(arena, row.*);
    return group;
}

fn whole(group: Group, full: bool) bool {
    const master = group.master orelse return false;
    return full or (!master.recurring() and group.overrides.items.len == 0);
}

fn pullCalendar(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *google.Client, collection: local.Collection) !pim.Report {
    var delta = try enumerate(arena, client, collection, try owner.sourceCheckpoint(arena, collection));
    var report: pim.Report = .{};
    var handles: std.ArrayList([]const u8) = .empty;
    const full = delta.full and !owner.store.policy.rules(collection.source).capped;
    var iterator = delta.groups.iterator();
    while (iterator.next()) |entry| {
        try Io.checkCancel(owner.store.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var group = entry.value_ptr.*;
        var removed = if (group.master) |master| master.cancelled() else false;
        if (!removed and !whole(group, delta.full)) {
            if (try readSeries(a, client, collection, entry.key_ptr.*)) |complete| {
                group = complete;
            } else removed = true;
        }
        if (!removed) {
            const master = group.master orelse return error.InvalidGoogleEvent;
            const revision = try event.revision(a, master, group.overrides.items);
            if (try pim.needsBody(owner, a, collection, entry.key_ptr.*, revision)) {
                report.note(try place(owner, a, collection, group));
            } else report.unchanged += 1;
        }
        if (removed != full) try handles.append(arena, entry.key_ptr.*);
    }
    report.removed = try owner.completeDelta(arena, collection, handles.items, full, delta.checkpoint);
    return report;
}

pub fn pull(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *google.Client) !pim.Report {
    const calendars = try owner.store.policy.filter(arena, try listCalendars(gpa, arena, client));
    return pullListed(gpa, arena, owner, client, calendars);
}

fn pullListed(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *google.Client, calendars: []const local.Collection) !pim.Report {
    try owner.declare(arena, calendars);
    var report: pim.Report = .{};
    for (calendars) |collection| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.merge(try pullCalendar(gpa, scratch.allocator(), owner, client, collection));
    }
    const retired = try owner.retireCollections(arena, source, .calendar, calendars);
    report.collections_removed = retired.removed;
    report.collections_held = retired.held;
    return report;
}

const Alignment = enum { complete, partial, divergent };

fn zone(collection: local.Collection) []const u8 {
    return collection.time_zone orelse "UTC";
}

fn encodeStored(owner: local.Owner, arena: Allocator, collection: local.Collection, hash: []const u8, key: ?[]const u8) !event.Encoded {
    return event.encode(arena, owner.store.io, try writes.body(owner, arena, hash), zone(collection), key);
}

fn equivalentOverride(arena: Allocator, io: Io, rows: []const event.Event, desired: event.Event) !?event.Event {
    const original = desired.originalStartTime orelse return error.InvalidGoogleException;
    var found: ?event.Event = null;
    for (rows) |row| {
        const occurrence = row.originalStartTime orelse return error.InvalidGoogleException;
        if (!try event.sameOccurrence(arena, io, original, occurrence)) continue;
        if (found != null) return error.DuplicateCalendarException;
        found = row;
    }
    return found;
}

/// A partial series is recoverable only when every remote component can be
/// accounted for by the original base or the intended mutation. The owner
/// must never finish a partial series over an independent event edit.
fn classify(arena: Allocator, io: Io, desired: event.Encoded, previous: ?event.Encoded, observed: Group, allow_absent_cancelled: bool) !Alignment {
    const master = observed.master orelse return .divergent;
    var complete = try event.matches(arena, io, desired.master, master, true);
    if (!complete) {
        const quiet = event.quiet(master) and desired.scheduled and desired.overrides.len != 0 and try event.matches(arena, io, try event.quietMaster(arena, desired.master), master, true);
        const unchanged = if (previous) |old| try event.matches(arena, io, old.master, master, true) else false;
        if (!quiet and !unchanged) return .divergent;
    }
    for (observed.overrides.items) |instance| {
        if (try equivalentOverride(arena, io, desired.overrides, instance)) |wanted| {
            if (try event.matches(arena, io, wanted, instance, false)) continue;
        } else if (instance.cancelled() and try event.excluded(arena, io, desired.master, instance)) {
            continue;
        }
        const old = if (previous) |base_event| try equivalentOverride(arena, io, base_event.overrides, instance) else null;
        if (old == null or !try event.matches(arena, io, old.?, instance, false)) return .divergent;
        complete = false;
    }
    for (desired.overrides) |wanted| {
        if (try equivalentOverride(arena, io, observed.overrides.items, wanted)) |instance| {
            if (!try event.matches(arena, io, wanted, instance, false)) complete = false;
        } else {
            if (previous) |old| if (try equivalentOverride(arena, io, old.overrides, wanted) != null) return .divergent;
            if (!allow_absent_cancelled or !wanted.cancelled()) complete = false;
        }
    }
    return if (complete) .complete else .partial;
}

fn resource(owner: local.Owner, arena: Allocator, observed: Group) !pim.Remote {
    const master = observed.master orelse return error.InvalidGoogleEvent;
    return .{ .handle = master.id, .revision = try event.revision(arena, master, observed.overrides.items), .body = try event.project(arena, owner.store.io, master, observed.overrides.items) };
}

fn place(owner: local.Owner, arena: Allocator, collection: local.Collection, observed: Group) !pim.Change {
    const master = observed.master orelse return error.InvalidGoogleEvent;
    const actual = try resource(owner, arena, observed);
    var reserved = try pim.findReservedHandle(owner, arena, collection, master.id);
    if (reserved == null) {
        if (event.marker(master)) |key| reserved = try pim.findReservation(owner, arena, collection, key);
        if (reserved) |sent| try pim.rememberHandle(owner, arena, collection, sent.item, master.id);
    }
    if (reserved) |sent| {
        const desired = try encodeStored(owner, arena, collection, sent.hash, null);
        const state = try classify(arena, owner.store.io, desired, null, observed, false);
        return switch (state) {
            .complete => pim.confirmProjected(owner, arena, collection, sent, actual, true),
            .partial => .unchanged,
            .divergent => pim.confirmProjected(owner, arena, collection, sent, actual, false),
        };
    }
    if (try pim.findPendingEdit(owner, arena, collection, master.id)) |sent| {
        const desired = encodeStored(owner, arena, collection, sent.hash, null) catch |err| {
            if (event.invalidLocal(err)) return pim.import(owner, arena, collection, actual);
            return err;
        };
        const previous = if (sent.base_hash) |hash| encodeStored(owner, arena, collection, hash, null) catch |err| blk: {
            if (event.invalidLocal(err)) break :blk null;
            return err;
        } else null;
        switch (try classify(arena, owner.store.io, desired, previous, observed, false)) {
            .complete => return pim.confirmProjected(owner, arena, collection, sent, actual, true),
            .partial => return .unchanged,
            .divergent => {},
        }
    }
    return pim.import(owner, arena, collection, actual);
}

const Mutation = union(enum) { ok, stale, absent, refused: u16 };

fn mutation(response: remote.Response) !Mutation {
    return switch (response.status) {
        200, 204 => .ok,
        409, 412 => .stale,
        404, 410 => .absent,
        400, 403, 405, 413, 415, 422 => .{ .refused = response.status },
        else => {
            try response.expect(200);
            unreachable;
        },
    };
}

fn eventAddress(arena: Allocator, collection: local.Collection, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ try eventUrl(arena, collection), try google.value(arena, id) });
}

fn conditional(arena: Allocator, client: *google.Client, collection: local.Collection, current: event.Event, payload: ?remote.Payload, notify: bool) !Mutation {
    const etag = current.etag orelse return error.MissingGoogleEventEtag;
    if (etag.len == 0) return error.MissingGoogleEventEtag;
    const url = try std.fmt.allocPrint(arena, "{s}?sendUpdates={s}{s}", .{ try eventAddress(arena, collection, current.id), if (notify) "all" else "none", if (payload == null) "" else "&conferenceDataVersion=1" });
    const response = try client.requestRaw(arena, if (payload == null) "DELETE" else "PATCH", url, payload, &.{.{ .name = "If-Match", .value = etag }}, remote.max_json_bytes, true, null);
    return mutation(response);
}

fn updateEvent(arena: Allocator, io: Io, client: *google.Client, collection: local.Collection, current: event.Event, desired: event.Event, notify: bool, master: bool) !Mutation {
    if (try event.matches(arena, io, desired, current, master)) return .ok;
    if (desired.cancelled()) return conditional(arena, client, collection, current, null, notify);
    var patch = try event.patch(arena, io, desired, current, master);
    // The master was inserted without invitees so a recurring series would
    // be sent only after every requested exception landed. Adding the list
    // and removing the stage marker are one conditional request.
    if (master and event.quiet(current) and notify) {
        const private = try event.privatePatch(arena, desired, current);
        var updated_private = private;
        try updated_private.put(arena, event.quiet_key, .null);
        var extension: std.json.ObjectMap = .{};
        try extension.put(arena, "private", .{ .object = updated_private });
        try patch.put(arena, "extendedProperties", .{ .object = extension });
    }
    if (patch.count() == 0) return .ok;
    return conditional(arena, client, collection, current, try writes.payload(arena, patch), notify);
}

fn readInstance(arena: Allocator, io: Io, client: *google.Client, collection: local.Collection, id: []const u8, original: event.DateTime) !?event.Event {
    const instant = try event.occurrenceInstant(arena, io, original);
    const from = try time.DateTime.isoUtc(@max((time.DateTime{ .year = 1, .month = 1, .day = 1 }).unix(), instant - 2 * 86400), arena);
    const to = try time.DateTime.isoUtc(@min((time.DateTime{ .year = 9999, .month = 12, .day = 31 }).unix(), instant + 2 * 86400), arena);
    const endpoint = try eventAddress(arena, collection, id);
    var token: ?[]const u8 = null;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var found: ?event.Event = null;
    while (true) {
        try Io.checkCancel(io);
        var url: Io.Writer.Allocating = .init(arena);
        try url.writer.print("{s}/instances?showDeleted=true&maxResults=250", .{endpoint});
        try google.appendQuery(&url.writer, arena, "timeMin", from);
        try google.appendQuery(&url.writer, arena, "timeMax", to);
        try google.appendQuery(&url.writer, arena, "pageToken", token);
        const response = try client.request(arena, .GET, url.written(), null, listing_limit);
        if (writes.absent(response.status)) return null;
        try response.expect(200);
        const page = try response.json(Page, arena);
        for (page.items orelse &.{}) |row| {
            if (!mem.eql(u8, row.recurringEventId orelse "", id)) return error.InvalidGoogleException;
            const value = row.originalStartTime orelse return error.InvalidGoogleException;
            if (!try event.sameOccurrence(arena, io, original, value)) continue;
            if (found != null and !mem.eql(u8, found.?.id, row.id)) return error.DuplicateCalendarException;
            found = row;
        }
        token = try nextPage(arena, page.nextPageToken, &followed) orelse return found;
    }
}

fn writeOverrides(arena: Allocator, io: Io, client: *google.Client, collection: local.Collection, desired: event.Encoded, observed: Group, notify: bool) !Mutation {
    const master = observed.master orelse return .absent;
    for (desired.overrides) |wanted| {
        try Io.checkCancel(io);
        const current = (try equivalentOverride(arena, io, observed.overrides.items, wanted)) orelse (try readInstance(arena, io, client, collection, master.id, wanted.originalStartTime.?)) orelse {
            if (wanted.cancelled()) continue;
            return .{ .refused = 422 };
        };
        const updated = try updateEvent(arena, io, client, collection, current, wanted, notify, false);
        switch (updated) {
            .ok => {},
            .absent => if (!wanted.cancelled()) return updated,
            else => return updated,
        }
    }
    // An explicit EXDATE, unlike removing an override, requests cancellation.
    // Some servers leave an overridden instance visible after the master
    // rule changes, in which case cancel that exact remaining occurrence.
    for (observed.overrides.items) |instance| {
        if (instance.cancelled() or try equivalentOverride(arena, io, desired.overrides, instance) != null) continue;
        if (!try event.excluded(arena, io, desired.master, instance)) continue;
        const outcome = try conditional(arena, client, collection, instance, null, notify);
        switch (outcome) {
            .ok, .absent => {},
            else => return outcome,
        }
    }
    return .ok;
}

fn owns(organizer: ?[]const u8, collection: local.Collection, email: []const u8) bool {
    const address = organizer orelse return true;
    return std.ascii.eqlIgnoreCase(address, email) or std.ascii.eqlIgnoreCase(address, collection.remote_id);
}

fn organizerOf(master: event.Event) ?[]const u8 {
    return if (master.organizer) |organizer| organizer.email else null;
}

fn recordInvalid(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, err: anyerror, report: *writes.Report) !void {
    try placements.refuse(owner, arena, collection, pending, try std.fmt.allocPrint(arena, "Calendar content cannot be written to Google ({s})", .{@errorName(err)}));
    report.held += 1;
}

fn finish(owner: local.Owner, arena: Allocator, client: *google.Client, collection: local.Collection, sent: pim.Reservation, desired: event.Encoded, id: []const u8, creating: bool, report: *writes.Report) !void {
    const observed = (try readSeries(arena, client, collection, id)) orelse {
        report.held += 1;
        return;
    };
    const state = try classify(arena, owner.store.io, desired, null, observed, true);
    const change = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), state == .complete);
    if (change == .conflicted) report.held += 1 else if (creating) {
        report.created += 1;
    } else {
        report.updated += 1;
    }
}

fn mutationFailed(owner: local.Owner, arena: Allocator, client: *google.Client, collection: local.Collection, pending: placements.Pending, id: []const u8, sent: pim.Reservation, outcome: Mutation, creating: bool, report: *writes.Report) !void {
    if (try readSeries(arena, client, collection, id)) |observed| {
        if (outcome == .refused) {
            if (creating or !writes.preflight(pending, try event.revision(arena, observed.master.?, observed.overrides.items))) {
                _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), false);
            } else try writes.recordRefusal(owner, arena, collection, pending, outcome.refused);
        } else _ = try place(owner, arena, collection, observed);
    } else if (creating) {
        // The server supplied the id, so an absent master is evidence that
        // it was deleted. Keep the local version available without another
        // automatic non-idempotent POST.
        try pim.rejectCreate(owner, arena, collection, pending, "The acknowledged Google event is no longer present");
    } else try placements.removed(owner, arena, collection, pending);
    report.held += 1;
}

fn finishCreate(owner: local.Owner, arena: Allocator, client: *google.Client, collection: local.Collection, pending: placements.Pending, sent: pim.Reservation, desired: event.Encoded, observed: Group, account_email: []const u8, report: *writes.Report) !void {
    const master = observed.master.?;
    const state = try classify(arena, owner.store.io, desired, null, observed, false);
    if (state == .divergent) {
        _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), false);
        report.held += 1;
        return;
    }
    // Do not send new invitations if the reserved local item was deleted
    // while its creation was in flight. The confirmed identity can be
    // retired safely by the following delete pass.
    if (pending.deleted) {
        const notify = !event.quiet(master) and desired.scheduled and owns(organizerOf(master), collection, account_email);
        const outcome = try conditional(arena, client, collection, master, null, notify);
        switch (outcome) {
            .ok, .absent => {
                try placements.removed(owner, arena, collection, pending);
                report.removed += 1;
            },
            .stale => {
                if (try readSeries(arena, client, collection, master.id)) |updated| _ = try place(owner, arena, collection, updated) else try placements.removed(owner, arena, collection, pending);
                report.held += 1;
            },
            .refused => |status| {
                _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), true);
                try placements.refuse(owner, arena, collection, pending, try std.fmt.allocPrint(arena, "Google refused calendar deletion (HTTP {d})", .{status}));
                report.held += 1;
            },
        }
        return;
    }
    if (state == .complete) {
        _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), true);
        report.created += 1;
        return;
    }
    const notify = desired.scheduled and owns(organizerOf(desired.master), collection, account_email);
    const overridden = try writeOverrides(arena, owner.store.io, client, collection, desired, observed, notify and !event.quiet(master));
    if (overridden != .ok) return mutationFailed(owner, arena, client, collection, pending, master.id, sent, overridden, true, report);
    if (event.quiet(master)) {
        const latest = (try readSeries(arena, client, collection, master.id)) orelse {
            report.held += 1;
            return;
        };
        if (try classify(arena, owner.store.io, desired, null, latest, true) == .divergent) {
            _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, latest), false);
            report.held += 1;
            return;
        }
        const invited = try updateEvent(arena, owner.store.io, client, collection, latest.master.?, desired.master, notify, true);
        if (invited != .ok) return mutationFailed(owner, arena, client, collection, pending, master.id, sent, invited, true, report);
    }
    try finish(owner, arena, client, collection, sent, desired, master.id, true, report);
}

fn createEvent(owner: local.Owner, arena: Allocator, client: *google.Client, collection: local.Collection, pending: placements.Pending, account_email: []const u8, report: *writes.Report) !void {
    if (pending.refusal) |reason| {
        if (!mem.startsWith(u8, reason, "unconfirmed:") or pending.handle[0] == 1) {
            report.held += 1;
            return;
        }
        const sent = (try pim.findReservedHandle(owner, arena, collection, pending.handle)) orelse return error.BindingChanged;
        const desired = try encodeStored(owner, arena, collection, sent.hash, null);
        const observed = (try readSeries(arena, client, collection, pending.handle)) orelse {
            if (pending.deleted) {
                try placements.removed(owner, arena, collection, pending);
                report.removed += 1;
            } else {
                try pim.rejectCreate(owner, arena, collection, pending, "The acknowledged Google event is no longer present");
                report.held += 1;
            }
            return;
        };
        return finishCreate(owner, arena, client, collection, pending, sent, desired, observed, account_email, report);
    }
    if (pending.deleted) {
        try placements.removed(owner, arena, collection, pending);
        report.removed += 1;
        return;
    }
    const hash = pending.hash orelse return error.InvalidPimResource;
    const key = try writes.key(arena, owner);
    const desired = encodeStored(owner, arena, collection, hash, key) catch |err| {
        if (!event.invalidLocal(err)) return err;
        return recordInvalid(owner, arena, collection, pending, err, report);
    };
    const organized = owns(organizerOf(desired.master), collection, account_email);
    const notify = desired.scheduled and organized;
    const quiet = notify and desired.overrides.len != 0;
    const insert = desired.master.iCalUID == null or notify or (desired.meeting and organized);
    var master = if (quiet) try event.quietMaster(arena, desired.master) else desired.master;
    if (insert) master.organizer = null;
    const endpoint = try eventUrl(arena, collection);
    const url = if (insert) try std.fmt.allocPrint(arena, "{s}?sendUpdates={s}&conferenceDataVersion=1", .{ endpoint, if (notify and !quiet) "all" else "none" }) else try std.fmt.allocPrint(arena, "{s}/import?conferenceDataVersion=1", .{endpoint});
    var reservation: writes.Reserve = .{ .owner = owner, .arena = arena, .collection = collection, .pending = pending, .key = key };
    var handover: remote.Handover = .{ .context = &reservation, .mark = writes.Reserve.mark };
    const response = try client.requestMarked(arena, .POST, url, try writes.payload(arena, try event.writable(arena, master, true)), remote.max_json_bytes, &handover);
    if (writes.retryRejectedCreate(response.status)) {
        try writes.clearCreate(owner, arena, collection, pending);
        try response.expect(200);
    }
    if (writes.refused(response.status)) {
        try writes.recordRefusal(owner, arena, collection, pending, response.status);
        report.held += 1;
        return;
    }
    if (response.status != 201) try response.expect(200);
    const created = try response.json(event.Event, arena);
    if (created.recurringEventId != null) return error.InvalidGoogleEvent;
    try pim.rememberHandle(owner, arena, collection, pending.item, created.id);
    const observed = (try readSeries(arena, client, collection, created.id)) orelse {
        report.held += 1;
        return;
    };
    try finishCreate(owner, arena, client, collection, pending, .{ .item = pending.item, .hash = hash }, desired, observed, account_email, report);
}

fn pushItem(owner: local.Owner, arena: Allocator, client: *google.Client, collection: local.Collection, pending: placements.Pending, account_email: []const u8, report: *writes.Report) !void {
    if (pending.conflicted or (pending.deleted and try placements.hasPendingDestination(owner, arena, collection, pending))) {
        report.held += 1;
        return;
    }
    if (!pending.base_present) return createEvent(owner, arena, client, collection, pending, account_email, report);
    if (pending.refusal != null) {
        report.held += 1;
        return;
    }
    const observed = (try readSeries(arena, client, collection, pending.handle)) orelse {
        try placements.removed(owner, arena, collection, pending);
        if (pending.deleted) report.removed += 1 else report.held += 1;
        return;
    };
    const master = observed.master.?;
    const revision = try event.revision(arena, master, observed.overrides.items);
    if (pending.deleted) {
        if (!writes.preflight(pending, revision)) {
            _ = try place(owner, arena, collection, observed);
            report.held += 1;
            return;
        }
        const has_attendees = if (master.attendees) |attendees| attendees.len != 0 else false;
        const notify = has_attendees and owns(organizerOf(master), collection, account_email);
        switch (try conditional(arena, client, collection, master, null, notify)) {
            .ok, .absent => {
                try placements.removed(owner, arena, collection, pending);
                report.removed += 1;
            },
            .refused => |status| {
                try writes.recordRefusal(owner, arena, collection, pending, status);
                report.held += 1;
            },
            .stale => {
                if (try readSeries(arena, client, collection, pending.handle)) |updated| _ = try place(owner, arena, collection, updated) else try placements.removed(owner, arena, collection, pending);
                report.held += 1;
            },
        }
        return;
    }
    const hash = pending.hash orelse return error.InvalidPimResource;
    const sent: pim.Reservation = .{ .item = pending.item, .hash = hash };
    const desired = encodeStored(owner, arena, collection, hash, null) catch |err| {
        if (!event.invalidLocal(err)) return err;
        return recordInvalid(owner, arena, collection, pending, err, report);
    };
    const previous = if (pending.base_hash) |base_hash| encodeStored(owner, arena, collection, base_hash, null) catch |err| blk: {
        if (event.invalidLocal(err)) break :blk null;
        return err;
    } else null;
    if (!writes.preflight(pending, revision) and try classify(arena, owner.store.io, desired, previous, observed, false) == .divergent) {
        _ = try place(owner, arena, collection, observed);
        report.held += 1;
        return;
    }
    // Removing an override is a request to restore the generated occurrence,
    // not to cancel it. Google has no direct reset endpoint. Never erase an
    // occurrence merely because the local document omitted its override.
    for (observed.overrides.items) |instance| {
        if (desired.master.recurring() and try equivalentOverride(arena, owner.store.io, desired.overrides, instance) == null and !try event.excluded(arena, owner.store.io, desired.master, instance)) {
            return recordInvalid(owner, arena, collection, pending, error.UnsupportedCalendarOverrideReversion, report);
        }
    }
    const notify = desired.scheduled and owns(organizerOf(desired.master) orelse organizerOf(master), collection, account_email);
    const updated = try updateEvent(arena, owner.store.io, client, collection, master, desired.master, notify, true);
    if (updated != .ok) return mutationFailed(owner, arena, client, collection, pending, master.id, sent, updated, false, report);
    const refreshed = (try readSeries(arena, client, collection, master.id)) orelse {
        try placements.removed(owner, arena, collection, pending);
        report.held += 1;
        return;
    };
    if (try classify(arena, owner.store.io, desired, previous, refreshed, false) == .divergent) {
        _ = try place(owner, arena, collection, refreshed);
        report.held += 1;
        return;
    }
    const overrides = try writeOverrides(arena, owner.store.io, client, collection, desired, refreshed, notify);
    if (overrides != .ok) return mutationFailed(owner, arena, client, collection, pending, master.id, sent, overrides, false, report);
    try finish(owner, arena, client, collection, sent, desired, master.id, false, report);
}

pub fn sync(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *google.Client, configured_email: []const u8) !writes.SyncReport {
    const all_calendars = try listCalendars(gpa, arena, client);
    const calendars = try owner.store.policy.filter(arena, all_calendars);
    var result: writes.SyncReport = .{ .pull = try pullListed(gpa, arena, owner, client, calendars), .push = .{} };
    var email = configured_email;
    for (all_calendars) |collection| if (mem.eql(u8, collection.role orelse "", "default")) {
        email = collection.remote_id;
        break;
    };
    for ([_]bool{ false, true }) |deleting| {
        for (calendars) |collection| {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (!deleting and owner.store.permits(collection, .create)) try placements.stageLacking(owner, a, collection);
            for (try placements.pending(owner, a, collection)) |pending| {
                if (pending.deleted != deleting) continue;
                if (!placements.permitsPimWrite(owner, collection, pending)) {
                    result.push.held += 1;
                    continue;
                }
                try Io.checkCancel(owner.store.io);
                var item = std.heap.ArenaAllocator.init(gpa);
                defer item.deinit();
                try pushItem(owner, item.allocator(), client, collection, pending, email, &result.push);
            }
        }
    }
    return result;
}
