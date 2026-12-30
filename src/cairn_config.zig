const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Provider = enum { gmail, icloud, outlook };

pub const Keyring = struct {
    service: []const u8,
    account: []const u8,
};

pub const OAuthClient = struct {
    client_id: []const u8,
    client_secret_command: ?[]const u8 = null,
    client_secret_keyring: ?Keyring = null,
    redirect_uri: ?[]const u8 = null,
};

pub const OAuthClients = struct {
    google: ?OAuthClient = null,
    microsoft: ?OAuthClient = null,
};

pub const OutlookFolders = struct {
    inbox: []const u8 = "Inbox",
    sent: []const u8 = "Sent Items",
    drafts: []const u8 = "Drafts",
    trash: []const u8 = "Deleted Items",
    archive: []const u8 = "Archive",
};

/// A portable account definition whose password comes from an external
/// keyring, secret file, or credential command.
pub const Account = struct {
    name: []const u8,
    provider: Provider,
    email: []const u8,
    from_email: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
    downloads_dir: ?[]const u8 = null,
    app_password_file: ?[]const u8 = null,
    app_password_command: ?[]const u8 = null,
    app_password_keyring: ?Keyring = null,
    oauth: bool = false,
    oauth_token_command: ?[]const u8 = null,
    outlook_imap_token_command: ?[]const u8 = null,
    outlook_folders: ?OutlookFolders = null,
    sync_contacts: bool = false,
    sync_calendar: bool = false,
    contacts_token_command: ?[]const u8 = null,
    calendar_token_command: ?[]const u8 = null,
    default: bool = false,
};

pub const Config = struct {
    accounts: []const Account = &.{},
    oauth_clients: OAuthClients = .{},
};
pub const Loaded = struct {
    declared: ?Config,
    local: ?Config,
    local_path: []const u8,
};

pub fn directory(arena: Allocator, home: []const u8, xdg: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(xdg)) return std.fs.path.join(arena, &.{ xdg, "cairn" });
    if (!std.fs.path.isAbsolute(home)) return error.SetupConfigInvalid;
    return std.fs.path.join(arena, &.{ home, ".config", "cairn" });
}

fn read(arena: Allocator, io: Io, path: []const u8) !?Config {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return std.json.parseFromSliceLeaky(Config, arena, bytes, .{ .ignore_unknown_fields = true }) catch error.SetupConfigInvalid;
}

pub fn load(arena: Allocator, io: Io, home: []const u8, xdg: []const u8) !Loaded {
    const root = try directory(arena, home, xdg);
    const declared_path = try std.fs.path.join(arena, &.{ root, "config.json" });
    const local_path = try std.fs.path.join(arena, &.{ root, "accounts.local.json" });
    return .{
        .declared = try read(arena, io, declared_path),
        .local = try read(arena, io, local_path),
        .local_path = local_path,
    };
}

pub fn merge(arena: Allocator, loaded: Loaded) ![]const Account {
    const declared = if (loaded.declared) |definition| definition.accounts else &.{};
    const local = if (loaded.local) |definition| definition.accounts else &.{};
    var accounts: std.ArrayList(Account) = .empty;
    for (declared) |account| {
        for (accounts.items) |other| {
            if (std.ascii.eqlIgnoreCase(other.name, account.name) or std.ascii.eqlIgnoreCase(other.email, account.email))
                return error.AccountAlreadyConfigured;
        }
        try accounts.append(arena, account);
    }
    for (local) |account| {
        for (accounts.items, 0..) |other, i| {
            const same_name = std.ascii.eqlIgnoreCase(other.name, account.name);
            const same_email = std.ascii.eqlIgnoreCase(other.email, account.email);
            // A GUI account can be moved to the declarative file using its
            // original name. The declaration then supplies its settings.
            if (i < declared.len and same_name and same_email) break;
            if (same_name or same_email)
                return error.AccountAlreadyConfigured;
        } else {
            try accounts.append(arena, account);
        }
    }
    return accounts.items;
}

test "cairn_config ignores unknown fields and merges case-insensitive local overrides" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, ".config/cairn");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".config/cairn/config.json",
        .data =
        \\{"$schema":"https://example.invalid/cairn.json","accounts":[{"name":"Gmail","provider":"gmail","email":"user@gmail.com","app_password_command":"cmd-declared"}]}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".config/cairn/accounts.local.json",
        .data =
        \\{"accounts":[{"name":"gmail","provider":"gmail","email":"USER@gmail.com","app_password_command":"cmd-local"},{"name":"icloud","provider":"icloud","email":"me@icloud.com","app_password_command":"cmd-icloud"}]}
        ,
    });
    const loaded = try load(arena, io, home, "");
    const merged = try merge(arena, loaded);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("Gmail", merged[0].name);
    try std.testing.expectEqualStrings("cmd-declared", merged[0].app_password_command.?);
    try std.testing.expectEqualStrings("icloud", merged[1].name);
}
