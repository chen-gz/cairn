//! Google People contact projection to the shared vCard format.
const std = @import("std");
const format = @import("pim_format.zig");
const cards = @import("vcard_write.zig");
const time = @import("pim_time.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const fields = "addresses,biographies,birthdays,clientData,emailAddresses,externalIds,imClients,locations,memberships,miscKeywords,names,nicknames,occupations,organizations,phoneNumbers,relations,urls";
pub const stash_key = "cardamum.vcard";

const Name = struct {
    displayName: ?[]const u8 = null,
    unstructuredName: ?[]const u8 = null,
    familyName: ?[]const u8 = null,
    givenName: ?[]const u8 = null,
    middleName: ?[]const u8 = null,
    honorificPrefix: ?[]const u8 = null,
    honorificSuffix: ?[]const u8 = null,
};
const Field = struct { value: ?[]const u8 = null, type: ?[]const u8 = null };
const Address = struct {
    type: ?[]const u8 = null,
    poBox: ?[]const u8 = null,
    extendedAddress: ?[]const u8 = null,
    streetAddress: ?[]const u8 = null,
    city: ?[]const u8 = null,
    region: ?[]const u8 = null,
    postalCode: ?[]const u8 = null,
    country: ?[]const u8 = null,
};
const Organization = struct { name: ?[]const u8 = null, department: ?[]const u8 = null, title: ?[]const u8 = null };
const Birthday = struct { date: ?struct { year: ?u32 = null, month: ?u32 = null, day: ?u32 = null } = null };
const Biography = struct { value: ?[]const u8 = null, contentType: ?[]const u8 = null };
const Im = struct { username: ?[]const u8 = null, protocol: ?[]const u8 = null };
const Relation = struct { person: ?[]const u8 = null, type: ?[]const u8 = null };
const ClientData = struct { key: ?[]const u8 = null, value: ?[]const u8 = null };

pub const Person = struct {
    resourceName: []const u8,
    etag: ?[]const u8 = null,
    names: ?[]const Name = null,
    nicknames: ?[]const Field = null,
    emailAddresses: ?[]const Field = null,
    imClients: ?[]const Im = null,
    phoneNumbers: ?[]const Field = null,
    addresses: ?[]const Address = null,
    organizations: ?[]const Organization = null,
    occupations: ?[]const Field = null,
    urls: ?[]const Field = null,
    birthdays: ?[]const Birthday = null,
    biographies: ?[]const Biography = null,
    relations: ?[]const Relation = null,
    externalIds: ?[]const Field = null,
    miscKeywords: ?[]const Field = null,
    locations: ?[]const Field = null,
    clientData: ?[]const ClientData = null,

    pub fn id(self: Person) []const u8 {
        return bareId(self.resourceName);
    }
};

pub fn bareId(name: []const u8) []const u8 {
    return if (mem.startsWith(u8, name, "people/")) name["people/".len..] else name;
}

fn trim(value: ?[]const u8) []const u8 {
    return mem.trim(u8, value orelse "", " \r\n\t");
}

fn nonempty(values: []const []const u8) bool {
    for (values) |value| if (value.len > 0) return true;
    return false;
}

fn typed(arena: Allocator, name: []const u8, value: ?[]const u8, scope: enum { normal, phone, vendor }) ![]const u8 {
    const candidate = trim(value);
    const kind: []const u8 = switch (scope) {
        .normal => if (mem.eql(u8, candidate, "home") or mem.eql(u8, candidate, "work")) candidate else "",
        .phone => if (mem.eql(u8, candidate, "mobile")) "cell" else if (mem.eql(u8, candidate, "home") or mem.eql(u8, candidate, "work")) candidate else "",
        .vendor => blk: {
            for (candidate) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') break :blk "";
            }
            break :blk candidate;
        },
    };
    return if (kind.len != 0) std.fmt.allocPrint(arena, "{s};TYPE={s}", .{ name, kind }) else name;
}

fn prop(doc: *format.Document, name: []const u8, value: ?[]const u8) !void {
    if (trim(value).len > 0) try doc.text(name, trim(value));
}

fn uri(doc: *format.Document, name: []const u8, value: ?[]const u8) !void {
    const raw = trim(value);
    if (raw.len > 0 and mem.findAny(u8, raw, "\r\n\x00") == null) try doc.raw(name, raw);
}

fn displayName(arena: Allocator, name: Name) ![]const u8 {
    if (trim(name.displayName).len != 0) return trim(name.displayName);
    if (trim(name.unstructuredName).len != 0) return trim(name.unstructuredName);
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_]?[]const u8{ name.givenName, name.middleName, name.familyName }) |part| {
        if (trim(part).len != 0) try parts.append(arena, trim(part));
    }
    return mem.join(arena, " ", parts.items);
}

fn addAddress(doc: *format.Document, address: Address) !void {
    var street_parts: std.ArrayList([]const u8) = .empty;
    var street = mem.splitScalar(u8, trim(address.streetAddress), '\n');
    while (street.next()) |part| {
        if (trim(part).len != 0) try street_parts.append(doc.arena, try format.escape(doc.arena, trim(part)));
    }
    const parts = [_][]const u8{
        try format.escape(doc.arena, trim(address.poBox)),
        try format.escape(doc.arena, trim(address.extendedAddress)),
        try mem.join(doc.arena, ",", street_parts.items),
        try format.escape(doc.arena, trim(address.city)),
        try format.escape(doc.arena, trim(address.region)),
        try format.escape(doc.arena, trim(address.postalCode)),
        try format.escape(doc.arena, trim(address.country)),
    };
    if (nonempty(&parts)) try doc.raw(try typed(doc.arena, "ADR", address.type, .normal), try mem.join(doc.arena, ";", &parts));
}

fn first(comptime T: type, values: ?[]const T) ?T {
    const rows = values orelse return null;
    return if (rows.len != 0) rows[0] else null;
}

pub fn project(arena: Allocator, person: Person) ![]const u8 {
    if (person.id().len == 0) return error.InvalidGooglePerson;
    var doc: format.Document = .{ .arena = arena };
    var stashed: std.ArrayList([]const u8) = .empty;
    var uid: ?[]const u8 = null;
    for (person.clientData orelse &.{}) |entry| {
        if (!mem.eql(u8, entry.key orelse "", stash_key)) continue;
        for (try format.unfold(arena, entry.value orelse "")) |raw| {
            const line = format.ContentLine.parse(raw) orelse continue;
            if (line.is("BEGIN") or line.is("END") or line.is("VERSION") or mem.eql(u8, raw, "FN:")) continue;
            if (line.is("UID")) {
                if (uid == null and trim(line.value).len != 0) uid = raw;
                continue;
            }
            try stashed.append(arena, raw);
        }
    }
    try doc.line("BEGIN:VCARD");
    try doc.line("VERSION:4.0");
    if (uid) |line| try doc.line(line) else try doc.text("UID", person.id());
    const name = first(Name, person.names) orelse Name{};
    try doc.text("FN", try displayName(arena, name));
    const names = [_][]const u8{ trim(name.familyName), trim(name.givenName), trim(name.middleName), trim(name.honorificPrefix), trim(name.honorificSuffix) };
    if (nonempty(&names)) try doc.structured("N", &names, ";");
    for (person.nicknames orelse &.{}) |nickname| try prop(&doc, "NICKNAME", nickname.value);
    for (person.emailAddresses orelse &.{}) |email| try prop(&doc, try typed(arena, "EMAIL", email.type, .normal), email.value);
    for (person.imClients orelse &.{}) |im| {
        if (trim(im.username).len == 0) continue;
        const value = if (trim(im.protocol).len != 0) try std.fmt.allocPrint(arena, "{s}:{s}", .{ trim(im.protocol), trim(im.username) }) else trim(im.username);
        try uri(&doc, "IMPP", value);
    }
    for (person.phoneNumbers orelse &.{}) |phone| try prop(&doc, try typed(arena, "TEL", phone.type, .phone), phone.value);
    for (person.addresses orelse &.{}) |address| try addAddress(&doc, address);
    if (first(Organization, person.organizations)) |org| {
        const parts = [_][]const u8{ trim(org.name), trim(org.department) };
        if (nonempty(&parts)) try doc.structured("ORG", parts[0..if (parts[1].len != 0) 2 else 1], ";");
        try prop(&doc, "TITLE", org.title);
    }
    if (first(Field, person.occupations)) |occupation| try prop(&doc, "ROLE", occupation.value);
    for (person.urls orelse &.{}) |url| try uri(&doc, "URL", url.value);
    if (first(Birthday, person.birthdays)) |birthday| {
        if (birthday.date) |date| {
            const month = date.month orelse 0;
            const day = date.day orelse 0;
            if (month >= 1 and month <= 12 and day >= 1 and day <= 31) {
                const year = date.year orelse 0;
                const value = if (year != 0) try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, day }) else try std.fmt.allocPrint(arena, "--{d:0>2}{d:0>2}", .{ month, day });
                try doc.raw("BDAY", value);
            }
        }
    }
    for (person.biographies orelse &.{}) |bio| {
        if (mem.eql(u8, bio.contentType orelse "", "TEXT_HTML")) continue;
        try prop(&doc, "NOTE", bio.value);
        break;
    }
    for (person.relations orelse &.{}) |relation| {
        if (mem.eql(u8, relation.type orelse "", "spouse")) try prop(&doc, "RELATED;TYPE=spouse;VALUE=text", relation.person);
        if (mem.eql(u8, relation.type orelse "", "child")) try prop(&doc, "RELATED;TYPE=child;VALUE=text", relation.person);
    }
    for (person.externalIds orelse &.{}) |entry| try prop(&doc, try typed(arena, "X-GOOGLE-EXTERNAL-ID", entry.type, .vendor), entry.value);
    for (person.miscKeywords orelse &.{}) |entry| try prop(&doc, try typed(arena, "X-GOOGLE-MISC-KEYWORD", entry.type, .vendor), entry.value);
    for (person.locations orelse &.{}) |entry| try prop(&doc, try typed(arena, "X-GOOGLE-LOCATION", entry.type, .vendor), entry.value);
    for (stashed.items) |line| try doc.line(line);
    try doc.line("END:VCARD");
    return cards.restore(arena, try doc.finish());
}

pub fn marker(arena: Allocator, person: Person) !?[]const u8 {
    for (person.clientData orelse &.{}) |entry| {
        if (mem.eql(u8, entry.key orelse "", stash_key)) return cards.creationKey(arena, entry.value orelse "");
    }
    return null;
}

pub fn encode(arena: Allocator, body: []const u8, key: ?[]const u8) !Person {
    const card = try cards.Card.parse(arena, body);
    const fn_name = try card.text("FN");
    const n = try card.parts("N", 5);
    const names: Name = .{ .unstructuredName = fn_name, .familyName = n[0], .givenName = n[1], .middleName = n[2], .honorificPrefix = n[3], .honorificSuffix = n[4] };
    const org = try card.parts("ORG", 2);
    const title = try card.text("TITLE");
    const role = try card.text("ROLE");
    const note = try card.text("NOTE");
    var person: Person = .{ .resourceName = "people/local" };
    person.names = if (fn_name != null or nonempty(n)) try arena.dupe(Name, &.{names}) else &.{};
    person.organizations = if (nonempty(org) or title != null) try arena.dupe(Organization, &.{.{ .name = org[0], .department = org[1], .title = title }}) else &.{};
    person.occupations = if (role) |value| try arena.dupe(Field, &.{.{ .value = value }}) else &.{};
    person.biographies = if (note) |value| try arena.dupe(Biography, &.{.{ .value = value, .contentType = "TEXT_PLAIN" }}) else &.{};
    var emails: std.ArrayList(Field) = .empty;
    var phones: std.ArrayList(Field) = .empty;
    var nicknames: std.ArrayList(Field) = .empty;
    var urls: std.ArrayList(Field) = .empty;
    var ims: std.ArrayList(Im) = .empty;
    var addresses: std.ArrayList(Address) = .empty;
    var relations: std.ArrayList(Relation) = .empty;
    var external_ids: std.ArrayList(Field) = .empty;
    var misc: std.ArrayList(Field) = .empty;
    var locations: std.ArrayList(Field) = .empty;
    person.birthdays = &.{};
    for (card.entries) |*entry| {
        if (entry.used) continue;
        const value = try entry.text(arena);
        if (entry.line.is("EMAIL")) {
            try emails.append(arena, .{ .value = value, .type = entry.kind(false) });
        } else if (entry.line.is("TEL")) {
            const phone = if (mem.startsWith(u8, value, "tel:")) value[4..] else value;
            try phones.append(arena, .{ .value = phone, .type = entry.kind(true) });
        } else if (entry.line.is("NICKNAME")) {
            try nicknames.append(arena, .{ .value = value });
        } else if (entry.line.is("URL")) {
            try urls.append(arena, .{ .value = value });
        } else if (entry.line.is("IMPP")) {
            const split = mem.findScalar(u8, value, ':');
            try ims.append(arena, .{ .username = if (split) |i| value[i + 1 ..] else value, .protocol = if (split) |i| value[0..i] else null });
        } else if (entry.line.is("ADR")) {
            const parts = try entry.parts(arena, 7);
            try addresses.append(arena, .{ .type = entry.kind(false), .poBox = parts[0], .extendedAddress = parts[1], .streetAddress = parts[2], .city = parts[3], .region = parts[4], .postalCode = parts[5], .country = parts[6] });
        } else if (entry.line.is("BDAY") and person.birthdays.?.len == 0) {
            const date = time.DateTime.parse(value) orelse blk: {
                if (!mem.startsWith(u8, value, "--")) continue;
                const year = if (value.len == 7 and value[4] == '-') "2000-" else "2000";
                break :blk time.DateTime.parse(try mem.concat(arena, u8, &.{ year, value[2..] })) orelse continue;
            };
            person.birthdays = try arena.dupe(Birthday, &.{.{ .date = .{ .year = if (mem.startsWith(u8, value, "--")) null else @intCast(date.year), .month = date.month, .day = date.day } }});
        } else if (entry.line.is("RELATED") and (entry.hasType("spouse") or entry.hasType("child"))) {
            try relations.append(arena, .{ .person = value, .type = if (entry.hasType("spouse")) "spouse" else "child" });
        } else if (entry.line.is("X-GOOGLE-EXTERNAL-ID")) {
            try external_ids.append(arena, .{ .value = value, .type = entry.line.param("TYPE") });
        } else if (entry.line.is("X-GOOGLE-MISC-KEYWORD")) {
            try misc.append(arena, .{ .value = value, .type = entry.line.param("TYPE") });
        } else if (entry.line.is("X-GOOGLE-LOCATION")) {
            try locations.append(arena, .{ .value = value, .type = entry.line.param("TYPE") });
        } else continue;
        entry.used = true;
    }
    person.emailAddresses = emails.items;
    person.phoneNumbers = phones.items;
    person.nicknames = nicknames.items;
    person.urls = urls.items;
    person.imClients = ims.items;
    person.addresses = addresses.items;
    person.relations = relations.items;
    person.externalIds = external_ids.items;
    person.miscKeywords = misc.items;
    person.locations = locations.items;
    const stash = try card.stash(try project(arena, person), key);
    person.clientData = try arena.dupe(ClientData, &.{.{ .key = stash_key, .value = stash }});
    return person;
}

pub fn json(arena: Allocator, person: Person) !std.json.ObjectMap {
    const bytes = try std.json.Stringify.valueAlloc(arena, person, .{ .emit_null_optional_fields = false });
    var result = (try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})).object;
    _ = result.orderedRemove("resourceName");
    _ = result.orderedRemove("etag");
    return result;
}

test "People vCard preserves prior Cardamum UID and managed contact fields" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const person: Person = .{
        .resourceName = "people/c123",
        .names = &.{.{ .givenName = "Ada", .familyName = "Lovelace" }},
        .emailAddresses = &.{.{ .value = "ADA@example.invalid", .type = "work" }},
        .phoneNumbers = &.{.{ .value = "+123", .type = "mobile" }},
        .organizations = &.{.{ .name = "Engine, Inc.", .department = "Science", .title = "Mathematician" }},
        .birthdays = &.{.{ .date = .{ .month = 12, .day = 10 } }},
        .addresses = &.{.{ .type = "home", .streetAddress = "Line 1\nLine 2", .city = "London" }},
        .clientData = &.{.{ .key = stash_key, .value = "UID:local-contact\nX-FIXTURE:preserved\n extra" }},
    };
    const body = try project(a, person);
    const summary = try format.deriveCard(a, body);
    try std.testing.expectEqualStrings("local-contact", summary.link);
    try std.testing.expectEqualStrings("Ada Lovelace", summary.summary.?.title);
    try std.testing.expectEqualStrings("Engine, Inc.", summary.summary.?.org.?);
    try std.testing.expectEqualStrings("ada@example.invalid", summary.summary.?.people[0].address);
    try std.testing.expect(mem.find(u8, body, "ADR;TYPE=home:;;Line 1,Line 2;London;;;") != null);
    try std.testing.expect(mem.find(u8, body, "X-FIXTURE:preservedextra") != null);
    try std.testing.expect(mem.find(u8, body, "BDAY:--1210") != null);
}
