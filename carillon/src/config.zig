//! Native watcher configuration shared by Cairn and the standalone CLI.
const std = @import("std");
const shared = @import("mail_config");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const Credential = union(enum) {
    raw: []const u8,
    shell_command: []const u8,
    command: []const []const u8,

    pub fn resolve(self: Credential, arena: Allocator, io: Io) ![]const u8 {
        const value = switch (self) {
            .raw => |raw| raw,
            .shell_command, .command => blk: {
                const argv = switch (self) {
                    .shell_command => |command| &[_][]const u8{ "/bin/sh", "-c", command },
                    .command => |argv| argv,
                    else => unreachable,
                };
                if (argv.len == 0 or argv[0].len == 0) return error.InvalidCredentialCommand;
                const result = try std.process.run(arena, io, .{
                    .argv = argv,
                    .stdout_limit = .limited(128 * 1024),
                    .stderr_limit = .limited(128 * 1024),
                    .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
                });
                if (!result.term.success()) return error.CredentialCommandFailed;
                break :blk mem.trimEnd(u8, result.stdout, "\r\n");
            },
        };
        if (value.len == 0 or value.len > 128 * 1024) return error.InvalidCredential;
        for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidCredential;
        return value;
    }
};

pub const Imap = struct {
    server: []const u8,
    mailbox: []const u8 = "INBOX",
    username: []const u8,
    mechanism: enum { plain, xoauth2 },
    credential: Credential,
    starttls: ?bool = null,
    sasl_ir: ?bool = null,
    idle_seconds: u32 = 600,
};

pub const Smtp = struct {
    server: []const u8,
    starttls: ?bool = null,
    auth: ?Auth = null,

    pub const Auth = struct {
        username: []const u8,
        mechanism: enum { plain, xoauth2 },
        credential: Credential,
    };
};

pub const Backend = enum { imap };
pub const Account = struct {
    name: []const u8,
    is_default: bool = false,
    backend: union(Backend) { imap: Imap },
};

pub const Config = struct {
    documents: []const []const u8,

    pub fn load(arena: Allocator, io: Io, paths: []const []const u8, home: []const u8, xdg: []const u8) !Config {
        var docs: std.ArrayList([]const u8) = .empty;
        if (paths.len == 0) {
            const files = try shared.files.locate(arena, io, home, xdg, "carillon");
            for (files.paths()) |maybe| if (maybe) |path| {
                try docs.append(arena, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(shared.files.max_config_bytes)));
            };
        } else {
            for (paths) |path| {
                const expanded = if (mem.startsWith(u8, path, "~/") and std.fs.path.isAbsolute(home))
                    try std.fs.path.join(arena, &.{ home, path[2..] })
                else
                    path;
                try docs.append(arena, try Io.Dir.cwd().readFileAlloc(io, expanded, arena, .limited(shared.files.max_config_bytes)));
            }
        }
        return .{ .documents = try docs.toOwnedSlice(arena) };
    }

    pub fn raw(self: Config, arena: Allocator, name: []const u8, key: []const u8) ?[]const u8 {
        var i = self.documents.len;
        while (i > 0) {
            i -= 1;
            if (shared.toml.accountRawValue(arena, self.documents[i], name, key)) |value| return value;
        }
        return null;
    }

    pub fn string(self: Config, arena: Allocator, name: []const u8, key: []const u8) ?[]const u8 {
        return shared.toml.decodeScalar(arena, self.raw(arena, name, key) orelse return null);
    }

    fn boolean(self: Config, arena: Allocator, name: []const u8, key: []const u8) !?bool {
        const value = self.raw(arena, name, key) orelse return null;
        if (mem.eql(u8, value, "true")) return true;
        if (mem.eql(u8, value, "false")) return false;
        return error.InvalidBoolean;
    }

    pub fn names(self: Config, arena: Allocator) ![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        for (self.documents) |document| {
            for (try shared.toml.accountNames(arena, document)) |name| {
                var found = false;
                for (result.items) |existing| if (mem.eql(u8, existing, name)) {
                    found = true;
                    break;
                };
                if (!found) try result.append(arena, name);
            }
        }
        return result.toOwnedSlice(arena);
    }

    pub fn credential(self: Config, arena: Allocator, name: []const u8, comptime key: []const u8) !Credential {
        var index = self.documents.len;
        while (index > 0) {
            index -= 1;
            const document = self.documents[index];
            const command = shared.toml.accountRawValue(arena, document, name, key ++ ".command");
            const raw_value = shared.toml.accountRawValue(arena, document, name, key ++ ".raw");
            if (command != null and raw_value != null) return error.AmbiguousCredential;
            if (command) |value| {
                if (shared.toml.decodeScalar(arena, value)) |decoded| return .{ .shell_command = decoded };
                return .{ .command = try parseCommandArray(arena, value) };
            }
            if (raw_value) |value| return .{ .raw = shared.toml.decodeScalar(arena, value) orelse return error.InvalidCredential };
        }
        return error.CredentialNotConfigured;
    }

    fn hasAny(arena: Allocator, document: []const u8, name: []const u8, keys: []const []const u8) bool {
        for (keys) |key| if (shared.toml.accountRawValue(arena, document, name, key) != null) return true;
        return false;
    }

    fn backend(self: Config, arena: Allocator, name: []const u8) !Backend {
        var index = self.documents.len;
        while (index > 0) {
            index -= 1;
            const document = self.documents[index];
            const has_imap = hasAny(arena, document, name, &.{"imap.server"});
            const has_graph = hasAny(arena, document, name, &.{ "msgraph.auth.token.command", "msgraph.auth.token.raw" });
            if (has_imap) return .imap;
            if (has_graph) return error.ImapWatcherRequired;
        }
        return error.NoMailBackend;
    }

    fn usesOAuth(self: Config, arena: Allocator, name: []const u8, comptime protocol: []const u8) !bool {
        var index = self.documents.len;
        while (index > 0) {
            index -= 1;
            const document = self.documents[index];
            const plain = hasAny(arena, document, name, &.{ protocol ++ ".sasl.plain.username", protocol ++ ".sasl.plain.password.command", protocol ++ ".sasl.plain.password.raw" });
            const oauth = hasAny(arena, document, name, &.{ protocol ++ ".sasl.xoauth2.username", protocol ++ ".sasl.xoauth2.token.command", protocol ++ ".sasl.xoauth2.token.raw" });
            if (plain and oauth) return error.AmbiguousCredential;
            if (plain or oauth) return oauth;
        }
        return error.CredentialNotConfigured;
    }

    fn duration(self: Config, arena: Allocator, name: []const u8, key: []const u8, fallback: u32) !u32 {
        const raw_value = self.raw(arena, name, key) orelse return fallback;
        const value = shared.toml.decodeScalar(arena, raw_value) orelse raw_value;
        return parseDuration(value);
    }

    pub fn account(self: Config, arena: Allocator, name: []const u8) !Account {
        const is_default = (try self.boolean(arena, name, "default")) orelse false;
        _ = try self.backend(arena, name);
        const server = self.string(arena, name, "imap.server") orelse return error.InvalidImapServer;
        const oauth = try self.usesOAuth(arena, name, "imap");
        return .{
            .name = name,
            .is_default = is_default,
            .backend = .{ .imap = .{
                .server = server,
                .mailbox = self.string(arena, name, "imap.mailbox") orelse "INBOX",
                .username = self.string(arena, name, if (oauth) "imap.sasl.xoauth2.username" else "imap.sasl.plain.username") orelse return error.UsernameNotConfigured,
                .mechanism = if (oauth) .xoauth2 else .plain,
                .credential = if (oauth)
                    try self.credential(arena, name, "imap.sasl.xoauth2.token")
                else
                    try self.credential(arena, name, "imap.sasl.plain.password"),
                .starttls = try self.boolean(arena, name, "imap.starttls"),
                .sasl_ir = try self.boolean(arena, name, "imap.sasl-ir"),
                .idle_seconds = try self.duration(arena, name, "imap.watch.idle.timeout", 600),
            } },
        };
    }

    pub fn smtp(self: Config, arena: Allocator, name: []const u8) !?Smtp {
        if (self.raw(arena, name, "smtp.server") == null) return null;
        const server = self.string(arena, name, "smtp.server") orelse return error.InvalidSmtpServer;
        const starttls = try self.boolean(arena, name, "smtp.starttls");
        const oauth = self.usesOAuth(arena, name, "smtp") catch |err| switch (err) {
            error.CredentialNotConfigured => return .{ .server = server, .starttls = starttls },
            else => return err,
        };
        return .{
            .server = server,
            .starttls = starttls,
            .auth = .{
                .username = self.string(arena, name, if (oauth) "smtp.sasl.xoauth2.username" else "smtp.sasl.plain.username") orelse return error.UsernameNotConfigured,
                .mechanism = if (oauth) .xoauth2 else .plain,
                .credential = if (oauth)
                    try self.credential(arena, name, "smtp.sasl.xoauth2.token")
                else
                    try self.credential(arena, name, "smtp.sasl.plain.password"),
            },
        };
    }
};

fn parseCommandArray(arena: Allocator, raw: []const u8) ![]const []const u8 {
    const clean = mem.trim(u8, raw, " \t\r\n");
    if (clean.len < 2 or clean[0] != '[' or clean[clean.len - 1] != ']') return error.InvalidCredentialCommand;
    const contents = clean[1 .. clean.len - 1];
    var argv: std.ArrayList([]const u8) = .empty;
    var remaining = mem.trimStart(u8, contents, " \t");
    while (remaining.len != 0) {
        const quote = remaining[0];
        if (quote != '"' and quote != '\'') return error.InvalidCredentialCommand;
        var end: usize = 1;
        while (end < remaining.len) : (end += 1) {
            if (quote == '"' and remaining[end] == '\\') {
                end += 1;
                continue;
            }
            if (remaining[end] == quote) break;
        }
        if (end >= remaining.len) return error.InvalidCredentialCommand;
        try argv.append(arena, shared.toml.decodeScalar(arena, remaining[0 .. end + 1]) orelse return error.InvalidCredentialCommand);
        remaining = mem.trimStart(u8, remaining[end + 1 ..], " \t");
        if (remaining.len == 0) break;
        if (remaining[0] != ',') return error.InvalidCredentialCommand;
        remaining = mem.trimStart(u8, remaining[1..], " \t");
    }
    if (argv.items.len == 0 or argv.items[0].len == 0) return error.InvalidCredentialCommand;
    return argv.toOwnedSlice(arena);
}

fn parseDuration(value: []const u8) !u32 {
    if (value.len == 0) return error.InvalidDuration;
    const multiplier: u32, const digits = switch (value[value.len - 1]) {
        's' => .{ 1, value[0 .. value.len - 1] },
        'm' => .{ 60, value[0 .. value.len - 1] },
        'h' => .{ 3600, value[0 .. value.len - 1] },
        else => .{ 1, value },
    };
    const number = std.fmt.parseInt(u32, digits, 10) catch return error.InvalidDuration;
    const seconds = std.math.mul(u32, number, multiplier) catch return error.InvalidDuration;
    if (seconds == 0 or seconds > 86_400) return error.InvalidDuration;
    return seconds;
}

test "watcher configuration merges Cairn definitions and supports provider credentials" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const base =
        \\[accounts."gmail@example.invalid"]
        \\imap.server = "imaps://imap.gmail.com:993"
        \\imap.sasl.xoauth2.username = "gmail@example.invalid"
        \\imap.sasl.xoauth2.token.command = ["secret-tool", "lookup", "account", "gmail@example.invalid"]
        \\imap.watch.idle.timeout = "10m"
        \\[accounts.outlook]
        \\msgraph.auth.token.raw = "fixture"
        \\msgraph.watch.poll.interval = 60
    ;
    const overlay =
        \\[accounts.outlook]
        \\imap.server = "imaps://outlook.office365.com:993"
        \\imap.sasl.xoauth2.username = "outlook@example.invalid"
        \\imap.sasl.xoauth2.token.raw = "fixture-imap-token"
        \\imap.watch.idle.timeout = "2m"
    ;
    const config: Config = .{ .documents = &.{ base, overlay } };
    try std.testing.expectEqual(@as(usize, 2), (try config.names(arena)).len);
    const gmail = (try config.account(arena, "gmail@example.invalid")).backend.imap;
    try std.testing.expectEqual(.xoauth2, gmail.mechanism);
    try std.testing.expectEqual(@as(u32, 600), gmail.idle_seconds);
    try std.testing.expectEqualStrings("secret-tool", gmail.credential.command[0]);
    const outlook = (try config.account(arena, "outlook")).backend.imap;
    try std.testing.expectEqual(@as(u32, 120), outlook.idle_seconds);
    try std.testing.expectEqualStrings("fixture-imap-token", try outlook.credential.resolve(arena, std.testing.io));
    const legacy: Config = .{ .documents = &.{base} };
    try std.testing.expectError(error.ImapWatcherRequired, legacy.account(arena, "outlook"));
}

test "later credentials override the old mechanism and support multiline command arrays" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const old =
        \\[accounts.fixture]
        \\imap.server = "imaps://imap.gmail.com:993"
        \\imap.sasl.xoauth2.username = "old@example.invalid"
        \\imap.sasl.xoauth2.token.raw = "old-token"
    ;
    const updated =
        \\[accounts.fixture]
        \\imap.sasl.plain.username = "new@example.invalid"
        \\imap.sasl.plain.password.command = [
        \\  "/usr/bin/printf", # first argument
        \\  "%s\\n",
        \\  "test-secret",
        \\]
    ;
    const cfg: Config = .{ .documents = &.{ old, updated } };
    const account_value = (try cfg.account(arena, "fixture")).backend.imap;
    try std.testing.expectEqual(.plain, account_value.mechanism);
    try std.testing.expectEqualStrings("new@example.invalid", account_value.username);
    try std.testing.expectEqualStrings("test-secret", try account_value.credential.resolve(arena, std.testing.io));
    try std.testing.expectError(error.CredentialCommandFailed, (Credential{ .shell_command = "/usr/bin/false" }).resolve(arena, std.testing.io));
}
