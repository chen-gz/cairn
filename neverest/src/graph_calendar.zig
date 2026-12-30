//! Outlook calendar synchronization using complete event listings. Each
//! recurring series is stored as one iCalendar resource with its exceptions.
const std = @import("std");
const transport = @import("graph_http.zig");
const local = @import("store.zig");
const pim = @import("pim_store.zig");
const event = @import("graph_event.zig");
const time = @import("pim_time.zig");
const calendar = @import("pim_calendar.zig");
const ical = @import("ical_write.zig");
const placements = @import("placements.zig");
const writes = @import("pim_write.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Client = transport.Client;

pub const source = "msgraph-calendar";

fn Page(comptime T: type) type {
    return struct { value: []const T, @"@odata.nextLink": ?[]const u8 = null };
}

const CalendarRow = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    isDefaultCalendar: ?bool = null,
    owner: ?struct { address: ?[]const u8 = null } = null,
};

pub fn listCalendars(gpa: Allocator, arena: Allocator, client: *Client) ![]const local.Collection {
    const first = try client.url(arena, "/calendars?$top=100", .{});
    var url = first;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var collections: std.ArrayList(local.Collection) = .empty;
    var default_found = false;
    const system_zone = try ical.systemZone(arena, client.transport.http_client.io);
    while (true) {
        if ((try followed.getOrPut(arena, url)).found_existing) return error.GraphPagingLoop;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const response = try client.get(a, url);
        try response.expect(200);
        const page = try response.json(Page(CalendarRow), a);
        for (page.value) |row| {
            const id = try arena.dupe(u8, row.id);
            if (id.len == 0 or (try ids.getOrPut(arena, id)).found_existing) return error.GraphFolderIdentityCollision;
            const is_default = row.isDefaultCalendar orelse false;
            if (is_default and default_found) return error.GraphFolderRoleCollision;
            if (is_default) default_found = true;
            try collections.append(arena, .{
                .source = source,
                .kind = .calendar,
                .remote_id = id,
                .name = try arena.dupe(u8, row.name orelse row.id),
                .role = if (is_default) "default" else null,
                .time_zone = system_zone,
                .owner_address = if (row.owner) |owner| if (owner.address) |address| try arena.dupe(u8, address) else null else null,
            });
        }
        const next = page.@"@odata.nextLink" orelse break;
        try transport.sameResource(a, first, next);
        url = try arena.dupe(u8, next);
    }
    return collections.toOwnedSlice(arena);
}

const EventRow = struct {
    id: []const u8,
    changeKey: ?[]const u8 = null,
    type: ?[]const u8 = null,
    seriesMasterId: ?[]const u8 = null,

    fn series(self: EventRow) bool {
        return std.ascii.eqlIgnoreCase(self.type orelse "", "seriesMaster");
    }

    fn instance(self: EventRow) bool {
        const kind = self.type orelse "";
        return self.seriesMasterId != null or std.ascii.eqlIgnoreCase(kind, "exception") or std.ascii.eqlIgnoreCase(kind, "occurrence");
    }
};

fn optionalEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left) |value| return if (right) |other| mem.eql(u8, value, other) else false;
    return right == null;
}

fn listEvents(gpa: Allocator, arena: Allocator, client: *Client, collection: local.Collection) ![]const EventRow {
    const first = try client.url(arena, "/calendars/{s}/events?$select=id,changeKey,type,seriesMasterId&$top=500", .{try transport.segment(arena, collection.remote_id)});
    var url = first;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var rows: std.StringHashMapUnmanaged(EventRow) = .empty;
    while (true) {
        if ((try followed.getOrPut(arena, url)).found_existing) return error.GraphPagingLoop;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const response = try client.get(a, url);
        try response.expect(200);
        const page = try response.json(Page(EventRow), a);
        for (page.value) |row| {
            if (row.id.len == 0) return error.InvalidGraphIdentifier;
            if (row.instance()) continue;
            const entry = try rows.getOrPut(arena, row.id);
            if (entry.found_existing) {
                if (!optionalEqual(entry.value_ptr.changeKey, row.changeKey) or !optionalEqual(entry.value_ptr.type, row.type)) return error.GraphListingChanged;
                continue;
            }
            const id = try arena.dupe(u8, row.id);
            entry.key_ptr.* = id;
            entry.value_ptr.* = .{
                .id = id,
                .changeKey = if (row.changeKey) |revision| try arena.dupe(u8, revision) else null,
                .type = if (row.type) |kind| try arena.dupe(u8, kind) else null,
            };
        }
        const next = page.@"@odata.nextLink" orelse break;
        try transport.sameResource(a, first, next);
        url = try arena.dupe(u8, next);
    }
    var result: std.ArrayList(EventRow) = .empty;
    try result.ensureTotalCapacity(arena, rows.count());
    var values = rows.valueIterator();
    while (values.next()) |row| result.appendAssumeCapacity(row.*);
    mem.sort(EventRow, result.items, {}, rowLess);
    return result.toOwnedSlice(arena);
}

fn rowLess(_: void, left: EventRow, right: EventRow) bool {
    return mem.order(u8, left.id, right.id) == .lt;
}

fn dateOnly(seconds: i64) time.DateTime {
    var today = time.DateTime.fromUnix(@divFloor(seconds, 86400) * 86400);
    today.date_only = true;
    return today;
}

fn instancePages(gpa: Allocator, arena: Allocator, client: *Client, id: []const u8, first: []const u8, exceptions: *std.ArrayList(event.Event), seen: *std.StringHashMapUnmanaged(usize)) !void {
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var url = first;
    while (true) {
        if ((try followed.getOrPut(arena, url)).found_existing) return error.GraphPagingLoop;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const response = try client.get(a, url);
        try response.expect(200);
        const page = try response.json(Page(event.Event), a);
        for (page.value) |row| {
            if (!std.ascii.eqlIgnoreCase(row.type orelse "", "exception")) continue;
            if (row.id.len == 0 or row.originalStart == null or !mem.eql(u8, row.seriesMasterId orelse "", id)) return error.InvalidGraphException;
            const entry = try seen.getOrPut(arena, row.id);
            if (entry.found_existing) {
                if (!optionalEqual(exceptions.items[entry.value_ptr.*].changeKey, row.changeKey)) return error.GraphListingChanged;
                continue;
            }
            // Most instances are ordinary occurrences, which are represented
            // by the master's RRULE. Retain only exceptions past this page.
            const encoded = try std.json.Stringify.valueAlloc(a, row, .{});
            const retained = try std.json.parseFromSliceLeaky(event.Event, arena, encoded, .{ .allocate = .alloc_always });
            entry.key_ptr.* = retained.id;
            entry.value_ptr.* = exceptions.items.len;
            try exceptions.append(arena, retained);
        }
        const next = page.@"@odata.nextLink" orelse break;
        try transport.sameResource(a, first, next);
        url = try arena.dupe(u8, next);
    }
}

fn seriesExceptions(gpa: Allocator, arena: Allocator, io: Io, client: *Client, master: event.Event) ![]const event.Event {
    if (!master.isSeries()) return &.{};
    const recurrence = master.recurrence orelse return error.InvalidGraphRecurrence;
    const today = dateOnly(Io.Clock.real.now(io).toSeconds());
    const span = (try event.instanceSpan(recurrence, today)) orelse return &.{};
    const actual_start = time.DateTime.parse(recurrence.range.startDate) orelse return error.InvalidGraphRecurrence;
    if (span.first.wallSeconds() > actual_start.wallSeconds()) std.log.warn("Graph series {s} starts before the supported instance search window", .{master.id});
    var exceptions: std.ArrayList(event.Event) = .empty;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    const segment = try transport.segment(arena, master.id);
    var from = span.first;
    while (from.wallSeconds() < span.past_last.wallSeconds()) {
        try Io.checkCancel(io);
        const longest = calendar.addMonths(from, 60) catch span.past_last;
        // Graph rejects windows spanning five years plus even one day.
        const limit = try calendar.addDays(longest, -1);
        const to = if (limit.wallSeconds() <= from.wallSeconds() or span.past_last.wallSeconds() < limit.wallSeconds()) span.past_last else limit;
        const start = try time.DateTime.isoUtc(from.wallSeconds(), arena);
        const end = try time.DateTime.isoUtc(to.wallSeconds(), arena);
        const url = try client.url(arena, "/events/{s}/instances?startDateTime={s}&endDateTime={s}&$select={s}&$top=500", .{
            segment,
            try transport.segment(arena, start),
            try transport.segment(arena, end),
            event.instance_select,
        });
        try instancePages(gpa, arena, client, master.id, url, &exceptions, &seen);
        from = to;
    }
    return exceptions.toOwnedSlice(arena);
}

fn pullCalendar(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, collection: local.Collection) !pim.Report {
    const rows = try listEvents(gpa, arena, client, collection);
    var report: pim.Report = .{};
    var handles: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        try Io.checkCancel(owner.store.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        // An instance edit can have its own changeKey. Re-read masters
        // even if their listing revision did not change.
        if (row.series() or try pim.needsBody(owner, a, collection, row.id, row.changeKey)) {
            const observed = (try readSeries(gpa, a, owner, client, row.id)) orelse continue;
            report.note(try place(owner, a, collection, observed));
        } else report.unchanged += 1;
        try handles.append(arena, row.id);
    }
    report.removed = try owner.completePimSnapshot(arena, collection, handles.items);
    return report;
}

pub fn pull(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client) !pim.Report {
    const calendars = try owner.store.policy.filter(arena, try listCalendars(gpa, arena, client));
    return pullListed(gpa, arena, owner, client, calendars);
}

fn pullListed(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, calendars: []const local.Collection) !pim.Report {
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

const Group = struct { master: event.Event, exceptions: []const event.Event };
const Alignment = enum { complete, partial, divergent };

fn eventAddress(arena: Allocator, client: *Client, id: []const u8) ![]const u8 {
    return client.url(arena, "/events/{s}", .{try transport.segment(arena, id)});
}

fn readEvent(arena: Allocator, client: *Client, id: []const u8) !?event.Event {
    const url = try client.url(arena, "/events/{s}?$select={s}&$expand={s}", .{ try transport.segment(arena, id), event.select, try transport.segment(arena, event.stash_expand) });
    const response = try client.get(arena, url);
    if (writes.absent(response.status)) return null;
    try response.expect(200);
    const value = try response.json(event.Event, arena);
    if (!mem.eql(u8, value.id, id)) return error.InvalidGraphResponse;
    return value;
}

fn originalStart(event_value: event.Event) !i64 {
    return (time.DateTime.parse(event_value.originalStart orelse return error.InvalidGraphException) orelse return error.InvalidGraphException).unix();
}

fn readInstance(arena: Allocator, io: Io, client: *Client, id: []const u8, original: i64, search_at: i64) !?event.Event {
    const from = try time.DateTime.isoUtc(@max((time.DateTime{ .year = 1, .month = 1, .day = 1 }).unix(), search_at - 2 * 86400), arena);
    const to = try time.DateTime.isoUtc(@min((time.DateTime{ .year = 9999, .month = 12, .day = 31 }).unix(), search_at + 2 * 86400), arena);
    const first = try client.url(arena, "/events/{s}/instances?startDateTime={s}&endDateTime={s}&$select={s}&$top=500", .{ try transport.segment(arena, id), try transport.segment(arena, from), try transport.segment(arena, to), event.instance_select });
    var url = first;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var found: ?event.Event = null;
    while (true) {
        try Io.checkCancel(io);
        if ((try followed.getOrPut(arena, url)).found_existing) return error.GraphPagingLoop;
        const response = try client.get(arena, url);
        if (writes.absent(response.status)) return null;
        try response.expect(200);
        const page = try response.json(Page(event.Event), arena);
        for (page.value) |row| {
            if (!mem.eql(u8, row.seriesMasterId orelse "", id) or row.id.len == 0) return error.InvalidGraphException;
            if (try originalStart(row) != original) continue;
            if (found != null and !mem.eql(u8, found.?.id, row.id)) return error.DuplicateCalendarException;
            found = row;
        }
        const next = page.@"@odata.nextLink" orelse return found;
        try transport.sameResource(arena, first, next);
        url = next;
    }
}

fn readSeries(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, id: []const u8) !?Group {
    const master = (try readEvent(arena, client, id)) orelse return null;
    if (master.seriesMasterId != null) return error.InvalidGraphException;
    const listed = try seriesExceptions(gpa, arena, owner.store.io, client, master);
    var exceptions: std.ArrayList(event.Event) = .empty;
    for (listed) |value| try exceptions.append(arena, try event.attachOccurrenceStash(arena, master, value));
    // A native-written exception can be moved beyond the ordinary series
    // listing window. Its durable original and new start identify a safe
    // narrow follow-up query without enumerating an unbounded series.
    if (master.recurrence) |recurrence| {
        const today = dateOnly(Io.Clock.real.now(owner.store.io).toSeconds());
        const span = (try event.instanceSpan(recurrence, today)) orelse return .{ .master = master, .exceptions = exceptions.items };
        for (try event.stashedOccurrences(arena, master)) |occurrence| {
            if (occurrence.start >= span.first.wallSeconds() and occurrence.start < span.past_last.wallSeconds()) continue;
            if (try findException(exceptions.items, occurrence.original) != null) continue;
            const instance = (try readInstance(arena, owner.store.io, client, master.id, occurrence.original, occurrence.start)) orelse continue;
            if (!std.ascii.eqlIgnoreCase(instance.type orelse "", "exception")) continue;
            try exceptions.append(arena, try event.attachOccurrenceStash(arena, master, instance));
        }
    }
    return .{ .master = master, .exceptions = exceptions.items };
}

fn findException(exceptions: []const event.Event, original: i64) !?event.Event {
    var found: ?event.Event = null;
    for (exceptions) |value| {
        if (try originalStart(value) != original) continue;
        if (found != null) return error.DuplicateCalendarException;
        found = value;
    }
    return found;
}

fn findOccurrence(occurrences: []const event.Occurrence, original: i64) ?event.Occurrence {
    for (occurrences) |occurrence| if (occurrence.original == original) return occurrence;
    return null;
}

fn knownCancellation(occurrences: []const event.Occurrence, date: []const u8) bool {
    for (occurrences) |occurrence| if (occurrence.desired == null and mem.eql(u8, occurrence.date, date)) return true;
    return false;
}

fn zone(collection: local.Collection) []const u8 {
    return collection.time_zone orelse "UTC";
}

fn encodeStored(owner: local.Owner, arena: Allocator, collection: local.Collection, hash: []const u8, key: ?[]const u8) !event.Encoded {
    return event.encode(arena, owner.store.io, try writes.body(owner, arena, hash), zone(collection), key);
}

/// Graph stores a series master and exceptions with separate change keys.
/// Every observed component must still be accounted for by the original
/// body or the intended edit before any interrupted series can be resumed.
fn classify(arena: Allocator, io: Io, desired: event.Encoded, previous: ?event.Encoded, observed: Group) !Alignment {
    const current_quiet = try event.quiet(arena, observed.master);
    var complete = try event.matches(arena, io, desired.master, observed.master, true);
    const desired_master_matches = complete;
    if (!complete) {
        const quiet = current_quiet and desired.scheduled and desired.occurrences.len != 0 and try event.matches(arena, io, try event.quietMaster(arena, desired.master), observed.master, true);
        const unchanged = if (previous) |old| try event.matches(arena, io, old.master, observed.master, true) else false;
        if (!quiet and !unchanged) return .divergent;
    }
    const schedule_changed = if (previous) |old| desired_master_matches and try event.scheduleChanged(arena, io, old.master, desired.master) else false;
    for (observed.exceptions) |instance| {
        const instant = try originalStart(instance);
        const wanted = findOccurrence(desired.occurrences, instant);
        const past = if (previous) |old| findOccurrence(old.occurrences, instant) else null;
        const expected = if (wanted) |row| row.desired else null;
        const before = if (past) |row| row.desired else null;
        var core_matches = false;
        var stash_matches = false;
        if (expected) |value| {
            core_matches = try event.matchesCore(arena, io, value, instance, false);
            stash_matches = try event.matchesStash(arena, io, value, instance, false);
            if (core_matches and stash_matches) continue;
            if (current_quiet and event.sameInvitees(value, desired.master) and try event.matches(arena, io, event.withoutInvitees(value), instance, false)) {
                complete = false;
                continue;
            }
        }
        if (before) |old| {
            // An accepted master PATCH changes the per-instance stash
            // before the instance itself is patched. Compare each against
            // either known version rather than treating that as a conflict.
            const known_core = core_matches or try event.matchesCore(arena, io, old, instance, false);
            const known_stash = stash_matches or try event.matchesStash(arena, io, old, instance, false);
            if (known_core and known_stash) {
                complete = false;
                continue;
            }
        }
        return .divergent;
    }
    for (desired.occurrences) |wanted| {
        if (wanted.desired != null) {
            if (try findException(observed.exceptions, wanted.original) == null) {
                if (previous) |old| if (findOccurrence(old.occurrences, wanted.original)) |before| {
                    if (before.desired != null and !schedule_changed) return .divergent;
                };
                complete = false;
            }
        } else if (!event.cancelledOn(observed.master, wanted.date)) {
            complete = false;
        }
    }
    for (try event.cancelledDates(arena, observed.master)) |date| {
        if (knownCancellation(desired.occurrences, date)) continue;
        if (previous) |old| {
            if (knownCancellation(old.occurrences, date)) {
                complete = false;
                continue;
            }
        }
        return .divergent;
    }
    return if (complete) .complete else .partial;
}

fn resource(owner: local.Owner, arena: Allocator, observed: Group) !pim.Remote {
    // The upstream Exchange binding revision is the master's changeKey.
    // The canonical body includes every exception, whose independent
    // revisions are checked explicitly before writes.
    return .{ .handle = observed.master.id, .revision = observed.master.changeKey, .body = try event.project(arena, owner.store.io, observed.master, observed.exceptions) };
}

fn place(owner: local.Owner, arena: Allocator, collection: local.Collection, observed: Group) !pim.Change {
    const master = observed.master;
    const actual = try resource(owner, arena, observed);
    var reserved = try pim.findReservedHandle(owner, arena, collection, master.id);
    if (reserved == null) {
        if (try event.creationMarker(arena, master)) |key| reserved = try pim.findReservation(owner, arena, collection, key);
        if (reserved) |sent| try pim.rememberHandle(owner, arena, collection, sent.item, master.id);
    }
    if (reserved) |sent| {
        const desired = try encodeStored(owner, arena, collection, sent.hash, null);
        return switch (try classify(arena, owner.store.io, desired, null, observed)) {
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
        switch (try classify(arena, owner.store.io, desired, previous, observed)) {
            .complete => return pim.confirmProjected(owner, arena, collection, sent, actual, true),
            .partial => return .unchanged,
            .divergent => {},
        }
    }
    return pim.import(owner, arena, collection, actual);
}

const Mutation = union(enum) { ok, stale, absent, refused: u16 };

/// Microsoft Graph may omit an HTTP entity tag. In that case obtain and
/// compare the opaque changeKey immediately before writing, and confirm the
/// result with another read. Prefer the actual ETag when supplied.
fn conditional(arena: Allocator, client: *Client, current: event.Event, payload: ?transport.Payload) !Mutation {
    const revision = current.changeKey orelse return error.MissingGraphEventRevision;
    if (revision.len == 0) return error.MissingGraphEventRevision;
    var tag: ?[]const u8 = null;
    if (current.@"@odata.etag") |etag| {
        if (etag.len == 0) return error.MissingGraphEventRevision;
        tag = etag;
    } else {
        const fresh = (try readEvent(arena, client, current.id)) orelse return .absent;
        if (!optionalEqual(fresh.changeKey, current.changeKey)) return .stale;
        tag = fresh.@"@odata.etag";
    }
    const url = try eventAddress(arena, client, current.id);
    _ = try transport.checkedUri(arena, url);
    const headers: []const std.http.Header = if (tag) |etag| &.{.{ .name = "If-Match", .value = etag }} else &.{};
    const response = try client.transport.requestRaw(arena, if (payload == null) "DELETE" else "PATCH", url, payload, headers, transport.max_json_bytes, true, null);
    return switch (response.status) {
        200, 204 => .ok,
        409, 412 => .stale,
        404, 410 => .absent,
        400, 403, 405, 413, 415, 422 => .{ .refused = response.status },
        else => {
            try (transport.Response{ .status = response.status, .body = response.body }).expect(200);
            unreachable;
        },
    };
}

fn updateEvent(arena: Allocator, io: Io, client: *Client, current: event.Event, desired: event.Event, master: bool, finish_quiet: bool) !Mutation {
    // For a series master the stash also carries its occurrence data, even
    // when no master field changed. Always compute that master patch.
    if (!master and try event.matchesCore(arena, io, desired, current, false)) return .ok;
    const patch = try event.patch(arena, io, desired, current, master, finish_quiet);
    if (patch.count() == 0) return .ok;
    return conditional(arena, client, current, try writes.payload(arena, patch));
}

fn writeOccurrences(arena: Allocator, io: Io, client: *Client, desired: event.Encoded, observed: Group) !Mutation {
    const quiet = try event.quiet(arena, observed.master);
    for (desired.occurrences) |wanted| {
        try Io.checkCancel(io);
        if (wanted.desired == null and event.cancelledOn(observed.master, wanted.date)) continue;
        const current = (try findException(observed.exceptions, wanted.original)) orelse (try readInstance(arena, io, client, observed.master.id, wanted.original, wanted.original)) orelse {
            if (wanted.desired == null) continue;
            return .{ .refused = 422 };
        };
        if (wanted.desired) |expected| {
            // The matching invitees are inherited from the master after
            // the quiet series is fully written; do not send them another
            // invitation on its exception while the master is quiet.
            const value = if (quiet and event.sameInvitees(expected, desired.master)) event.withoutInvitees(expected) else expected;
            const result = try updateEvent(arena, io, client, current, value, false, false);
            if (result != .ok) return result;
        } else {
            const result = try conditional(arena, client, current, null);
            if (result != .ok and result != .absent) return result;
        }
    }
    return .ok;
}

fn refuse(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, reason: []const u8, report: *writes.Report) !void {
    try placements.refuse(owner, arena, collection, pending, reason);
    report.held += 1;
}

fn refuseInvalid(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, err: anyerror, report: *writes.Report) !void {
    return refuse(owner, arena, collection, pending, try std.fmt.allocPrint(arena, "Calendar content cannot be written to Microsoft Graph ({s})", .{@errorName(err)}), report);
}

fn owns(address: []const u8, collection: local.Collection, account_email: []const u8) bool {
    return std.ascii.eqlIgnoreCase(address, account_email) or std.ascii.eqlIgnoreCase(address, collection.owner_address orelse "");
}

fn canOrganize(desired: event.Encoded, collection: local.Collection, account_email: []const u8) bool {
    var has_attendees = event.hasAttendees(desired.master);
    for (desired.occurrences) |occurrence| if (occurrence.desired) |instance| {
        if (!event.hasAttendees(instance)) continue;
        has_attendees = true;
        if (event.organizerAddress(instance)) |address| if (!owns(address, collection, account_email)) return false;
    };
    if (has_attendees) if (event.organizerAddress(desired.master)) |address| return owns(address, collection, account_email);
    return true;
}

fn finish(gpa: Allocator, owner: local.Owner, arena: Allocator, client: *Client, collection: local.Collection, sent: pim.Reservation, desired: event.Encoded, previous: ?event.Encoded, id: []const u8, creating: bool, report: *writes.Report) !void {
    const observed = (try readSeries(gpa, arena, owner, client, id)) orelse {
        report.held += 1;
        return;
    };
    const state = try classify(arena, owner.store.io, desired, previous, observed);
    if (state == .partial) {
        // Graph can expose a cancelled occurrence or its latest changeKey
        // only after the write response. Leave the known operation owed.
        report.held += 1;
        return;
    }
    const change = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), state == .complete);
    if (change == .conflicted) report.held += 1 else if (creating) {
        report.created += 1;
    } else {
        report.updated += 1;
    }
}

fn mutationFailed(gpa: Allocator, owner: local.Owner, arena: Allocator, client: *Client, collection: local.Collection, pending: placements.Pending, id: []const u8, sent: pim.Reservation, outcome: Mutation, creating: bool, report: *writes.Report) !void {
    if (try readSeries(gpa, arena, owner, client, id)) |observed| {
        if (outcome == .refused) {
            if (creating or !writes.preflight(pending, observed.master.changeKey)) {
                _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), false);
            } else try writes.recordRefusal(owner, arena, collection, pending, outcome.refused);
        } else _ = try place(owner, arena, collection, observed);
    } else if (creating and !pending.deleted) {
        try pim.rejectCreate(owner, arena, collection, pending, "The acknowledged Graph event is no longer present");
    } else try placements.removed(owner, arena, collection, pending);
    report.held += 1;
}

fn finishCreate(gpa: Allocator, owner: local.Owner, arena: Allocator, client: *Client, collection: local.Collection, pending: placements.Pending, sent: pim.Reservation, desired: event.Encoded, observed: Group, report: *writes.Report) !void {
    const master = observed.master;
    const state = try classify(arena, owner.store.io, desired, null, observed);
    if (state == .divergent) {
        _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), false);
        report.held += 1;
        return;
    }
    if (pending.deleted) {
        const result = try conditional(arena, client, master, null);
        if (result == .ok or result == .absent) {
            try placements.removed(owner, arena, collection, pending);
            report.removed += 1;
        } else if (result == .refused) {
            _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), true);
            try refuse(owner, arena, collection, pending, "Graph refused deletion of the acknowledged calendar event", report);
        } else try mutationFailed(gpa, owner, arena, client, collection, pending, master.id, sent, result, true, report);
        return;
    }
    if (state == .complete) {
        _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), true);
        report.created += 1;
        return;
    }
    const changed = try writeOccurrences(arena, owner.store.io, client, desired, observed);
    if (changed != .ok) return mutationFailed(gpa, owner, arena, client, collection, pending, master.id, sent, changed, true, report);
    if (try event.quiet(arena, master)) {
        const latest = (try readSeries(gpa, arena, owner, client, master.id)) orelse {
            report.held += 1;
            return;
        };
        if (try classify(arena, owner.store.io, desired, null, latest) == .divergent) {
            _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, latest), false);
            report.held += 1;
            return;
        }
        // Do not invite until every requested cancellation is visible and
        // each moved exception has actually landed (possibly without its
        // inherited invitees).
        for (desired.occurrences) |wanted| {
            if (wanted.desired) |expected| {
                const actual = (try findException(latest.exceptions, wanted.original)) orelse {
                    report.held += 1;
                    return;
                };
                const quiet_expected = if (event.sameInvitees(expected, desired.master)) event.withoutInvitees(expected) else expected;
                if (!try event.matches(arena, owner.store.io, quiet_expected, actual, false) and !try event.matches(arena, owner.store.io, expected, actual, false)) {
                    report.held += 1;
                    return;
                }
            } else if (!event.cancelledOn(latest.master, wanted.date)) {
                report.held += 1;
                return;
            }
        }
        const invited = try updateEvent(arena, owner.store.io, client, latest.master, desired.master, true, true);
        if (invited != .ok) return mutationFailed(gpa, owner, arena, client, collection, pending, master.id, sent, invited, true, report);
    }
    try finish(gpa, owner, arena, client, collection, sent, desired, null, master.id, true, report);
}

fn createEvent(gpa: Allocator, owner: local.Owner, arena: Allocator, client: *Client, collection: local.Collection, pending: placements.Pending, account_email: []const u8, report: *writes.Report) !void {
    if (pending.refusal) |reason| {
        if (!mem.startsWith(u8, reason, "unconfirmed:") or pending.handle[0] == 1) {
            report.held += 1;
            return;
        }
        const sent = (try pim.findReservedHandle(owner, arena, collection, pending.handle)) orelse return error.BindingChanged;
        const desired = try encodeStored(owner, arena, collection, sent.hash, null);
        const observed = (try readSeries(gpa, arena, owner, client, pending.handle)) orelse {
            if (pending.deleted) {
                try placements.removed(owner, arena, collection, pending);
                report.removed += 1;
            } else {
                try pim.rejectCreate(owner, arena, collection, pending, "The acknowledged Graph event is no longer present");
                report.held += 1;
            }
            return;
        };
        return finishCreate(gpa, owner, arena, client, collection, pending, sent, desired, observed, report);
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
        return refuseInvalid(owner, arena, collection, pending, err, report);
    };
    if (desired.silent) return refuse(owner, arena, collection, pending, "Microsoft Graph cannot create a meeting with silent attendees", report);
    if (!canOrganize(desired, collection, account_email)) return refuse(owner, arena, collection, pending, "Microsoft Graph cannot create a meeting on behalf of another organizer", report);
    const master = if (desired.occurrences.len != 0 and event.hasAttendees(desired.master)) try event.quietMaster(arena, desired.master) else desired.master;
    var reservation: writes.Reserve = .{ .owner = owner, .arena = arena, .collection = collection, .pending = pending, .key = key };
    var handover: transport.Handover = .{ .context = &reservation, .mark = writes.Reserve.mark };
    const url = try client.url(arena, "/calendars/{s}/events", .{try transport.segment(arena, collection.remote_id)});
    const response = try client.requestMarked(arena, .POST, url, try writes.payload(arena, try event.writable(arena, master, true, true)), transport.max_json_bytes, &handover);
    if (writes.retryRejectedCreate(response.status)) {
        try writes.clearCreate(owner, arena, collection, pending);
        try response.expect(201);
    }
    if (writes.refused(response.status)) {
        try writes.recordRefusal(owner, arena, collection, pending, response.status);
        report.held += 1;
        return;
    }
    try response.expect(201);
    const created = try response.json(event.Event, arena);
    if (created.seriesMasterId != null) return error.InvalidGraphException;
    try pim.rememberHandle(owner, arena, collection, pending.item, created.id);
    const observed = (try readSeries(gpa, arena, owner, client, created.id)) orelse {
        report.held += 1;
        return;
    };
    try finishCreate(gpa, owner, arena, client, collection, pending, .{ .item = pending.item, .hash = hash }, desired, observed, report);
}

fn pushItem(gpa: Allocator, owner: local.Owner, arena: Allocator, client: *Client, collection: local.Collection, pending: placements.Pending, account_email: []const u8, report: *writes.Report) !void {
    if (pending.conflicted or (pending.deleted and try placements.hasPendingDestination(owner, arena, collection, pending))) {
        report.held += 1;
        return;
    }
    if (!pending.base_present) return createEvent(gpa, owner, arena, client, collection, pending, account_email, report);
    if (pending.refusal != null) {
        report.held += 1;
        return;
    }
    const observed = (try readSeries(gpa, arena, owner, client, pending.handle)) orelse {
        try placements.removed(owner, arena, collection, pending);
        if (pending.deleted) report.removed += 1 else report.held += 1;
        return;
    };
    const master = observed.master;
    const previous = if (pending.base_hash) |hash| encodeStored(owner, arena, collection, hash, null) catch |err| blk: {
        if (event.invalidLocal(err)) break :blk null;
        return err;
    } else null;
    if (pending.deleted) {
        // The master changeKey alone cannot prove that an exception did not
        // change. Require the complete last-seen body or its known projection.
        const unchanged = if (pending.base_hash) |hash| blk: {
            const actual = try resource(owner, arena, observed);
            const digest = @import("himalaya").mail.hash(actual.body);
            break :blk mem.eql(u8, hash, &digest);
        } else false;
        const equivalent = if (previous) |old| try classify(arena, owner.store.io, old, null, observed) == .complete else false;
        if (!writes.preflight(pending, master.changeKey) or (!unchanged and !equivalent)) {
            _ = try place(owner, arena, collection, observed);
            report.held += 1;
            return;
        }
        if (previous) |old| if (old.silent) return refuse(owner, arena, collection, pending, "Microsoft Graph cannot silently cancel a meeting", report);
        switch (try conditional(arena, client, master, null)) {
            .ok, .absent => {
                try placements.removed(owner, arena, collection, pending);
                report.removed += 1;
            },
            .refused => |status| {
                try writes.recordRefusal(owner, arena, collection, pending, status);
                report.held += 1;
            },
            .stale => {
                if (try readSeries(gpa, arena, owner, client, master.id)) |current| _ = try place(owner, arena, collection, current) else try placements.removed(owner, arena, collection, pending);
                report.held += 1;
            },
        }
        return;
    }
    const hash = pending.hash orelse return error.InvalidPimResource;
    const sent: pim.Reservation = .{ .item = pending.item, .hash = hash };
    const desired = encodeStored(owner, arena, collection, hash, null) catch |err| {
        if (!event.invalidLocal(err)) return err;
        return refuseInvalid(owner, arena, collection, pending, err, report);
    };
    if (desired.silent) return refuse(owner, arena, collection, pending, "Microsoft Graph cannot silently change a meeting with attendees", report);
    const state = try classify(arena, owner.store.io, desired, previous, observed);
    const unchanged = if (pending.base_hash) |base_hash| blk: {
        const actual = try resource(owner, arena, observed);
        const digest = @import("himalaya").mail.hash(actual.body);
        break :blk writes.preflight(pending, master.changeKey) and mem.eql(u8, base_hash, &digest);
    } else false;
    if (state == .divergent and !unchanged) {
        _ = try place(owner, arena, collection, observed);
        report.held += 1;
        return;
    }
    if (state == .complete) {
        _ = try pim.confirmProjected(owner, arena, collection, sent, try resource(owner, arena, observed), true);
        report.updated += 1;
        return;
    }
    const schedule_changed = if (previous) |old| try event.scheduleChanged(arena, owner.store.io, old.master, desired.master) else false;
    if (desired.master.isSeries() and !schedule_changed) {
        for (observed.exceptions) |instance| {
            if (findOccurrence(desired.occurrences, try originalStart(instance)) == null) return refuse(owner, arena, collection, pending, "Graph cannot directly reset an exception to its generated occurrence", report);
        }
        for (try event.cancelledDates(arena, master)) |date| {
            if (!knownCancellation(desired.occurrences, date)) return refuse(owner, arena, collection, pending, "Graph cannot directly restore a cancelled occurrence", report);
        }
    }
    const updated = try updateEvent(arena, owner.store.io, client, master, desired.master, true, false);
    if (updated != .ok) return mutationFailed(gpa, owner, arena, client, collection, pending, master.id, sent, updated, false, report);
    const refreshed = (try readSeries(gpa, arena, owner, client, master.id)) orelse {
        try placements.removed(owner, arena, collection, pending);
        report.held += 1;
        return;
    };
    if (try classify(arena, owner.store.io, desired, previous, refreshed) == .divergent) {
        _ = try place(owner, arena, collection, refreshed);
        report.held += 1;
        return;
    }
    const occurrences = try writeOccurrences(arena, owner.store.io, client, desired, refreshed);
    if (occurrences != .ok) return mutationFailed(gpa, owner, arena, client, collection, pending, master.id, sent, occurrences, false, report);
    try finish(gpa, owner, arena, client, collection, sent, desired, previous, master.id, false, report);
}

pub fn sync(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, account_email: []const u8) !writes.SyncReport {
    const calendars = try owner.store.policy.filter(arena, try listCalendars(gpa, arena, client));
    var result: writes.SyncReport = .{ .pull = try pullListed(gpa, arena, owner, client, calendars), .push = .{} };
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
                try pushItem(gpa, owner, item.allocator(), client, collection, pending, account_email, &result.push);
            }
        }
    }
    return result;
}
