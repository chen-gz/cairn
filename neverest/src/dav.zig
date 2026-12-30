//! CardDAV and CalDAV synchronization. Resources remain vCard or
//! iCalendar bytes, with upstream-compatible href keys, ETags and tokens.
const std = @import("std");
const http = @import("remote_http.zig");
const dav = @import("dav_client.zig");
const urls = @import("dav_url.zig");
const xml = @import("dav_xml.zig");
const local = @import("store.zig");
const pim = @import("pim_store.zig");
const placements = @import("placements.zig");
const himalaya = @import("himalaya");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const Kind = dav.Kind;
pub const Client = dav.Client;
pub const configured = dav.configured;

pub const Collection = struct {
    collection: local.Collection,
    url: []const u8,
    token: ?[]const u8,
    supports_sync: bool,
};

fn successful(code: u16) bool {
    return code >= 200 and code < 300;
}

fn etag(raw: ?[]const u8) ?[]const u8 {
    const value = raw orelse return null;
    if (value.len == 0) return null;
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') return value[1 .. value.len - 1];
    return value;
}

fn propertyText(doc: xml.Document, response: usize, ns: []const u8, name: []const u8) !?[]const u8 {
    const index = (try doc.property(response, ns, name)) orelse return null;
    return doc.nodes[index].trimmed();
}

fn supportsSync(doc: xml.Document, node: ?usize) bool {
    const supported = node orelse return true;
    var child = doc.nodes[supported].first;
    while (child) |index| : (child = doc.nodes[index].next) {
        if (!doc.nodes[index].is(xml.dav, "supported-report")) continue;
        const report = doc.child(index, xml.dav, "report") orelse continue;
        if (doc.child(report, xml.dav, "sync-collection") != null) return true;
    }
    return false;
}

/// A complete collection discovery verifies membership before any missing
/// collection can be retired. The actual href is retained for requests.
pub fn listCollections(arena: Allocator, client: *Client) ![]const Collection {
    const home = try client.discover();
    const reply = try client.props(arena, home, "1", "<D:displayname/><D:resourcetype/><D:sync-token/><D:supported-report-set/>");
    try reply.response.expect(207);
    const home_url = try urls.asDirectory(arena, reply.url);
    const doc = try dav.multistatus(arena, reply.response.body);
    var collections: std.ArrayList(Collection) = .empty;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var child = doc.nodes[0].first;
    while (child) |index| : (child = doc.nodes[index].next) {
        if (!doc.nodes[index].is(xml.dav, "response")) continue;
        const href = doc.childText(index, xml.dav, "href") orelse return error.InvalidDavMultistatus;
        const resolved = try urls.resolve(arena, home_url, href);
        if (try urls.samePath(arena, try urls.path(resolved), try urls.path(home_url))) continue;
        if (try doc.status(index)) |status| {
            if (!successful(status)) return error.IncompleteDavCollectionListing;
        }
        const resource = (try doc.property(index, xml.dav, "resourcetype")) orelse return error.IncompleteDavCollectionListing;
        if (doc.child(resource, client.kind.namespace(), client.kind.resourceType()) == null) continue;
        try client.permits(arena, resolved);
        const id = try urls.collectionId(arena, home_url, href, resolved);
        if ((try ids.getOrPut(arena, id)).found_existing) return error.DavCollectionIdentityCollision;
        const display = (try propertyText(doc, index, xml.dav, "displayname")) orelse "";
        const token = try propertyText(doc, index, xml.dav, "sync-token");
        try collections.append(arena, .{
            .collection = .{ .source = client.kind.source(), .remote_id = id, .name = if (display.len != 0) display else id, .kind = client.kind.media() },
            .url = try urls.asDirectory(arena, resolved),
            .token = token,
            .supports_sync = supportsSync(doc, try doc.property(index, xml.dav, "supported-report-set")),
        });
    }
    return collections.toOwnedSlice(arena);
}

const Entry = struct { url: []const u8, revision: ?[]const u8, removed: bool };
const Entries = std.StringHashMapUnmanaged(Entry);
const Delta = struct { entries: Entries = .empty, checkpoint: []const u8 = "", full: bool };
const Round = struct { token: ?[]const u8, truncated: bool };

fn parseRound(arena: Allocator, client: *Client, reply: dav.Reply, entries: *Entries) !Round {
    const doc = try dav.multistatus(arena, reply.response.body);
    const effective = try urls.asDirectory(arena, reply.url);
    var truncated = false;
    var child = doc.nodes[0].first;
    while (child) |index| : (child = doc.nodes[index].next) {
        if (!doc.nodes[index].is(xml.dav, "response")) continue;
        const href = doc.childText(index, xml.dav, "href") orelse return error.InvalidDavMultistatus;
        const resolved = try urls.resolve(arena, effective, href);
        const status = try doc.status(index);
        if (status == 507) {
            truncated = true;
            continue;
        }
        if (try urls.samePath(arena, try urls.path(resolved), try urls.path(effective))) {
            if (status) |code| if (!successful(code)) return error.IncompleteDavMembership;
            continue;
        }
        // Some servers include sibling collection tombstones in a REPORT.
        // A last-segment key is safe only within this collection's path.
        if (!try urls.memberOf(arena, effective, resolved)) continue;
        try client.permits(arena, resolved);
        const removed = status == 404 or status == 410;
        if (!removed) {
            if (status) |code| {
                if (!successful(code)) return error.IncompleteDavMembership;
            } else if (doc.child(index, xml.dav, "propstat") == null) return error.InvalidDavMultistatus;
            if (try doc.property(index, xml.dav, "resourcetype")) |resource| {
                if (doc.child(resource, xml.dav, "collection") != null) continue;
            }
        }
        const id = try urls.memberId(arena, href);
        const revision = etag(try propertyText(doc, index, xml.dav, "getetag"));
        try entries.put(arena, id, .{ .url = resolved, .revision = revision, .removed = removed });
    }
    return .{ .token = doc.childText(0, xml.dav, "sync-token"), .truncated = truncated };
}

fn fallbackListing(arena: Allocator, client: *Client, collection: Collection) !Delta {
    const reply = try client.props(arena, collection.url, "1", "<D:getetag/><D:resourcetype/>");
    try reply.response.expect(207);
    var delta: Delta = .{ .full = true };
    const round = try parseRound(arena, client, reply, &delta.entries);
    if (round.truncated) return error.IncompleteDavMembership;
    return delta;
}

fn rejectedToken(response: http.Response, arena: Allocator) bool {
    if (response.status == 409 or response.status == 410) return true;
    if (response.status != 403) return false;
    const doc = xml.parse(arena, response.body) catch return false;
    return doc.contains(xml.dav, "valid-sync-token");
}

fn unsupportedReport(response: http.Response, arena: Allocator) bool {
    if (response.status == 405 or response.status == 501) return true;
    if (response.status != 403) return false;
    const doc = xml.parse(arena, response.body) catch return false;
    return doc.contains(xml.dav, "supported-report");
}

fn enumerate(arena: Allocator, client: *Client, collection: Collection, checkpoint: ?[]const u8) !Delta {
    if (!collection.supports_sync) return fallbackListing(arena, client, collection);
    var token = if (checkpoint) |held| if (held.len > 0 and std.unicode.utf8ValidateSlice(held)) held else null else null;
    var delta: Delta = .{ .full = token == null };
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var restarted = false;
    var rounds: usize = 0;
    while (rounds < 32) : (rounds += 1) {
        try Io.checkCancel(client.io);
        const token_element = if (token) |value|
            try std.fmt.allocPrint(arena, "<D:sync-token>{s}</D:sync-token>", .{try xml.escape(arena, value)})
        else
            "<D:sync-token/>";
        const body = try std.fmt.allocPrint(arena, dav.declaration ++ "<D:sync-collection " ++ dav.namespaces ++ ">{s}<D:sync-level>1</D:sync-level><D:prop><D:getetag/></D:prop></D:sync-collection>", .{token_element});
        const reply = try client.report(arena, collection.url, body);
        if (unsupportedReport(reply.response, arena)) return fallbackListing(arena, client, collection);
        if (token != null and !restarted and rejectedToken(reply.response, arena)) {
            delta = .{ .full = true };
            token = null;
            restarted = true;
            rounds = 0;
            followed.clearRetainingCapacity();
            continue;
        }
        try reply.response.expect(207);
        const round = try parseRound(arena, client, reply, &delta.entries);
        const next = round.token orelse return error.InvalidDavSyncToken;
        if (next.len == 0) return error.InvalidDavSyncToken;
        if (!round.truncated) {
            delta.checkpoint = next;
            return delta;
        }
        if (token != null and mem.eql(u8, token.?, next)) return error.DavPagingLoop;
        if ((try followed.getOrPut(arena, next)).found_existing) return error.DavPagingLoop;
        token = next;
    }
    return error.IncompleteDavMembership;
}

fn writeBody(owner: local.Owner, arena: Allocator, collection: Collection, id: []const u8, revision: ?[]const u8, body: []const u8, report: *pim.Report) !void {
    report.note(try pim.import(owner, arena, collection.collection, .{ .handle = id, .revision = revision, .body = body }));
}

fn single(gpa: Allocator, owner: local.Owner, client: *Client, collection: Collection, id: []const u8, entry: *Entry, report: *pim.Report) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const reply = try client.get(a, entry.url);
    if (reply.response.status == 404 or reply.response.status == 410) {
        entry.removed = true;
        return;
    }
    try reply.response.expect(200);
    try writeBody(owner, a, collection, id, etag(reply.response.header("etag")), reply.response.body, report);
}

fn requestedId(arena: Allocator, entries: *const Entries, requested: *const std.StringHashMapUnmanaged(bool), href: []const u8, resolved: []const u8) !?[]const u8 {
    const id = try urls.memberId(arena, href);
    if (requested.contains(id)) return id;
    // Handle servers spelling the same ordinary path differently in the
    // multiget response, while retaining the original listing handle.
    var keys = requested.keyIterator();
    while (keys.next()) |candidate| {
        const entry = entries.get(candidate.*).?;
        if (try urls.samePath(arena, try urls.path(entry.url), try urls.path(resolved))) return candidate.*;
    }
    return null;
}

fn batch(gpa: Allocator, owner: local.Owner, client: *Client, collection: Collection, entries: *Entries, ids: []const []const u8, report: *pim.Report) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var requested: std.StringHashMapUnmanaged(bool) = .empty;
    var body: Io.Writer.Allocating = .init(a);
    const prefix = if (client.kind == .card) "A" else "C";
    const report_name = client.kind.multiget();
    try body.writer.print(dav.declaration ++ "<{s}:{s} " ++ dav.namespaces ++ "><D:prop><D:getetag/><{s}:{s}/></D:prop>", .{ prefix, report_name, prefix, client.kind.dataProperty() });
    for (ids) |id| {
        try requested.put(a, id, false);
        try body.writer.print("<D:href>{s}</D:href>", .{try xml.escape(a, try urls.requestPath(entries.get(id).?.url))});
    }
    try body.writer.print("</{s}:{s}>", .{ prefix, report_name });
    const reply: ?dav.Reply = client.report(a, collection.url, body.written()) catch |err| switch (err) {
        error.StreamTooLong => null,
        else => return err,
    };
    if (reply) |response| {
        if (response.response.status == 207) {
            const doc = try dav.multistatus(a, response.response.body);
            const effective = try urls.asDirectory(a, response.url);
            var child = doc.nodes[0].first;
            while (child) |index| : (child = doc.nodes[index].next) {
                if (!doc.nodes[index].is(xml.dav, "response")) continue;
                const href = doc.childText(index, xml.dav, "href") orelse return error.InvalidDavMultistatus;
                const resolved = try urls.resolve(a, effective, href);
                if (!try urls.memberOf(a, effective, resolved)) continue;
                try client.permits(a, resolved);
                const id = (try requestedId(a, entries, &requested, href, resolved)) orelse continue;
                const done = requested.getPtr(id).?;
                if (done.*) return error.DuplicateDavMember;
                const status = try doc.status(index);
                if (status == 404 or status == 410) {
                    entries.getPtr(id).?.removed = true;
                    done.* = true;
                    continue;
                }
                if (status) |code| if (!successful(code)) continue;
                const data = (try doc.property(index, client.kind.namespace(), client.kind.dataProperty())) orelse continue;
                const bytes = doc.nodes[data].value();
                if (bytes.len == 0 or doc.nodes[data].first != null) continue;
                try writeBody(owner, a, collection, id, etag(try propertyText(doc, index, xml.dav, "getetag")), bytes, report);
                done.* = true;
            }
        } else if (response.response.status != 400 and response.response.status != 413 and response.response.status != 414 and response.response.status != 507 and !unsupportedReport(response.response, a)) {
            try response.response.expect(207);
        }
    }
    // A server may omit, refuse, or be unable to bundle one resource. Fetch
    // each unanswered member separately before committing the delta token.
    for (ids) |id| {
        try Io.checkCancel(owner.store.io);
        if (!requested.get(id).?) try single(gpa, owner, client, collection, id, entries.getPtr(id).?, report);
    }
}

fn pullCollection(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, collection: Collection) !pim.Report {
    const checkpoint = try owner.sourceCheckpoint(arena, collection.collection);
    if (checkpoint) |held| {
        if (held.len != 0 and collection.token != null and mem.eql(u8, held, collection.token.?)) return .{};
    }
    var delta = try enumerate(arena, client, collection, checkpoint);
    var pending: std.ArrayList([]const u8) = .empty;
    var report: pim.Report = .{};
    var iterator = delta.entries.iterator();
    while (iterator.next()) |row| {
        try Io.checkCancel(owner.store.io);
        if (row.value_ptr.removed) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        if (try pim.needsBody(owner, scratch.allocator(), collection.collection, row.key_ptr.*, row.value_ptr.revision)) {
            try pending.append(arena, row.key_ptr.*);
        } else report.unchanged += 1;
    }
    var start: usize = 0;
    while (start < pending.items.len) {
        const end = @min(start + 64, pending.items.len);
        try batch(gpa, owner, client, collection, &delta.entries, pending.items[start..end], &report);
        start = end;
    }
    var handles: std.ArrayList([]const u8) = .empty;
    const full = delta.full and !owner.store.policy.rules(collection.collection.source).capped;
    iterator = delta.entries.iterator();
    while (iterator.next()) |row| {
        if (row.value_ptr.removed != full) try handles.append(arena, row.key_ptr.*);
    }
    report.removed = try owner.completeDelta(arena, collection.collection, handles.items, full, delta.checkpoint);
    return report;
}

fn pullListed(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, listed: []const Collection) !pim.Report {
    const collections = try arena.alloc(local.Collection, listed.len);
    for (listed, collections) |entry, *collection| collection.* = entry.collection;
    try owner.declare(arena, collections);
    var report: pim.Report = .{};
    for (listed) |collection| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.merge(try pullCollection(gpa, scratch.allocator(), owner, client, collection));
    }
    const retired = try owner.retireCollections(arena, client.kind.source(), client.kind.media(), collections);
    report.collections_removed = retired.removed;
    report.collections_held = retired.held;
    return report;
}

pub fn pull(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client) !pim.Report {
    return pullListed(gpa, arena, owner, client, try owner.store.policy.filter(arena, try listCollections(arena, client)));
}

pub const PushReport = struct {
    created: usize = 0,
    updated: usize = 0,
    removed: usize = 0,
    held: usize = 0,
};

pub const SyncReport = struct { pull: pim.Report, push: PushReport };

pub fn sync(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client) !SyncReport {
    const listed = try owner.store.policy.filter(arena, try listCollections(arena, client));
    var report: SyncReport = .{ .pull = try pullListed(gpa, arena, owner, client, listed), .push = .{} };
    // Land all destinations before attempting source removals.
    for ([_]bool{ false, true }) |deleting| {
        for (listed) |collection| {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (!deleting and owner.store.permits(collection.collection, .create)) try placements.stageLacking(owner, a, collection.collection);
            for (try placements.pending(owner, a, collection.collection)) |pending| {
                if (pending.deleted != deleting) continue;
                if (!placements.permitsPimWrite(owner, collection.collection, pending)) {
                    report.push.held += 1;
                    continue;
                }
                var item_scratch = std.heap.ArenaAllocator.init(gpa);
                defer item_scratch.deinit();
                try pushItem(owner, item_scratch.allocator(), client, collection, pending, &report.push);
            }
        }
    }
    return report;
}

fn memberUrl(arena: Allocator, collection: Collection, handle: []const u8) ![]const u8 {
    // The stored member handle is exactly one canonical path segment.
    if (handle.len == 0 or mem.findAny(u8, handle, "/?#\\\r\n\x00") != null) return error.InvalidDavHref;
    const url = try urls.resolve(arena, collection.url, handle);
    if (!try urls.memberOf(arena, collection.url, url)) return error.InvalidDavHref;
    return url;
}

fn createHandle(arena: Allocator, owner: local.Owner, collection: Collection, pending: placements.Pending) ![]const u8 {
    const ext = if (collection.collection.kind == .contact) ".vcf" else ".ics";
    // Preserve ordinary UID-based DAV names. A minted or unsafe identity
    // uses a stable digest, so it cannot overwrite a different UID's name.
    var name: std.ArrayList(u8) = .empty;
    const link = pending.link;
    var safe = link.len != 0 and link.len <= 150 and !mem.startsWith(u8, link, "dup:") and !mem.startsWith(u8, link, "hash:");
    for (link) |byte| {
        if (!safe) break;
        if (std.ascii.isAlphanumeric(byte) or mem.findScalar(u8, "-_.", byte) != null) {
            try name.append(arena, byte);
        } else if (byte == ':') {
            try name.appendSlice(arena, "%3A");
        } else safe = false;
    }
    if (safe) {
        const handle = try mem.concat(arena, u8, &.{ name.items, ext });
        const store = owner.store;
        const db = try store.open(arena, false);
        defer db.close();
        const q = try db.prepare("SELECT 1 FROM bindings WHERE collection=?1 AND source=?2 AND handle=?3 AND item<>?4", &.{ .{ .text = try store.collectionId(arena, collection.collection.source, collection.collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.collection.source) }, .{ .text = handle }, .{ .integer = pending.item } });
        defer q.close();
        if (!try q.next()) return handle;
    }
    const hash = himalaya.mail.hash(link);
    return mem.concat(arena, u8, &.{ "cairn-", &hash, ext });
}

fn conditionalTag(arena: Allocator, revision: ?[]const u8) !?[]const u8 {
    const value = revision orelse return null;
    if (value.len == 0 or mem.startsWith(u8, value, "W/")) return null;
    for (value) |byte| if (byte < 0x21 or byte == '"' or byte == 0x7f) return null;
    return try std.fmt.allocPrint(arena, "\"{s}\"", .{value});
}

const Reserve = struct {
    owner: local.Owner,
    arena: Allocator,
    collection: local.Collection,
    pending: placements.Pending,
    handle: []const u8,

    fn mark(context: *anyopaque) !void {
        const self: *Reserve = @ptrCast(@alignCast(context));
        try pim.reserve(self.owner, self.arena, self.collection, self.pending, self.handle);
    }
};

fn heldCreate(pending: placements.Pending) bool {
    return pending.refusal != null and mem.startsWith(u8, pending.refusal.?, "unconfirmed:");
}

fn absent(status: u16) bool {
    return status == 404 or status == 410;
}

fn observed(owner: local.Owner, arena: Allocator, collection: Collection, handle: []const u8, reply: dav.Reply) !pim.Change {
    try reply.response.expect(200);
    return pim.import(owner, arena, collection.collection, .{ .handle = handle, .revision = etag(reply.response.header("etag")), .body = reply.response.body });
}

fn definiteRefusal(status: u16) bool {
    return status == 400 or status == 403 or status == 405 or status == 413 or status == 415 or status == 422;
}

fn pushItem(owner: local.Owner, arena: Allocator, client: *Client, collection: Collection, pending: placements.Pending, report: *PushReport) !void {
    try Io.checkCancel(owner.store.io);
    if (pending.conflicted or (pending.refusal != null and !heldCreate(pending))) {
        report.held += 1;
        return;
    }
    if (pending.deleted and try placements.hasPendingDestination(owner, arena, collection.collection, pending)) {
        report.held += 1;
        return;
    }
    const provisional = pending.handle[0] == 1;
    const creation = !pending.base_present;
    const handle = if (creation and provisional) try createHandle(arena, owner, collection, pending) else pending.handle;
    const url = try memberUrl(arena, collection, handle);
    var condition: std.http.Header = .{ .name = "If-None-Match", .value = "*" };
    if (creation) {
        if (!provisional) {
            // Recover a previous conditional PUT before reissuing it.
            const reply = try client.get(arena, url);
            if (!absent(reply.response.status)) {
                if (try observed(owner, arena, collection, handle, reply) == .conflicted) report.held += 1 else report.created += 1;
                return;
            }
        }
        if (pending.deleted) {
            try placements.removed(owner, arena, collection.collection, pending);
            report.removed += 1;
            return;
        }
    } else {
        const tag = try conditionalTag(arena, pending.base_revision);
        if (tag) |strong| {
            condition = .{ .name = "If-Match", .value = strong };
        } else {
            // Missing or weak revisions cannot guard an overwrite. Refresh
            // once and defer until a strong revision is observed.
            const reply = try client.get(arena, url);
            if (absent(reply.response.status)) {
                try placements.removed(owner, arena, collection.collection, pending);
            } else {
                _ = try observed(owner, arena, collection, handle, reply);
            }
            report.held += 1;
            return;
        }
    }

    const method: []const u8 = if (pending.deleted) "DELETE" else "PUT";
    const payload: ?http.Payload = if (pending.deleted) null else blk: {
        const hash = pending.hash orelse return error.InvalidPimResource;
        const producer: himalaya.Client = .{ .io = owner.store.io, .root = owner.store.root, .account = owner.store.account };
        break :blk .{ .bytes = try producer.readObject(arena, hash), .content_type = if (client.kind == .card) "text/vcard; charset=utf-8" else "text/calendar; charset=utf-8" };
    };
    var reservation: Reserve = .{ .owner = owner, .arena = arena, .collection = collection.collection, .pending = pending, .handle = handle };
    var handover: http.Handover = .{ .context = &reservation, .mark = Reserve.mark };
    const response = (try client.request(arena, method, url, payload, &.{condition}, dav.xml_limit, if (creation) &handover else null)).response;
    if (response.status == 200 or response.status == 201 or response.status == 204) {
        if (pending.deleted) {
            try placements.removed(owner, arena, collection.collection, pending);
            report.removed += 1;
            return;
        }
        if (etag(response.header("etag"))) |revision| {
            try pim.accept(owner, arena, collection.collection, pending, handle, revision);
        } else {
            // The server may not include a revision on PUT. Confirm the
            // actual member before releasing an uncertain create.
            const reply = try client.get(arena, url);
            if (absent(reply.response.status)) {
                report.held += 1;
                return;
            }
            if (try observed(owner, arena, collection, handle, reply) == .conflicted) {
                report.held += 1;
                return;
            }
        }
        if (creation) report.created += 1 else report.updated += 1;
        return;
    }
    if (response.status == 202 or response.status == 207) {
        report.held += 1;
        return;
    }
    if (!creation and absent(response.status)) {
        try placements.removed(owner, arena, collection.collection, pending);
        if (pending.deleted) report.removed += 1 else report.held += 1;
        return;
    }
    if (response.status == 409 or response.status == 412) {
        const reply = try client.get(arena, url);
        if (absent(reply.response.status)) {
            if (!creation) try placements.removed(owner, arena, collection.collection, pending);
        } else {
            _ = try observed(owner, arena, collection, handle, reply);
        }
        report.held += 1;
        return;
    }
    if (definiteRefusal(response.status)) {
        const reason = try std.fmt.allocPrint(arena, "DAV rejected the operation (HTTP {d})", .{response.status});
        if (creation) try pim.rejectCreate(owner, arena, collection.collection, pending, reason) else try placements.refuse(owner, arena, collection.collection, pending, reason);
        report.held += 1;
        return;
    }
    return error.DavMutationFailed;
}
