//! The existing Neverest account's per-source synchronization restrictions.
const std = @import("std");
const himalaya = @import("himalaya");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const Mutation = enum { read, create, delete, update, flags };

pub const Rules = struct {
    include: ?[]const []const u8 = null,
    exclude: ?[]const []const u8 = null,
    capped: bool = false,
    create: bool = true,
    delete: bool = true,
    update: bool = true,
    flags: bool = true,

    pub fn includes(self: Rules, id: []const u8) bool {
        if (self.include) |list| return contains(list, id);
        if (self.exclude) |list| return !contains(list, id);
        return true;
    }

    pub fn permits(self: Rules, id: []const u8, mutation: Mutation) bool {
        return self.includes(id) and switch (mutation) {
            .read => true,
            .create => self.create,
            .delete => self.delete,
            .update => self.update,
            .flags => self.flags,
        };
    }

    fn contains(list: []const []const u8, id: []const u8) bool {
        for (list) |entry| if (std.ascii.eqlIgnoreCase(entry, id)) return true;
        return false;
    }
};

const endpoints = @import("source_config.zig");
const Source = endpoints.Backend;
const Named = struct { name: []const u8, backend: Source, rule: Rules };

pub const Policy = struct {
    one_way: bool = false,
    sources: [std.meta.tags(Source).len]Rules = @splat(.{}),
    named: []const Named = &.{},
    active: ?endpoints.Endpoint = null,

    pub fn parse(config: himalaya.config.Config, arena: Allocator, account: []const u8) !Policy {
        var result: Policy = .{ .one_way = try boolean(config, arena, account, "one-way", false) };
        for (std.meta.tags(Source)) |source| {
            result.sources[@backingInt(source)] = try parseRules(config, arena, account, source.key());
        }
        const configured = try endpoints.read(arena, config, account);
        try configured.requireLocal();
        const named = try arena.alloc(Named, configured.named.len);
        for (configured.named, named) |endpoint, *entry| entry.* = .{
            .name = endpoint.name,
            .backend = endpoint.backend,
            .rule = try parseRules(endpoint.config, arena, account, endpoint.backend.key()),
        };
        result.named = named;
        return result;
    }

    pub fn sourceName(self: Policy, source: []const u8) []const u8 {
        if (self.active) |endpoint| if (mem.eql(u8, source, @tagName(endpoint.backend))) return endpoint.name;
        return source;
    }

    pub fn rules(self: Policy, source: []const u8) Rules {
        return self.storedRules(self.sourceName(source));
    }

    pub fn storedRules(self: Policy, source: []const u8) Rules {
        for (self.named) |entry| if (mem.eql(u8, source, entry.name)) return self.restrict(entry.rule);
        const kind = std.meta.stringToEnum(Source, source);
        return self.restrict(if (kind) |known| self.sources[@backingInt(known)] else Rules{});
    }

    pub fn storedBackend(self: Policy, source: []const u8) ?Source {
        for (self.named) |entry| if (mem.eql(u8, source, entry.name)) return entry.backend;
        return std.meta.stringToEnum(Source, source);
    }

    fn restrict(self: Policy, input: Rules) Rules {
        var rule = input;
        if (self.one_way) {
            rule.create = false;
            rule.delete = false;
            rule.update = false;
            rule.flags = false;
        }
        return rule;
    }

    /// Listings contain either a Collection or a transport-specific wrapper.
    pub fn filter(self: Policy, arena: Allocator, listed: anytype) ![]const std.meta.Elem(@TypeOf(listed)) {
        const T = std.meta.Elem(@TypeOf(listed));
        var result: std.ArrayList(T) = .empty;
        for (listed) |entry| {
            const collection = if (@hasField(T, "collection")) entry.collection else entry;
            if (self.rules(collection.source).includes(collection.remote_id)) try result.append(arena, entry);
        }
        return result.toOwnedSlice(arena);
    }
};

fn parseRules(config: himalaya.config.Config, arena: Allocator, account: []const u8, prefix: []const u8) !Rules {
    var rule: Rules = .{};
    rule.include = try array(config, arena, account, prefix, "collection.filter.include");
    rule.exclude = try array(config, arena, account, prefix, "collection.filter.exclude");
    if (rule.include != null and rule.exclude != null) return error.InvalidConfig;
    rule.capped = try permission(config, arena, account, prefix, "collection.capped", false);
    rule.create = try permission(config, arena, account, prefix, "item.create", true);
    rule.delete = try permission(config, arena, account, prefix, "item.delete", true);
    rule.update = try permission(config, arena, account, prefix, "item.update", true);
    rule.flags = try permission(config, arena, account, prefix, "flag.update", true);
    return rule;
}

fn boolean(config: himalaya.config.Config, arena: Allocator, account: []const u8, key: []const u8, default: bool) !bool {
    const raw = config.raw(arena, account, key) orelse return default;
    if (mem.eql(u8, raw, "true")) return true;
    if (mem.eql(u8, raw, "false")) return false;
    return error.InvalidConfig;
}

fn permission(config: himalaya.config.Config, arena: Allocator, account: []const u8, prefix: []const u8, key: []const u8, default: bool) !bool {
    return boolean(config, arena, account, try mem.concat(arena, u8, &.{ prefix, ".", key }), default);
}

fn array(config: himalaya.config.Config, arena: Allocator, account: []const u8, prefix: []const u8, key: []const u8) !?[]const []const u8 {
    const raw = config.raw(arena, account, try mem.concat(arena, u8, &.{ prefix, ".", key })) orelse return null;
    return try himalaya.toml_util.decodeStringArray(arena, raw);
}

test "source restrictions use stable case-insensitive ids and the shared TOML configuration" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const config: himalaya.config.Config = .{ .home = "/fake", .documents = &.{
        \\[accounts.fake]
        \\imap.collection.filter.include = ["INBOX", # default folder
        \\ 'Sent, Items',]
        \\imap.collection.capped = true
        \\imap.item.delete = false
        \\msgraph.contact.item.update = false
        \\gcal.collection.filter.exclude = ["calendar-id"]
        ,
    } };
    const policy = try Policy.parse(config, arena, "fake");
    const imap = policy.rules("imap");
    try std.testing.expect(imap.includes("inbox") and imap.includes("Sent, Items") and !imap.includes("Other"));
    try std.testing.expect(imap.capped and !imap.delete and imap.create and imap.flags);
    try std.testing.expect(!policy.rules("msgraph-contact").update and policy.rules("msgraph-mail").update);
    try std.testing.expect(config.tableEnabled(arena, "fake", "msgraph.contact"));
    try std.testing.expect(!config.tableEnabled(arena, "fake", "msgraph.mail"));
    const nested: himalaya.config.Config = .{ .home = "/fake", .documents = &.{"[accounts.fake.msgraph.calendar]\n"} };
    try std.testing.expect(nested.tableEnabled(arena, "fake", "msgraph.calendar"));
    const disabled: himalaya.config.Config = .{ .home = "/fake", .documents = &.{ nested.documents[0], "[accounts.fake]\nmsgraph.calendar=false\n" } };
    try std.testing.expect(!disabled.tableEnabled(arena, "fake", "msgraph.calendar"));
    try std.testing.expect(!policy.rules("gcal").includes("CALENDAR-ID"));
    var one_way = policy;
    one_way.one_way = true;
    try std.testing.expect(one_way.rules("imap").permits("inbox", .read));
    try std.testing.expect(!one_way.rules("imap").permits("inbox", .flags));
    try std.testing.expectError(error.InvalidConfig, himalaya.toml_util.decodeStringArray(arena, "[\"a\" \"b\"]"));
}
