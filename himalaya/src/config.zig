//! Read the Himalaya configuration files Cairn already generates and merges.
const std = @import("std");
const toml = @import("mail_config").toml;
const files = @import("mail_config").files;
const Client = @import("store.zig").Client;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const Account = struct { name: []const u8, default: bool, backends: []const []const u8, notBuilt: []const []const u8 = &.{} };
pub const Config = struct {
    documents: []const []const u8,
    home: []const u8,

    pub fn load(arena: Allocator, io: Io, paths: []const []const u8, home: []const u8, xdg: []const u8) !Config {
        var docs: std.ArrayList([]const u8) = .empty;
        if (paths.len != 0) {
            for (paths) |path| try docs.append(arena, try Io.Dir.cwd().readFileAlloc(io, try expandHome(arena, path, home), arena, .limited(files.max_config_bytes)));
        } else {
            const found = try files.locate(arena, io, home, xdg, "himalaya");
            for (found.paths()) |maybe| if (maybe) |path| try docs.append(arena, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(files.max_config_bytes)));
        }
        return .{ .documents = try docs.toOwnedSlice(arena), .home = home };
    }

    pub fn raw(self: Config, arena: Allocator, account: []const u8, key: []const u8) ?[]const u8 {
        var index = self.documents.len;
        while (index > 0) {
            index -= 1;
            if (toml.accountRawValue(arena, self.documents[index], account, key)) |value| return value;
        }
        return null;
    }

    pub fn string(self: Config, arena: Allocator, account: []const u8, key: []const u8) ?[]const u8 {
        return toml.decodeScalar(arena, self.raw(arena, account, key) orelse return null);
    }

    /// A legacy source domain may be enabled by `true` or by its table.
    /// A later config layer may also explicitly disable an earlier one.
    pub fn tableEnabled(self: Config, arena: Allocator, account: []const u8, key: []const u8) bool {
        var index = self.documents.len;
        while (index > 0) {
            index -= 1;
            const document = self.documents[index];
            if (toml.accountRawValue(arena, document, account, key)) |value| return !mem.eql(u8, value, "false");
            if (toml.accountHasTable(arena, document, account, key)) return true;
        }
        return false;
    }

    pub fn accountList(self: Config, arena: Allocator) ![]const Account {
        var names: std.ArrayList([]const u8) = .empty;
        for (self.documents) |document| {
            for (try toml.accountNames(arena, document)) |name| {
                var found = false;
                for (names.items) |existing| if (mem.eql(u8, name, existing)) {
                    found = true;
                    break;
                };
                if (!found) try names.append(arena, name);
            }
        }
        const accounts = try arena.alloc(Account, names.items.len);
        for (names.items, accounts) |name, *account| {
            account.* = .{
                .name = name,
                .default = mem.eql(u8, self.raw(arena, name, "default") orelse "false", "true"),
                .backends = if (self.string(arena, name, "pimdir.root") != null or self.string(arena, name, "store.root") != null) &.{"pimdir"} else &.{},
            };
        }
        return accounts;
    }

    pub fn select(self: Config, arena: Allocator, name: ?[]const u8) ![]const u8 {
        const accounts = try self.accountList(arena);
        if (name) |wanted| {
            for (accounts) |account| if (mem.eql(u8, wanted, account.name)) return account.name;
            return error.AccountNotFound;
        }
        var selected: ?[]const u8 = null;
        for (accounts) |account| if (account.default) {
            if (selected != null) return error.AmbiguousAccount;
            selected = account.name;
        };
        return selected orelse if (accounts.len == 1) accounts[0].name else error.AccountNotFound;
    }

    /// The native producer and sync owner use the same resolved store path.
    /// Accept the legacy owner spelling while detecting inconsistent roots.
    pub fn storeRoot(self: Config, arena: Allocator, name: []const u8) ![]const u8 {
        const producer_root = self.string(arena, name, "pimdir.root");
        const owner_root = self.string(arena, name, "store.root");
        const root = try expandHome(arena, producer_root orelse owner_root orelse return error.InvalidConfig, self.home);
        if (!std.fs.path.isAbsolute(root)) return error.InvalidConfig;
        if (producer_root != null and owner_root != null) {
            const other = try expandHome(arena, owner_root.?, self.home);
            if (!mem.eql(u8, root, other)) return error.StoreConfigMismatch;
        }
        return root;
    }

    pub fn storeAccount(self: Config, arena: Allocator, name: []const u8) ![]const u8 {
        const account = self.string(arena, name, "pimdir.account") orelse name;
        if (account.len == 0 or mem.findScalar(u8, account, 0) != null) return error.InvalidConfig;
        return account;
    }

    pub fn client(self: Config, arena: Allocator, io: Io, name: []const u8) !Client {
        const root = try self.storeRoot(arena, name);
        const account = try self.storeAccount(arena, name);
        const copy = self.raw(arena, name, "message.send.save-copy") orelse "true";
        var client_value: Client = .{ .io = io, .root = root, .account = account, .save_copy = if (mem.eql(u8, copy, "false")) null else if (mem.eql(u8, copy, "true")) "sent" else toml.decodeScalar(arena, copy) orelse return error.InvalidConfig };
        inline for (comptime std.meta.fieldNames(@TypeOf(client_value.aliases))) |field| {
            @field(client_value.aliases, field) = self.string(arena, name, "mailbox.alias." ++ field);
        }
        return client_value;
    }
};

fn expandHome(arena: Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (mem.startsWith(u8, path, "~/")) return std.fs.path.join(arena, &.{ home, path[2..] });
    if (mem.startsWith(u8, path, "$HOME/")) return std.fs.path.join(arena, &.{ home, path[6..] });
    return path;
}
