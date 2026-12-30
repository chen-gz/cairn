//! Named Neverest endpoints use the same layered account settings as the
//! local producer. Each connector sees only its own backend and credentials.
const std = @import("std");
const himalaya = @import("himalaya");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Config = himalaya.config.Config;
const Entry = himalaya.toml_util.AccountEntry;

pub const Backend = enum {
    imap,
    gmail,
    carddav,
    caldav,
    gpeople,
    gcal,
    @"msgraph-mail",
    @"msgraph-contact",
    @"msgraph-calendar",
    jmap,

    pub fn key(self: Backend) []const u8 {
        return switch (self) {
            .@"msgraph-mail" => "msgraph.mail",
            .@"msgraph-contact" => "msgraph.contact",
            .@"msgraph-calendar" => "msgraph.calendar",
            else => @tagName(self),
        };
    }

    pub fn protocol(self: Backend) []const u8 {
        return switch (self) {
            .@"msgraph-mail", .@"msgraph-contact", .@"msgraph-calendar" => "msgraph",
            else => @tagName(self),
        };
    }

    pub fn mail(self: Backend) bool {
        return switch (self) {
            .imap, .gmail, .@"msgraph-mail", .jmap => true,
            else => false,
        };
    }
};

pub const Endpoint = struct {
    name: []const u8,
    backend: Backend,
    config: Config,
};

fn backendKey(key: []const u8) bool {
    for (std.meta.tags(Backend)) |backend| if (mem.eql(u8, key, backend.protocol())) return true;
    return mem.eql(u8, key, "smtp");
}

fn sharedKey(key: []const u8) bool {
    return !backendKey(key) and !mem.eql(u8, key, "sources") and !mem.eql(u8, key, "targets");
}

fn entryPath(entry: Entry, name: []const u8) ?[]const []const u8 {
    if (sharedKey(entry.path[0])) return entry.path;
    if (entry.path.len > 2 and mem.eql(u8, entry.path[0], "sources") and mem.eql(u8, entry.path[1], name)) return entry.path[2..];
    return null;
}

fn writePath(arena: Allocator, text: *std.ArrayList(u8), path: []const []const u8) !void {
    for (path, 0..) |part, index| {
        if (index != 0) try text.append(arena, '.');
        if (part.len != 0 and mem.findNone(u8, part, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") == null) {
            try text.appendSlice(arena, part);
        } else try text.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, part, .{}));
    }
}

/// Keep each original document as a distinct overlay. Credential alternatives
/// (raw versus command, plain versus OAuth) must resolve in their original
/// layer instead of being merged into an ambiguous single credential.
fn selectLayer(arena: Allocator, entries: []const Entry, account: []const u8, source: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    const section = try std.fmt.allocPrint(arena, "[accounts.{s}", .{try std.json.Stringify.valueAlloc(arena, account, .{})});
    try text.appendSlice(arena, section);
    try text.appendSlice(arena, "]\n");
    for (entries) |entry| {
        const path = entryPath(entry, source) orelse continue;
        const value = entry.value orelse continue;
        try writePath(arena, &text, path);
        try text.appendSlice(arena, " = ");
        try text.appendSlice(arena, value);
        try text.append(arena, '\n');
    }
    for (entries) |entry| {
        if (entry.value != null) continue;
        const path = entryPath(entry, source) orelse continue;
        try text.appendSlice(arena, section);
        try text.append(arena, '.');
        try writePath(arena, &text, path);
        try text.appendSlice(arena, "]\n");
    }
    return text.toOwnedSlice(arena);
}

pub const Sources = struct {
    named: []const Endpoint,
    targets: bool,
    jmap: bool,

    pub fn requireLocal(self: Sources) !void {
        if (self.targets) return error.UnsupportedTargetConfiguration;
        if (self.jmap) return error.UnsupportedJmapConfiguration;
    }
};

pub fn read(arena: Allocator, config: Config, account: []const u8) !Sources {
    var names: std.ArrayList([]const u8) = .empty;
    const layers = try arena.alloc([]const Entry, config.documents.len);
    var targets = false;
    for (config.documents, layers) |document, *layer| {
        layer.* = try himalaya.toml_util.accountEntries(arena, document, account);
        for (layer.*) |entry| {
            if (mem.eql(u8, entry.path[0], "targets")) {
                if (entry.path.len > 1 or entry.value != null) targets = true;
                continue;
            }
            if (!mem.eql(u8, entry.path[0], "sources")) continue;
            if (entry.path.len < 2) {
                if (entry.value != null) return error.InvalidSourceConfiguration;
                continue;
            }
            if (entry.path.len == 2 and entry.value != null) return error.InvalidSourceConfiguration;
            if (entry.path.len > 2 and !backendKey(entry.path[2])) return error.InvalidSourceConfiguration;
            const name = entry.path[1];
            if (name.len == 0 or mem.findAny(u8, name, "/\r\n\x00") != null) return error.InvalidSourceConfiguration;
            for (names.items) |known| {
                if (mem.eql(u8, known, name)) break;
            } else try names.append(arena, name);
        }
    }
    const endpoints = try arena.alloc(Endpoint, names.items.len);
    var jmap = config.tableEnabled(arena, account, "jmap");
    for (names.items, endpoints) |name, *endpoint| {
        for (std.meta.tags(Backend)) |backend| {
            if (mem.eql(u8, name, @tagName(backend)) and config.tableEnabled(arena, account, backend.key())) return error.DuplicateSourceConfiguration;
        }
        const documents = try arena.alloc([]const u8, layers.len);
        for (layers, documents) |layer, *document| document.* = try selectLayer(arena, layer, account, name);
        const view: Config = .{ .documents = documents, .home = config.home };
        var chosen: ?Backend = null;
        for (std.meta.tags(Backend)) |backend| {
            if (!view.tableEnabled(arena, account, backend.key())) continue;
            if (chosen != null) return error.InvalidSourceConfiguration;
            chosen = backend;
        }
        const backend = chosen orelse return error.InvalidSourceConfiguration;
        if (backend == .jmap) jmap = true;
        if (view.tableEnabled(arena, account, "smtp") and backend != .imap and backend != .gmail) return error.InvalidSourceConfiguration;
        endpoint.* = .{ .name = name, .backend = backend, .config = view };
    }
    return .{ .named = endpoints, .targets = targets, .jmap = jmap };
}

test "named endpoints isolate credentials and preserve dotted identities and document precedence" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const config: Config = .{ .home = "/fake", .documents = &.{
        \\[accounts."work@example.invalid"]
        \\pimdir.root = "/fake/store"
        \\sources."work.imap".imap.server = "imap.work.invalid"
        \\sources."work.imap".imap.sasl.plain.password.command = ["secret", # command
        \\ "work"]
        \\sources.other.imap.server = "imap.other.invalid"
        \\sources.other.imap.sasl.plain.password.raw = "other"
        \\sources.other.smtp.server = "smtp.other.invalid"
        \\[accounts."work@example.invalid".sources.people.msgraph.contact]
        \\item.update = false
        ,
        \\[accounts."work@example.invalid".sources."work.imap".imap.sasl.plain.password]
        \\raw = "override"
        ,
    } };
    const account = "work@example.invalid";
    const sources = try read(arena, config, account);
    try std.testing.expectEqual(@as(usize, 3), sources.named.len);
    const work = sources.named[0];
    try std.testing.expectEqualStrings("work.imap", work.name);
    try std.testing.expectEqual(Backend.imap, work.backend);
    try std.testing.expectEqualStrings("/fake/store", try work.config.storeRoot(arena, account));
    try std.testing.expectEqualStrings("imap.work.invalid", work.config.string(arena, account, "imap.server").?);
    try std.testing.expectEqualStrings("override", work.config.string(arena, account, "imap.sasl.plain.password.raw").?);
    try std.testing.expect(work.config.raw(arena, account, "smtp.server") == null);
    try std.testing.expectEqualStrings("other", sources.named[1].config.string(arena, account, "imap.sasl.plain.password.raw").?);
    try std.testing.expectEqual(Backend.@"msgraph-contact", sources.named[2].backend);
    try std.testing.expectEqualStrings("false", sources.named[2].config.raw(arena, account, "msgraph.contact.item.update").?);
}

test "ambiguous or misplaced named source settings fail before synchronization" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const duplicate: Config = .{ .home = "/fake", .documents = &.{"[accounts.a]\nimap.server='imap.invalid'\nsources.imap.imap.server='other.invalid'\n"} };
    try std.testing.expectError(error.DuplicateSourceConfiguration, read(arena, duplicate, "a"));
    const domains: Config = .{ .home = "/fake", .documents = &.{"[accounts.a.sources.outlook.msgraph]\nmail=true\ncalendar=true\n"} };
    try std.testing.expectError(error.InvalidSourceConfiguration, read(arena, domains, "a"));
    const misplaced: Config = .{ .home = "/fake", .documents = &.{"[accounts.a.sources.work]\nimap.server='imap.invalid'\nitem.delete=false\n"} };
    try std.testing.expectError(error.InvalidSourceConfiguration, read(arena, misplaced, "a"));
}
