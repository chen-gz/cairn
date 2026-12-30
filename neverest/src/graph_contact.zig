//! Microsoft Graph contact folders, delta enumeration and vCard projection.
const std = @import("std");
const transport = @import("graph_http.zig");
const local = @import("store.zig");
const pim = @import("pim_store.zig");
const format = @import("pim_format.zig");
const time = @import("pim_time.zig");
const cards = @import("vcard_write.zig");
const writes = @import("pim_write.zig");
const placements = @import("placements.zig");
const remote = @import("remote_http.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Client = transport.Client;

pub const source = "msgraph-contact";
pub const stash_id = "String {c8e5e5cf-3f6c-4f0a-9d4e-52f1e7b2a9d3} Name cardamum-vcard";
pub const stash_expand = "singleValueExtendedProperties($filter=id eq '" ++ stash_id ++ "')";

const Property = struct { id: []const u8, value: []const u8 };
const Address = struct {
    street: ?[]const u8 = null,
    city: ?[]const u8 = null,
    state: ?[]const u8 = null,
    postalCode: ?[]const u8 = null,
    countryOrRegion: ?[]const u8 = null,
};
const Email = struct { address: ?[]const u8 = null, name: ?[]const u8 = null };

pub const Contact = struct {
    id: []const u8,
    changeKey: ?[]const u8 = null,
    @"@odata.etag": ?[]const u8 = null,
    displayName: ?[]const u8 = null,
    givenName: ?[]const u8 = null,
    middleName: ?[]const u8 = null,
    surname: ?[]const u8 = null,
    title: ?[]const u8 = null,
    generation: ?[]const u8 = null,
    nickName: ?[]const u8 = null,
    emailAddresses: ?[]const Email = null,
    imAddresses: ?[]const []const u8 = null,
    businessPhones: ?[]const []const u8 = null,
    homePhones: ?[]const []const u8 = null,
    mobilePhone: ?[]const u8 = null,
    businessAddress: ?Address = null,
    homeAddress: ?Address = null,
    otherAddress: ?Address = null,
    companyName: ?[]const u8 = null,
    department: ?[]const u8 = null,
    jobTitle: ?[]const u8 = null,
    profession: ?[]const u8 = null,
    businessHomePage: ?[]const u8 = null,
    birthday: ?[]const u8 = null,
    personalNotes: ?[]const u8 = null,
    children: ?[]const []const u8 = null,
    spouseName: ?[]const u8 = null,
    categories: ?[]const []const u8 = null,
    fileAs: ?[]const u8 = null,
    officeLocation: ?[]const u8 = null,
    assistantName: ?[]const u8 = null,
    manager: ?[]const u8 = null,
    singleValueExtendedProperties: ?[]const Property = null,
};

fn cleaned(value: ?[]const u8) []const u8 {
    return mem.trim(u8, value orelse "", " \r\n\t");
}

fn anyValue(values: []const []const u8) bool {
    for (values) |value| if (value.len != 0) return true;
    return false;
}

fn displayName(arena: Allocator, contact: Contact) ![]const u8 {
    if (cleaned(contact.displayName).len != 0) return cleaned(contact.displayName);
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_]?[]const u8{ contact.givenName, contact.middleName, contact.surname }) |value| {
        if (cleaned(value).len != 0) try parts.append(arena, cleaned(value));
    }
    if (parts.items.len != 0) return mem.join(arena, " ", parts.items);
    return cleaned(contact.fileAs);
}

fn addAddress(doc: *format.Document, property: []const u8, optional: ?Address) !void {
    const address = optional orelse return;
    const parts = [_][]const u8{ "", "", cleaned(address.street), cleaned(address.city), cleaned(address.state), cleaned(address.postalCode), cleaned(address.countryOrRegion) };
    if (anyValue(&parts)) try doc.structured(property, &parts, ";");
}

fn optionalText(doc: *format.Document, name: []const u8, value: ?[]const u8) !void {
    const trimmed = cleaned(value);
    if (trimmed.len != 0) try doc.text(name, trimmed);
}

pub fn project(arena: Allocator, contact: Contact) ![]const u8 {
    var doc: format.Document = .{ .arena = arena };
    var stashed: std.ArrayList([]const u8) = .empty;
    var uid: ?[]const u8 = null;
    for (contact.singleValueExtendedProperties orelse &.{}) |property| {
        const normalized = try std.ascii.allocLowerString(arena, property.id);
        if (mem.find(u8, normalized, "cardamum-vcard") == null) continue;
        for (try format.unfold(arena, property.value)) |raw_line| {
            const line = format.ContentLine.parse(raw_line) orelse continue;
            if (line.is("BEGIN") or line.is("END") or line.is("VERSION")) continue;
            if (line.is("UID")) {
                if (uid == null and cleaned(line.value).len != 0) uid = raw_line;
                continue;
            }
            try stashed.append(arena, raw_line);
        }
    }

    try doc.line("BEGIN:VCARD");
    try doc.line("VERSION:4.0");
    if (uid) |line| try doc.line(line) else try doc.text("UID", cleaned(contact.id));
    try doc.text("FN", try displayName(arena, contact));
    const names = [_][]const u8{ cleaned(contact.surname), cleaned(contact.givenName), cleaned(contact.middleName), cleaned(contact.title), cleaned(contact.generation) };
    if (anyValue(&names)) try doc.structured("N", &names, ";");
    try optionalText(&doc, "NICKNAME", contact.nickName);
    for (contact.emailAddresses orelse &.{}) |email| try optionalText(&doc, "EMAIL", email.address);
    for (contact.imAddresses orelse &.{}) |address| try optionalText(&doc, "IMPP", address);
    for (contact.businessPhones orelse &.{}) |phone| try optionalText(&doc, "TEL;TYPE=work", phone);
    for (contact.homePhones orelse &.{}) |phone| try optionalText(&doc, "TEL;TYPE=home", phone);
    try optionalText(&doc, "TEL;TYPE=cell", contact.mobilePhone);
    try addAddress(&doc, "ADR;TYPE=home", contact.homeAddress);
    try addAddress(&doc, "ADR;TYPE=work", contact.businessAddress);
    try addAddress(&doc, "ADR", contact.otherAddress);
    const org = [_][]const u8{ cleaned(contact.companyName), cleaned(contact.department) };
    if (anyValue(&org)) try doc.structured("ORG", org[0..if (org[1].len == 0) 1 else 2], ";");
    try optionalText(&doc, "TITLE", contact.jobTitle);
    try optionalText(&doc, "ROLE", contact.profession);
    try optionalText(&doc, "URL", contact.businessHomePage);
    if (time.DateTime.parse(cleaned(contact.birthday))) |date| try doc.raw("BDAY", try date.icalDate(arena));
    try optionalText(&doc, "NOTE", contact.personalNotes);
    var categories: std.ArrayList([]const u8) = .empty;
    for (contact.categories orelse &.{}) |category| {
        if (cleaned(category).len != 0) try categories.append(arena, cleaned(category));
    }
    if (categories.items.len != 0) try doc.structured("CATEGORIES", categories.items, ",");
    try optionalText(&doc, "RELATED;TYPE=spouse;VALUE=text", contact.spouseName);
    for (contact.children orelse &.{}) |child| try optionalText(&doc, "RELATED;TYPE=child;VALUE=text", child);
    try optionalText(&doc, "X-MSGRAPH-FILE-AS", contact.fileAs);
    try optionalText(&doc, "X-MSGRAPH-OFFICE-LOCATION", contact.officeLocation);
    try optionalText(&doc, "X-MSGRAPH-ASSISTANT", contact.assistantName);
    try optionalText(&doc, "X-MSGRAPH-MANAGER", contact.manager);
    for (stashed.items) |line| try doc.line(line);
    try doc.line("END:VCARD");
    return cards.restore(arena, try doc.finish());
}

fn marker(arena: Allocator, contact: Contact) !?[]const u8 {
    for (contact.singleValueExtendedProperties orelse &.{}) |property| {
        if (std.ascii.eqlIgnoreCase(property.id, stash_id)) return cards.creationKey(arena, property.value);
    }
    return null;
}

fn encodeAddress(parts: [][]const u8) Address {
    return .{ .street = parts[2], .city = parts[3], .state = parts[4], .postalCode = parts[5], .countryOrRegion = parts[6] };
}

fn encode(arena: Allocator, raw: []const u8, key: ?[]const u8) !Contact {
    const card = try cards.Card.parse(arena, raw);
    const names = try card.parts("N", 5);
    const org = try card.parts("ORG", 2);
    var contact: Contact = .{
        .id = "local",
        .displayName = try card.text("FN"),
        .surname = names[0],
        .givenName = names[1],
        .middleName = names[2],
        .title = names[3],
        .generation = names[4],
        .nickName = try card.text("NICKNAME"),
        .companyName = org[0],
        .department = org[1],
        .jobTitle = try card.text("TITLE"),
        .profession = try card.text("ROLE"),
        .businessHomePage = try card.text("URL"),
        .personalNotes = try card.text("NOTE"),
        .fileAs = try card.text("X-MSGRAPH-FILE-AS"),
        .officeLocation = try card.text("X-MSGRAPH-OFFICE-LOCATION"),
        .assistantName = try card.text("X-MSGRAPH-ASSISTANT"),
        .manager = try card.text("X-MSGRAPH-MANAGER"),
    };
    var emails: std.ArrayList(Email) = .empty;
    var ims: std.ArrayList([]const u8) = .empty;
    var work: std.ArrayList([]const u8) = .empty;
    var home: std.ArrayList([]const u8) = .empty;
    var children: std.ArrayList([]const u8) = .empty;
    var categories: std.ArrayList([]const u8) = .empty;
    for (card.entries) |*entry| {
        if (entry.used) continue;
        if (entry.line.is("EMAIL") and emails.items.len < 3) {
            try emails.append(arena, .{ .address = try entry.text(arena) });
        } else if (entry.line.is("IMPP") and ims.items.len < 3) {
            try ims.append(arena, try entry.text(arena));
        } else if (entry.line.is("TEL")) {
            const value = try entry.text(arena);
            const phone = if (mem.startsWith(u8, value, "tel:")) value[4..] else value;
            if (entry.hasType("cell") or entry.hasType("mobile")) {
                if (contact.mobilePhone != null) continue;
                contact.mobilePhone = phone;
            } else if (entry.hasType("work")) {
                if (work.items.len == 2) continue;
                try work.append(arena, phone);
            } else {
                if (home.items.len == 2) continue;
                try home.append(arena, phone);
            }
        } else if (entry.line.is("ADR")) {
            const target = if (entry.hasType("home")) &contact.homeAddress else if (entry.hasType("work")) &contact.businessAddress else &contact.otherAddress;
            if (target.* != null) continue;
            target.* = encodeAddress(try entry.parts(arena, 7));
        } else if (entry.line.is("BDAY") and contact.birthday == null) {
            const date = time.DateTime.parse(entry.line.value) orelse continue;
            contact.birthday = try std.fmt.allocPrint(arena, "{s}T00:00:00Z", .{try date.isoDate(arena)});
        } else if (entry.line.is("CATEGORIES")) {
            for (try format.splitUnescaped(arena, entry.line.value, ',')) |category| try categories.append(arena, try format.unescape(arena, category));
        } else if (entry.line.is("RELATED") and entry.hasType("spouse") and contact.spouseName == null) {
            contact.spouseName = try entry.text(arena);
        } else if (entry.line.is("RELATED") and entry.hasType("child")) {
            try children.append(arena, try entry.text(arena));
        } else continue;
        entry.used = true;
    }
    contact.emailAddresses = emails.items;
    contact.imAddresses = ims.items;
    contact.businessPhones = work.items;
    contact.homePhones = home.items;
    contact.children = children.items;
    contact.categories = categories.items;
    const stash = try card.stash(try project(arena, contact), key);
    contact.singleValueExtendedProperties = try arena.dupe(Property, &.{.{ .id = stash_id, .value = stash }});
    return contact;
}

fn json(arena: Allocator, contact: Contact) !std.json.ObjectMap {
    var result = try writes.jsonObject(arena, contact);
    for ([_][]const u8{ "id", "changeKey", "@odata.etag" }) |name| _ = result.orderedRemove(name);
    return result;
}

fn createJson(arena: Allocator, contact: Contact) !std.json.ObjectMap {
    const values = try json(arena, contact);
    var result: std.json.ObjectMap = .{};
    for (values.keys(), values.values()) |name, value| {
        if (value == .null or (value == .array and value.array.items.len == 0) or (value == .string and value.string.len == 0)) continue;
        try result.put(arena, name, value);
    }
    return result;
}

fn resourceUrl(arena: Allocator, client: *Client, id: []const u8, expand: bool) ![]const u8 {
    const path = try client.url(arena, "/contacts/{s}", .{try transport.segment(arena, id)});
    return if (expand) std.fmt.allocPrint(arena, "{s}?$expand={s}", .{ path, try transport.segment(arena, stash_expand) }) else path;
}

fn getContact(arena: Allocator, client: *Client, id: []const u8) !?Contact {
    const response = try client.get(arena, try resourceUrl(arena, client, id, true));
    if (writes.absent(response.status)) return null;
    try response.expect(200);
    const contact = try response.json(Contact, arena);
    if (!mem.eql(u8, contact.id, id)) return error.InvalidGraphResponse;
    return contact;
}

fn confirm(owner: local.Owner, arena: Allocator, collection: local.Collection, sent: pim.Reservation, contact: Contact) !pim.Change {
    const original = try writes.body(owner, arena, sent.hash);
    const desired = try encode(arena, original, null);
    const expected = try project(arena, desired);
    const observed = try project(arena, contact);
    return pim.confirmProjected(owner, arena, collection, sent, .{ .handle = contact.id, .revision = contact.changeKey, .body = observed }, try cards.equivalent(arena, expected, observed));
}

fn place(owner: local.Owner, arena: Allocator, collection: local.Collection, contact: Contact) !pim.Change {
    if (try pim.findReservedHandle(owner, arena, collection, contact.id)) |sent| return confirm(owner, arena, collection, sent, contact);
    if (try marker(arena, contact)) |key| if (try pim.findReservation(owner, arena, collection, key)) |sent| return confirm(owner, arena, collection, sent, contact);
    const observed = try project(arena, contact);
    const resource: pim.Remote = .{ .handle = contact.id, .revision = contact.changeKey, .body = observed };
    if (try pim.findPendingEdit(owner, arena, collection, contact.id)) |sent| {
        const desired = encode(arena, try writes.body(owner, arena, sent.hash), null) catch |err| switch (err) {
            error.InvalidPimDocument, error.InvalidPimLine => return pim.import(owner, arena, collection, resource),
            else => return err,
        };
        if (try cards.equivalent(arena, try project(arena, desired), observed)) return pim.confirmProjected(owner, arena, collection, sent, resource, true);
    }
    return pim.import(owner, arena, collection, resource);
}

const FolderRow = struct { id: []const u8, displayName: []const u8 };
const FolderPage = struct { value: []const FolderRow, @"@odata.nextLink": ?[]const u8 = null };

fn listPages(client: *Client, gpa: Allocator, arena: Allocator, first: []const u8, folders: *std.ArrayList(local.Collection), seen: *std.StringHashMapUnmanaged(void)) !void {
    var url = first;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        if ((try followed.getOrPut(arena, url)).found_existing) return error.GraphPagingLoop;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const response = try client.get(a, url);
        try response.expect(200);
        const page = try response.json(FolderPage, a);
        for (page.value) |folder| {
            const id = try arena.dupe(u8, folder.id);
            if (id.len == 0 or (try seen.getOrPut(arena, id)).found_existing) return error.GraphFolderIdentityCollision;
            try folders.append(arena, .{ .source = source, .kind = .contact, .remote_id = id, .name = try arena.dupe(u8, folder.displayName) });
        }
        const next = page.@"@odata.nextLink" orelse break;
        try transport.sameResource(a, first, next);
        url = try arena.dupe(u8, next);
    }
}

pub fn listFolders(gpa: Allocator, arena: Allocator, client: *Client) ![]const local.Collection {
    var folders: std.ArrayList(local.Collection) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.put(arena, "contacts", {});
    try folders.append(arena, .{ .source = source, .kind = .contact, .remote_id = "contacts", .name = "Contacts", .role = "default" });
    try listPages(client, gpa, arena, try client.url(arena, "/contactFolders?$top=100", .{}), &folders, &seen);
    var index: usize = 1;
    while (index < folders.items.len) : (index += 1) {
        const id = try transport.segment(arena, folders.items[index].remote_id);
        try listPages(client, gpa, arena, try client.url(arena, "/contactFolders/{s}/childFolders?$top=100", .{id}), &folders, &seen);
    }
    return folders.toOwnedSlice(arena);
}

const Row = struct { id: []const u8, changeKey: ?[]const u8 = null, @"@removed": ?std.json.Value = null };
const Page = struct { value: []const Row, @"@odata.nextLink": ?[]const u8 = null, @"@odata.deltaLink": ?[]const u8 = null };
const Entry = struct { revision: ?[]const u8, removed: bool };
const Delta = struct { entries: std.StringHashMapUnmanaged(Entry), checkpoint: []const u8, full: bool };

fn delta(gpa: Allocator, arena: Allocator, client: *Client, first: []const u8, checkpoint: ?[]const u8) !Delta {
    var entries: std.StringHashMapUnmanaged(Entry) = .empty;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    var full = checkpoint == null;
    var url = checkpoint orelse first;
    if (checkpoint != null) transport.sameResource(arena, first, url) catch {
        full = true;
        url = first;
    };
    while (true) {
        if ((try followed.getOrPut(arena, url)).found_existing) return error.GraphPagingLoop;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const response = try client.get(a, url);
        if (response.status == 410 and !full) {
            full = true;
            entries.clearRetainingCapacity();
            followed.clearRetainingCapacity();
            url = first;
            continue;
        }
        try response.expect(200);
        const page = try response.json(Page, a);
        for (page.value) |row| {
            if (row.id.len == 0) return error.InvalidGraphIdentifier;
            const entry = try entries.getOrPut(arena, row.id);
            if (!entry.found_existing) entry.key_ptr.* = try arena.dupe(u8, row.id);
            entry.value_ptr.* = .{
                .revision = if (row.changeKey) |key| try arena.dupe(u8, key) else null,
                .removed = row.@"@removed" != null,
            };
        }
        if (page.@"@odata.deltaLink") |cursor| {
            try transport.sameResource(a, first, cursor);
            if (page.@"@odata.nextLink" != null) return error.InvalidGraphResponse;
            return .{ .entries = entries, .checkpoint = try arena.dupe(u8, cursor), .full = full };
        }
        const next = page.@"@odata.nextLink" orelse return error.InvalidGraphResponse;
        try transport.sameResource(a, first, next);
        url = try arena.dupe(u8, next);
    }
}

fn pullFolder(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, collection: local.Collection) !pim.Report {
    const first = if (mem.eql(u8, collection.remote_id, "contacts"))
        try client.url(arena, "/contacts/delta?$select=id,changeKey", .{})
    else
        try client.url(arena, "/contactFolders/{s}/contacts/delta?$select=id,changeKey", .{try transport.segment(arena, collection.remote_id)});
    var result = try delta(gpa, arena, client, first, try owner.sourceCheckpoint(arena, collection));
    var report: pim.Report = .{};
    var handles: std.ArrayList([]const u8) = .empty;
    const full = result.full and !owner.store.policy.rules(collection.source).capped;
    const expand = try transport.segment(arena, stash_expand);
    var iter = result.entries.iterator();
    while (iter.next()) |row| {
        try std.Io.checkCancel(owner.store.io);
        const id = row.key_ptr.*;
        var removed = row.value_ptr.removed;
        if (!removed) {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (try pim.needsBody(owner, a, collection, id, row.value_ptr.revision)) {
                const url = try client.url(a, "/contacts/{s}?$expand={s}", .{ try transport.segment(a, id), expand });
                const response = try client.get(a, url);
                if (response.status == 404) {
                    removed = true;
                } else {
                    try response.expect(200);
                    const contact = try response.json(Contact, a);
                    if (!mem.eql(u8, id, contact.id)) return error.InvalidGraphResponse;
                    report.note(try place(owner, a, collection, contact));
                }
            } else report.unchanged += 1;
        }
        if (removed != full) try handles.append(arena, id);
    }
    report.removed = try owner.completeDelta(arena, collection, handles.items, full, result.checkpoint);
    return report;
}

pub fn pull(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client) !pim.Report {
    const folders = try owner.store.policy.filter(arena, try listFolders(gpa, arena, client));
    return pullListed(gpa, arena, owner, client, folders);
}

fn pullListed(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, folders: []const local.Collection) !pim.Report {
    try owner.declare(arena, folders);
    var report: pim.Report = .{};
    for (folders) |folder| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.merge(try pullFolder(gpa, scratch.allocator(), owner, client, folder));
    }
    const retired = try owner.retireCollections(arena, source, .contact, folders);
    report.collections_removed = retired.removed;
    report.collections_held = retired.held;
    return report;
}

pub fn sync(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client) !writes.SyncReport {
    const folders = try owner.store.policy.filter(arena, try listFolders(gpa, arena, client));
    var result: writes.SyncReport = .{ .pull = try pullListed(gpa, arena, owner, client, folders), .push = .{} };
    for ([_]bool{ false, true }) |deleting| {
        for (folders) |folder| {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (!deleting and owner.store.permits(folder, .create)) try placements.stageLacking(owner, a, folder);
            for (try placements.pending(owner, a, folder)) |pending| {
                if (pending.deleted != deleting) continue;
                if (!placements.permitsPimWrite(owner, folder, pending)) {
                    result.push.held += 1;
                    continue;
                }
                var item = std.heap.ArenaAllocator.init(gpa);
                defer item.deinit();
                try pushItem(owner, item.allocator(), client, folder, pending, &result.push);
            }
        }
    }
    return result;
}

fn pushItem(owner: local.Owner, arena: Allocator, client: *Client, collection: local.Collection, pending: placements.Pending, report: *writes.Report) !void {
    try std.Io.checkCancel(owner.store.io);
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
        const desired = try encode(arena, try writes.body(owner, arena, hash), key);
        const url = if (mem.eql(u8, collection.remote_id, "contacts")) try client.url(arena, "/contacts", .{}) else try client.url(arena, "/contactFolders/{s}/contacts", .{try transport.segment(arena, collection.remote_id)});
        var reservation: writes.Reserve = .{ .owner = owner, .arena = arena, .collection = collection, .pending = pending, .key = key };
        var handover: transport.Handover = .{ .context = &reservation, .mark = writes.Reserve.mark };
        const response = try client.requestMarked(arena, .POST, url, try writes.payload(arena, try createJson(arena, desired)), transport.max_json_bytes, &handover);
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
        const created = try response.json(struct { id: []const u8 }, arena);
        try pim.rememberHandle(owner, arena, collection, pending.item, created.id);
        const stored = (try getContact(arena, client, created.id)) orelse {
            report.held += 1;
            return;
        };
        if (try confirm(owner, arena, collection, .{ .item = pending.item, .hash = hash }, stored) == .conflicted) report.held += 1 else report.created += 1;
        return;
    }
    const current = (try getContact(arena, client, pending.handle)) orelse {
        try placements.removed(owner, arena, collection, pending);
        if (pending.deleted) report.removed += 1 else report.held += 1;
        return;
    };
    if (!writes.preflight(pending, current.changeKey)) {
        _ = try place(owner, arena, collection, current);
        report.held += 1;
        return;
    }
    const url = try resourceUrl(arena, client, pending.handle, false);
    var headers: []const std.http.Header = &.{};
    if (current.@"@odata.etag") |etag| headers = try arena.dupe(std.http.Header, &.{.{ .name = "If-Match", .value = etag }});
    var payload: ?remote.Payload = null;
    if (!pending.deleted) {
        const hash = pending.hash orelse return error.InvalidPimResource;
        const key = try marker(arena, current);
        var desired = try encode(arena, try writes.body(owner, arena, hash), key);
        const base = try encode(arena, try project(arena, current), key);
        var patch = try writes.changed(arena, try json(arena, desired), try json(arena, base));
        for ([_][]const u8{ "surname", "givenName", "middleName", "title", "generation" }) |name| {
            if (!patch.contains(name)) continue;
            try patch.put(arena, "displayName", if (desired.displayName) |value| .{ .string = value } else .null);
            break;
        }
        // Graph stores a display name on each email address even though the
        // vCard projection has no separate field for it.
        if (patch.contains("emailAddresses")) if (desired.emailAddresses) |emails| {
            const merged = try arena.dupe(Email, emails);
            for (merged) |*email| for (current.emailAddresses orelse &.{}) |old| {
                if (mem.eql(u8, email.address orelse "", old.address orelse "")) {
                    email.name = old.name;
                    break;
                }
            };
            desired.emailAddresses = merged;
            try patch.put(arena, "emailAddresses", (try writes.jsonObject(arena, desired)).get("emailAddresses").?);
        };
        if (patch.count() == 0) {
            if (try confirm(owner, arena, collection, .{ .item = pending.item, .hash = hash }, current) == .conflicted) report.held += 1 else report.updated += 1;
            return;
        }
        payload = try writes.payload(arena, patch);
    }
    _ = try transport.checkedUri(arena, url);
    const response = try client.transport.requestRaw(arena, if (pending.deleted) "DELETE" else "PATCH", url, payload, headers, transport.max_json_bytes, true, null);
    if (writes.absent(response.status)) {
        try placements.removed(owner, arena, collection, pending);
        if (pending.deleted) report.removed += 1 else report.held += 1;
    } else if (response.status == 409 or response.status == 412) {
        if (try getContact(arena, client, pending.handle)) |stored| _ = try place(owner, arena, collection, stored) else try placements.removed(owner, arena, collection, pending);
        report.held += 1;
    } else if (writes.refused(response.status)) {
        try writes.recordRefusal(owner, arena, collection, pending, response.status);
        report.held += 1;
    } else if (pending.deleted) {
        try response.expect(204);
        try placements.removed(owner, arena, collection, pending);
        report.removed += 1;
    } else {
        try response.expect(200);
        const stored = (try getContact(arena, client, pending.handle)) orelse {
            try placements.removed(owner, arena, collection, pending);
            report.held += 1;
            return;
        };
        if (try confirm(owner, arena, collection, .{ .item = pending.item, .hash = pending.hash.? }, stored) == .conflicted) report.held += 1 else report.updated += 1;
    }
}

test "Graph contact projection retains stashed identity and contact data" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const contact: Contact = .{
        .id = "graph-id",
        .givenName = "Ada",
        .surname = "Lovelace",
        .emailAddresses = &.{.{ .address = "ADA@example.com" }},
        .mobilePhone = "+44123456",
        .companyName = "Engine, Inc.",
        .department = "Science",
        .personalNotes = "Line one\nLine two",
        .singleValueExtendedProperties = &.{.{ .id = stash_id, .value = "UID:urn:uuid:local\nX-CUSTOM:some\n data" }},
    };
    const body = try project(a, contact);
    const derived = try format.deriveCard(a, body);
    try std.testing.expectEqualStrings("urn:uuid:local", derived.link);
    try std.testing.expectEqualStrings("Ada Lovelace", derived.summary.?.title);
    try std.testing.expectEqualStrings("Engine, Inc.", derived.summary.?.org.?);
    try std.testing.expectEqualStrings("ada@example.com", derived.summary.?.people[0].address);
    try std.testing.expect(mem.find(u8, body, "X-CUSTOM:somedata") != null);
    try std.testing.expect(mem.find(u8, body, "TEL;TYPE=cell:+44123456") != null);
}
