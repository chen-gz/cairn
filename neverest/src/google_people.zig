//! Google People delta synchronization. Checkpoints and resource ids match
//! the upstream owner's bare-person handles and plain UTF-8 sync tokens.
const std = @import("std");
const google = @import("google_http.zig");
const person = @import("google_person.zig");
const local = @import("store.zig");
const pim = @import("pim_store.zig");
const placements = @import("placements.zig");
const writes = @import("pim_write.zig");
const cards = @import("vcard_write.zig");
const remote = @import("remote_http.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const base = "https://people.googleapis.com/v1/";
pub const credential = "gpeople.auth.token";
pub const source = "gpeople";
const collection: local.Collection = .{ .source = source, .remote_id = "contacts", .name = "Contacts", .kind = .contact, .role = "default" };

pub fn probe(arena: Allocator, client: *google.Client) ![]const local.Collection {
    const response = try client.get(arena, base ++ "people/me/connections?personFields=metadata&pageSize=1");
    try response.expect(200);
    _ = try response.json(Page, arena);
    return &.{collection};
}

const Row = struct {
    resourceName: []const u8,
    etag: ?[]const u8 = null,
    metadata: ?struct { deleted: ?bool = null } = null,
};
const Page = struct {
    connections: ?[]const Row = null,
    nextPageToken: ?[]const u8 = null,
    nextSyncToken: ?[]const u8 = null,
};
const Entry = struct { revision: ?[]const u8, removed: bool };
const Delta = struct {
    entries: std.StringHashMapUnmanaged(Entry),
    checkpoint: []const u8,
    full: bool,
};

fn bareId(name: []const u8) ![]const u8 {
    const id = person.bareId(name);
    if (id.len == 0 or mem.findAny(u8, id, "/\x00\r\n") != null or id[0] == 1) return error.InvalidGooglePerson;
    return id;
}

fn delta(gpa: Allocator, arena: Allocator, client: *google.Client, held: ?[]const u8) !Delta {
    var token = if (held) |bytes| if (bytes.len != 0 and std.unicode.utf8ValidateSlice(bytes)) bytes else null else null;
    var page_token: ?[]const u8 = null;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var entries: std.StringHashMapUnmanaged(Entry) = .empty;
    while (true) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var url: Io.Writer.Allocating = .init(a);
        const writer = &url.writer;
        try writer.writeAll(base ++ "people/me/connections?personFields=metadata&pageSize=1000&requestSyncToken=true");
        try google.appendQuery(writer, a, "syncToken", token);
        try google.appendQuery(writer, a, "pageToken", page_token);
        const response = try client.get(a, url.written());
        if (response.status == 410 and token != null) {
            token = null;
            page_token = null;
            followed.clearRetainingCapacity();
            entries.clearRetainingCapacity();
            continue;
        }
        try response.expect(200);
        const page = try response.json(Page, a);
        for (page.connections orelse &.{}) |row| {
            const id = try bareId(row.resourceName);
            const entry = try entries.getOrPut(arena, id);
            if (!entry.found_existing) entry.key_ptr.* = try arena.dupe(u8, id);
            entry.value_ptr.* = .{
                .revision = if (row.etag) |etag| try arena.dupe(u8, etag) else null,
                .removed = if (row.metadata) |metadata| metadata.deleted orelse false else false,
            };
        }
        if (page.nextPageToken) |next| {
            if (next.len == 0 or page.nextSyncToken != null) return error.InvalidGoogleResponse;
            page_token = try arena.dupe(u8, next);
            if ((try followed.getOrPut(arena, page_token.?)).found_existing) return error.GooglePagingLoop;
            continue;
        }
        const checkpoint = page.nextSyncToken orelse return error.InvalidGoogleResponse;
        if (checkpoint.len == 0) return error.InvalidGoogleResponse;
        return .{ .entries = entries, .checkpoint = try arena.dupe(u8, checkpoint), .full = token == null };
    }
}

const BatchResponse = struct {
    responses: ?[]const struct {
        requestedResourceName: ?[]const u8 = null,
        person: ?person.Person = null,
        httpStatusCode: ?u16 = null,
        status: ?struct { code: ?u16 = null } = null,
    } = null,
};

fn confirm(owner: local.Owner, arena: Allocator, reservation: pim.Reservation, contact: person.Person) !pim.Change {
    const desired = try person.encode(arena, try writes.body(owner, arena, reservation.hash), null);
    const expected = try person.project(arena, desired);
    const observed = try person.project(arena, contact);
    return pim.confirmProjected(owner, arena, collection, reservation, .{ .handle = try bareId(contact.resourceName), .revision = contact.etag, .body = observed }, try cards.equivalent(arena, expected, observed));
}

fn place(owner: local.Owner, arena: Allocator, id: []const u8, contact: person.Person, report: *pim.Report) !void {
    if (!mem.eql(u8, try bareId(contact.resourceName), id)) return error.InvalidGooglePerson;
    if (try pim.findReservedHandle(owner, arena, collection, id)) |sent| {
        report.note(try confirm(owner, arena, sent, contact));
        return;
    }
    if (try person.marker(arena, contact)) |key| if (try pim.findReservation(owner, arena, collection, key)) |sent| {
        report.note(try confirm(owner, arena, sent, contact));
        return;
    };
    const observed = try person.project(arena, contact);
    const resource: pim.Remote = .{ .handle = id, .revision = contact.etag, .body = observed };
    if (try pim.findPendingEdit(owner, arena, collection, id)) |sent| {
        const desired = person.encode(arena, try writes.body(owner, arena, sent.hash), null) catch |err| switch (err) {
            error.InvalidPimDocument, error.InvalidPimLine => null,
            else => return err,
        };
        if (desired) |encoded| {
            if (try cards.equivalent(arena, try person.project(arena, encoded), observed)) {
                report.note(try pim.confirmProjected(owner, arena, collection, sent, resource, true));
                return;
            }
        }
    }
    report.note(try pim.import(owner, arena, collection, resource));
}

fn single(gpa: Allocator, owner: local.Owner, client: *google.Client, id: []const u8, entry: *Entry, report: *pim.Report) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const url = try std.fmt.allocPrint(a, base ++ "people/{s}?personFields={s}", .{ try google.value(a, id), person.fields });
    const response = try client.get(a, url);
    if (response.status == 404 or response.status == 410) {
        entry.removed = true;
        return;
    }
    try response.expect(200);
    try place(owner, a, id, try response.json(person.Person, a), report);
}

fn batch(gpa: Allocator, owner: local.Owner, client: *google.Client, ids: []const []const u8, entries: *std.StringHashMapUnmanaged(Entry), report: *pim.Report) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var url: Io.Writer.Allocating = .init(a);
    try url.writer.writeAll(base ++ "people:batchGet?personFields=" ++ person.fields);
    var requested: std.StringHashMapUnmanaged(bool) = .empty;
    for (ids) |id| {
        try requested.put(a, id, false);
        try google.appendQuery(&url.writer, a, "resourceNames", try std.fmt.allocPrint(a, "people/{s}", .{id}));
    }
    // A single contact can carry a large body, and proxies impose different
    // URI length limits. Retry individual reads if a batch is too large.
    if (url.written().len <= 48 * 1024) {
        const response = client.get(a, url.written()) catch |err| switch (err) {
            error.StreamTooLong => null,
            else => return err,
        };
        if (response) |result| {
            if (result.status != 413 and result.status != 414) {
                try result.expect(200);
                const body = try result.json(BatchResponse, a);
                for (body.responses orelse &.{}) |row| {
                    const id = try bareId(row.requestedResourceName orelse return error.InvalidGoogleResponse);
                    const done = requested.getPtr(id) orelse return error.InvalidGoogleResponse;
                    if (done.*) return error.InvalidGoogleResponse;
                    if (row.person) |contact| {
                        try place(owner, a, id, contact, report);
                        done.* = true;
                    } else if (row.httpStatusCode == 404 or row.httpStatusCode == 410) {
                        entries.getPtr(id).?.removed = true;
                        done.* = true;
                    }
                }
            }
        }
    }
    for (ids) |id| {
        try Io.checkCancel(owner.store.io);
        if (!requested.get(id).?) try single(gpa, owner, client, id, entries.getPtr(id).?, report);
    }
}

pub fn pull(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *google.Client) !pim.Report {
    if (!owner.store.permits(collection, .read)) return .{};
    try owner.declare(arena, &.{collection});
    var result = try delta(gpa, arena, client, try owner.sourceCheckpoint(arena, collection));
    var pending: std.ArrayList([]const u8) = .empty;
    var report: pim.Report = .{};
    var iterator = result.entries.iterator();
    while (iterator.next()) |row| {
        try Io.checkCancel(owner.store.io);
        if (row.value_ptr.removed) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        if (try pim.needsBody(owner, scratch.allocator(), collection, row.key_ptr.*, row.value_ptr.revision)) {
            try pending.append(arena, row.key_ptr.*);
        } else report.unchanged += 1;
    }
    var start: usize = 0;
    while (start < pending.items.len) {
        const end = @min(start + 200, pending.items.len);
        try batch(gpa, owner, client, pending.items[start..end], &result.entries, &report);
        start = end;
    }
    var handles: std.ArrayList([]const u8) = .empty;
    const full = result.full and !owner.store.policy.rules(collection.source).capped;
    iterator = result.entries.iterator();
    while (iterator.next()) |row| {
        if (row.value_ptr.removed != full) try handles.append(arena, row.key_ptr.*);
    }
    report.removed = try owner.completeDelta(arena, collection, handles.items, full, result.checkpoint);
    return report;
}

const write_fields = "metadata," ++ person.fields;

const Current = struct { contact: person.Person, raw: std.json.ObjectMap };

fn getContact(arena: Allocator, client: *google.Client, id: []const u8) !?Current {
    const url = try std.fmt.allocPrint(arena, base ++ "people/{s}?personFields=" ++ write_fields, .{try google.value(arena, id)});
    const response = try client.get(arena, url);
    if (writes.absent(response.status)) return null;
    try response.expect(200);
    const contact = try response.json(person.Person, arena);
    if (!mem.eql(u8, try bareId(contact.resourceName), id)) return error.InvalidGooglePerson;
    return .{ .contact = contact, .raw = (try response.json(std.json.Value, arena)).object };
}

fn contactEntry(entry: std.json.ObjectMap) bool {
    const metadata = entry.get("metadata") orelse return true;
    if (metadata != .object) return false;
    const origin = metadata.object.get("source") orelse return true;
    if (origin != .object) return false;
    const kind = origin.object.get("type") orelse return true;
    return kind == .string and mem.eql(u8, kind.string, "CONTACT");
}

fn preserveHidden(arena: Allocator, patch: *std.json.ObjectMap, current: std.json.ObjectMap) !void {
    const Field = struct { name: []const u8, first_only: bool = false, keys: []const []const u8 };
    for ([_]Field{
        .{ .name = "organizations", .first_only = true, .keys = &.{ "name", "department", "title", "type", "startDate", "endDate", "current", "location", "jobDescription", "symbol", "domain", "phoneticName", "costCenter", "fullTimeEquivalentMillipercent" } },
        .{ .name = "occupations", .first_only = true, .keys = &.{"value"} },
        .{ .name = "relations", .keys = &.{ "person", "type" } },
    }) |field| {
        const desired = patch.getPtr(field.name) orelse continue;
        const existing = current.get(field.name) orelse continue;
        if (desired.* != .array or existing != .array) return error.InvalidGoogleResponse;
        for (existing.array.items, 0..) |entry, index| {
            if (entry != .object or !contactEntry(entry.object)) continue;
            if (field.first_only) {
                if (index == 0) continue;
            } else {
                const kind = entry.object.get("type") orelse continue;
                if (kind != .string or mem.eql(u8, kind.string, "spouse") or mem.eql(u8, kind.string, "child")) continue;
            }
            var copy: std.json.ObjectMap = .{};
            for (field.keys) |name| if (entry.object.get(name)) |value| try copy.put(arena, name, value);
            try desired.array.append(.{ .object = copy });
        }
    }
}

/// Google replaces each field in its mask wholesale. Preserve writable
/// facets outside the vCard projection on entries we can match uniquely,
/// and preserve clientData owned by other applications.
fn mergeUnprojected(arena: Allocator, patch: *std.json.ObjectMap, current: std.json.ObjectMap) !void {
    const Facets = struct { field: []const u8, identity: ?[]const u8, extra: []const []const u8, first_only: bool = false };
    for ([_]Facets{
        .{ .field = "emailAddresses", .identity = "value", .extra = &.{ "displayName", "type" } },
        .{ .field = "phoneNumbers", .identity = "value", .extra = &.{"type"} },
        .{ .field = "nicknames", .identity = "value", .extra = &.{"type"} },
        .{ .field = "urls", .identity = "value", .extra = &.{"type"} },
        .{ .field = "imClients", .identity = "username", .extra = &.{"type"} },
        .{ .field = "names", .identity = null, .first_only = true, .extra = &.{ "phoneticFamilyName", "phoneticGivenName", "phoneticMiddleName", "phoneticHonorificPrefix", "phoneticHonorificSuffix", "phoneticFullName" } },
        .{ .field = "organizations", .identity = null, .first_only = true, .extra = &.{ "type", "startDate", "endDate", "current", "location", "jobDescription", "symbol", "domain", "phoneticName", "costCenter", "fullTimeEquivalentMillipercent" } },
        .{ .field = "addresses", .identity = "streetAddress", .extra = &.{ "type", "countryCode" } },
    }) |facets| {
        const field = patch.getPtr(facets.field) orelse continue;
        const old = current.get(facets.field) orelse continue;
        if (field.* != .array or old != .array) continue;
        for (field.array.items) |*entry| {
            if (entry.* != .object) continue;
            var matching: ?std.json.ObjectMap = null;
            for (old.array.items, 0..) |previous, index| {
                if (facets.first_only and index != 0) break;
                if (previous != .object or !contactEntry(previous.object)) continue;
                if (facets.identity) |name| {
                    const proposed = entry.object.get(name) orelse continue;
                    const original = previous.object.get(name) orelse continue;
                    if (!try writes.equalJson(arena, proposed, original)) continue;
                }
                if (matching != null) {
                    matching = null;
                    break;
                }
                matching = previous.object;
            }
            const old_entry = matching orelse continue;
            for (facets.extra) |name| if (!entry.object.contains(name)) {
                if (old_entry.get(name)) |value| {
                    if (mem.eql(u8, name, "type") and value == .string and (mem.eql(u8, value.string, "home") or mem.eql(u8, value.string, "work") or mem.eql(u8, value.string, "mobile"))) continue;
                    try entry.object.put(arena, name, value);
                }
            };
        }
    }
    if (patch.getPtr("clientData")) |field| {
        if (current.get("clientData")) |existing| {
            if (field.* != .array or existing != .array) return error.InvalidGoogleResponse;
            for (existing.array.items) |entry| {
                if (entry != .object) return error.InvalidGoogleResponse;
                const key = entry.object.get("key") orelse continue;
                if (key != .string or mem.eql(u8, key.string, person.stash_key)) continue;
                const value = entry.object.get("value") orelse continue;
                var other: std.json.ObjectMap = .{};
                try other.put(arena, "key", key);
                try other.put(arena, "value", value);
                try field.array.append(.{ .object = other });
            }
        }
    }
    try preserveHidden(arena, patch, current);
}

fn contactMetadata(arena: Allocator, current: std.json.ObjectMap) !std.json.Value {
    const metadata = current.get("metadata") orelse return error.MissingGoogleContactSource;
    if (metadata != .object) return error.MissingGoogleContactSource;
    const sources = metadata.object.get("sources") orelse return error.MissingGoogleContactSource;
    if (sources != .array) return error.MissingGoogleContactSource;
    var writable: std.json.Array = .init(arena);
    for (sources.array.items) |entry| {
        if (entry != .object) continue;
        const kind = entry.object.get("type") orelse continue;
        if (kind != .string or !mem.eql(u8, kind.string, "CONTACT")) continue;
        const id = entry.object.get("id") orelse continue;
        const etag = entry.object.get("etag") orelse continue;
        if (id != .string or etag != .string or etag.string.len == 0) continue;
        var object: std.json.ObjectMap = .{};
        try object.put(arena, "type", kind);
        try object.put(arena, "id", id);
        try object.put(arena, "etag", etag);
        try writable.append(.{ .object = object });
    }
    if (writable.items.len == 0) return error.MissingGoogleContactSource;
    var result: std.json.ObjectMap = .{};
    try result.put(arena, "sources", .{ .array = writable });
    return .{ .object = result };
}

pub fn sync(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *google.Client) !writes.SyncReport {
    if (!owner.store.permits(collection, .read)) return .{ .pull = .{}, .push = .{} };
    var result: writes.SyncReport = .{ .pull = try pull(gpa, arena, owner, client), .push = .{} };
    if (owner.store.permits(collection, .create)) try placements.stageLacking(owner, arena, collection);
    for (try placements.pending(owner, arena, collection)) |pending| {
        if (!placements.permitsPimWrite(owner, collection, pending)) {
            result.push.held += 1;
            continue;
        }
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        try pushItem(owner, scratch.allocator(), client, pending, &result.push);
    }
    return result;
}

fn pushItem(owner: local.Owner, arena: Allocator, client: *google.Client, pending: placements.Pending, report: *writes.Report) !void {
    try Io.checkCancel(owner.store.io);
    if (pending.conflicted or pending.refusal != null or (pending.deleted and try placements.hasPendingDestination(owner, arena, collection, pending))) {
        report.held += 1;
        return;
    }
    if (!pending.base_present) {
        if (pending.deleted) {
            try placements.removed(owner, arena, collection, pending);
            report.removed += 1;
            return;
        }
        const hash = pending.hash orelse return error.InvalidPimResource;
        const key = try writes.key(arena, owner);
        const desired = try person.encode(arena, try writes.body(owner, arena, hash), key);
        var reservation: writes.Reserve = .{ .owner = owner, .arena = arena, .collection = collection, .pending = pending, .key = key };
        var handover: remote.Handover = .{ .context = &reservation, .mark = writes.Reserve.mark };
        const response = try client.requestMarked(arena, .POST, base ++ "people:createContact?personFields=" ++ write_fields, try writes.payload(arena, try person.json(arena, desired)), remote.max_json_bytes, &handover);
        if (writes.retryRejectedCreate(response.status)) {
            try writes.clearCreate(owner, arena, collection, pending);
            try response.expect(200);
        }
        if (writes.refused(response.status)) {
            try writes.recordRefusal(owner, arena, collection, pending, response.status);
            report.held += 1;
            return;
        }
        try response.expect(200);
        const created = try response.json(person.Person, arena);
        try pim.rememberHandle(owner, arena, collection, pending.item, try bareId(created.resourceName));
        if (try confirm(owner, arena, .{ .item = pending.item, .hash = hash }, created) == .conflicted) report.held += 1 else report.created += 1;
        return;
    }
    const current = (try getContact(arena, client, pending.handle)) orelse {
        try placements.removed(owner, arena, collection, pending);
        if (pending.deleted) report.removed += 1 else report.held += 1;
        return;
    };
    if (!writes.preflight(pending, current.contact.etag)) {
        var pulled: pim.Report = .{};
        try place(owner, arena, pending.handle, current.contact, &pulled);
        report.held += 1;
        return;
    }
    const encoded_id = try google.value(arena, pending.handle);
    var url = try std.fmt.allocPrint(arena, base ++ "people/{s}:deleteContact", .{encoded_id});
    var payload: ?remote.Payload = null;
    if (!pending.deleted) {
        const hash = pending.hash orelse return error.InvalidPimResource;
        const key = try person.marker(arena, current.contact);
        const desired = try person.encode(arena, try writes.body(owner, arena, hash), key);
        const previous = try person.encode(arena, try person.project(arena, current.contact), key);
        var patch = try writes.changed(arena, try person.json(arena, desired), try person.json(arena, previous));
        if (patch.count() == 0) {
            if (try confirm(owner, arena, .{ .item = pending.item, .hash = hash }, current.contact) == .conflicted) report.held += 1 else report.updated += 1;
            return;
        }
        try mergeUnprojected(arena, &patch, current.raw);
        const mask = try mem.join(arena, ",", patch.keys());
        try patch.put(arena, "resourceName", .{ .string = current.contact.resourceName });
        try patch.put(arena, "etag", .{ .string = current.contact.etag.? });
        try patch.put(arena, "metadata", try contactMetadata(arena, current.raw));
        url = try std.fmt.allocPrint(arena, base ++ "people/{s}:updateContact?updatePersonFields={s}&personFields=" ++ write_fields, .{ encoded_id, try google.value(arena, mask) });
        payload = try writes.payload(arena, patch);
    }
    const response = try client.request(arena, if (pending.deleted) .DELETE else .PATCH, url, payload, remote.max_json_bytes);
    if (writes.absent(response.status)) {
        try placements.removed(owner, arena, collection, pending);
        if (pending.deleted) report.removed += 1 else report.held += 1;
    } else if (response.status == 409 or response.status == 412 or response.status == 400) {
        if (try getContact(arena, client, pending.handle)) |stored| {
            if (writes.preflight(pending, stored.contact.etag) and response.status == 400) {
                try writes.recordRefusal(owner, arena, collection, pending, response.status);
            } else {
                var pulled: pim.Report = .{};
                try place(owner, arena, pending.handle, stored.contact, &pulled);
            }
        } else try placements.removed(owner, arena, collection, pending);
        report.held += 1;
    } else if (writes.refused(response.status)) {
        try writes.recordRefusal(owner, arena, collection, pending, response.status);
        report.held += 1;
    } else if (pending.deleted) {
        if (response.status != 204) try response.expect(200);
        try placements.removed(owner, arena, collection, pending);
        report.removed += 1;
    } else {
        try response.expect(200);
        const updated = try response.json(person.Person, arena);
        if (!mem.eql(u8, try bareId(updated.resourceName), pending.handle)) return error.InvalidGoogleResponse;
        if (try confirm(owner, arena, .{ .item = pending.item, .hash = pending.hash.? }, updated) == .conflicted) report.held += 1 else report.updated += 1;
    }
}

test "People masked writes preserve hidden contact facets and use only contact source revisions" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const raw =
        \\{"organizations":[{"name":"First","department":"Old","costCenter":"internal"},{"name":"Hidden","title":"Other"},{"name":"Profile","metadata":{"source":{"type":"PROFILE"}}}],"relations":[{"person":"Child","type":"child"},{"person":"Manager","type":"manager"}],"clientData":[{"key":"cardamum.vcard","value":"old"},{"key":"another-app","value":"keep"}],"metadata":{"sources":[{"type":"PROFILE","id":"p","etag":"profile"},{"type":"CONTACT","id":"c","etag":"contact","updateTime":"ignored"}]}}
    ;
    const current = (try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})).object;
    var patch = (try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"organizations":[{"name":"First","department":"New"}],"relations":[],"clientData":[{"key":"cardamum.vcard","value":"new"}]}
    , .{})).object;
    try mergeUnprojected(arena, &patch, current);
    const organizations = patch.get("organizations").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), organizations.len);
    try std.testing.expectEqualStrings("internal", organizations[0].object.get("costCenter").?.string);
    try std.testing.expectEqualStrings("Hidden", organizations[1].object.get("name").?.string);
    const relations = patch.get("relations").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), relations.len);
    try std.testing.expectEqualStrings("Manager", relations[0].object.get("person").?.string);
    try std.testing.expectEqual(@as(usize, 2), patch.get("clientData").?.array.items.len);
    const metadata = try contactMetadata(arena, current);
    const sources = metadata.object.get("sources").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), sources.len);
    try std.testing.expectEqualStrings("contact", sources[0].object.get("etag").?.string);
    try std.testing.expect(!sources[0].object.contains("updateTime"));
}
