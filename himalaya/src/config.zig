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
                .backends = if (self.string(arena, name, "pimdir.root") != null) &.{"pimdir"} else &.{},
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

    pub fn client(self: Config, arena: Allocator, io: Io, name: []const u8) !Client {
        const root = try expandHome(arena, self.string(arena, name, "pimdir.root") orelse return error.InvalidConfig, self.home);
        if (!std.fs.path.isAbsolute(root)) return error.InvalidConfig;
        const account = self.string(arena, name, "pimdir.account") orelse name;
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
