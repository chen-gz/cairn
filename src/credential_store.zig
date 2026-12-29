const std = @import("std");
const builtin = @import("builtin");
const config = @import("cairn_config.zig");
const process_stdin = @import("process_stdin.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const private_file: Io.File.Permissions = .fromMode(0o600);
const private_dir: Io.File.Permissions = .fromMode(0o700);
const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };

pub const Mode = enum { platform, private_file };

pub const Saved = union(enum) {
    keyring: config.Keyring,
    file: []const u8,

    pub fn remove(self: Saved, arena: Allocator, io: Io) void {
        switch (self) {
            .file => |path| Io.Dir.cwd().deleteFile(io, path) catch {},
            .keyring => |reference| switch (builtin.os.tag) {
                .macos => @import("macos_keychain.zig").remove(reference.service, reference.account) catch {},
                .linux => {
                    const result = std.process.run(arena, io, .{
                        .argv = &.{ "secret-tool", "clear", "service", reference.service, "account", reference.account },
                        .stdout_limit = .limited(4096),
                        .stderr_limit = .limited(4096),
                        .timeout = timeout,
                    }) catch return;
                    _ = result;
                },
                else => {},
            },
        }
    }
};

pub fn shellQuote(arena: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return error.InvalidAppPassword;
    var quoted: std.ArrayList(u8) = .empty;
    try quoted.append(arena, '\'');
    for (raw) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidAppPassword;
        if (c == '\'') {
            try quoted.appendSlice(arena, "'\\''");
        } else try quoted.append(arena, c);
    }
    try quoted.append(arena, '\'');
    return quoted.items;
}

/// Resolve the same logical reference against the platform's password store.
pub fn keyringCommand(arena: Allocator, reference: config.Keyring, os: std.Target.Os.Tag) ![]const u8 {
    const service = try shellQuote(arena, reference.service);
    const account = try shellQuote(arena, reference.account);
    return switch (os) {
        .macos => std.fmt.allocPrint(arena, "/usr/bin/security find-generic-password -s {s} -a {s} -w", .{ service, account }),
        .linux => std.fmt.allocPrint(arena, "secret-tool lookup service {s} account {s}", .{ service, account }),
        else => error.CredentialStoreUnavailable,
    };
}

pub fn fileCommand(arena: Allocator, path: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return error.SetupConfigInvalid;
    return std.fmt.allocPrint(arena, "cat {s}", .{try shellQuote(arena, path)});
}

fn unavailable(stderr: []const u8) bool {
    if (std.mem.find(u8, stderr, "org.freedesktop.secrets") != null and
        std.mem.find(u8, stderr, "was not provided") != null) return true;
    for ([_][]const u8{
        "org.freedesktop.DBus.Error.ServiceUnknown",
        "org.freedesktop.DBus.Error.NameHasNoOwner",
        "Cannot autolaunch D-Bus",
        "Failed to connect to the bus",
        "Failed to connect to bus",
        "Could not connect: No such file or directory",
    }) |message| {
        if (std.mem.find(u8, stderr, message) != null) return true;
    }
    return false;
}

fn storeLinux(arena: Allocator, io: Io, tool: []const u8, reference: config.Keyring, password: []const u8) !bool {
    const result = process_stdin.run(
        arena,
        io,
        &.{ tool, "store", "--label=Cairn mail account", "service", reference.service, "account", reference.account },
        password,
        timeout,
    ) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return error.CredentialStoreFailed,
    };
    if (result.term == .exited and result.term.exited == 0) return true;
    // Only use a file when there is no Secret Service. A locked keyring,
    // denied prompt or other failure is reported rather than bypassed.
    if (unavailable(result.stderr)) return false;
    return error.CredentialStoreFailed;
}

fn saveFile(arena: Allocator, io: Io, root: []const u8, password: []const u8) !Saved {
    const dir = try std.fs.path.join(arena, &.{ root, "credentials" });
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir, private_dir);
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const path = try std.fmt.allocPrint(arena, "{s}/{s}.password", .{ dir, std.fmt.bytesToHex(random, .lower) });
    const file = try Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = private_file });
    errdefer Io.Dir.cwd().deleteFile(io, path) catch {};
    defer file.close(io);
    try file.setPermissions(io, private_file);
    try file.writeStreamingAll(io, password);
    try file.sync(io);
    return .{ .file = path };
}

pub fn platformStoreName() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "keychain",
        .linux => "keyring",
        else => "unsupported",
    };
}

fn splitShellWords(arena: Allocator, command: []const u8) ?[]const []const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < command.len) {
        while (i < command.len and (command[i] == ' ' or command[i] == '\t')) i += 1;
        if (i >= command.len) break;
        var word: std.ArrayList(u8) = .empty;
        while (i < command.len and command[i] != ' ' and command[i] != '\t') {
            const c = command[i];
            if (c == '\'') {
                i += 1;
                while (i < command.len and command[i] != '\'') : (i += 1) {
                    word.append(arena, command[i]) catch return null;
                }
                if (i >= command.len) return null;
                i += 1;
            } else if (c == '"') {
                i += 1;
                while (i < command.len and command[i] != '"') : (i += 1) {
                    const ch = command[i];
                    // Reject expansions inside double quotes so arbitrary commands
                    // are never misclassified as static keyring lookups.
                    if (ch == '$' or ch == '`' or ch == '\n' or ch == '\r') return null;
                    if (ch == '\\' and i + 1 < command.len) {
                        i += 1;
                        word.append(arena, command[i]) catch return null;
                    } else {
                        word.append(arena, ch) catch return null;
                    }
                }
                if (i >= command.len) return null;
                i += 1;
            } else if (c == '\\' and i + 1 < command.len) {
                i += 1;
                const ch = command[i];
                if (ch == '\n' or ch == '\r') return null;
                word.append(arena, ch) catch return null;
                i += 1;
            } else {
                // Reject shell operators and expansions outside quotes.
                if (std.mem.findScalar(u8, ";|&<>()$`\r\n", c) != null) return null;
                word.append(arena, c) catch return null;
                i += 1;
            }
        }
        tokens.append(arena, word.items) catch return null;
    }
    return tokens.items;
}

/// Extract a keyring `{ service, account }` reference from a Neverest
/// `password.command` when it is a plain `security find-generic-password`
/// or `secret-tool lookup` invocation.
pub fn parseKeyringCommand(arena: Allocator, command: []const u8) ?config.Keyring {
    const tokens = splitShellWords(arena, command) orelse return null;
    if (tokens.len < 4) return null;
    if ((std.mem.eql(u8, tokens[0], "/usr/bin/security") or std.mem.eql(u8, tokens[0], "security")) and
        std.mem.eql(u8, tokens[1], "find-generic-password"))
    {
        var service: ?[]const u8 = null;
        var account: ?[]const u8 = null;
        var want_password = false;
        var i: usize = 2;
        while (i < tokens.len) : (i += 1) {
            const tok = tokens[i];
            if (std.mem.eql(u8, tok, "-s")) {
                i += 1;
                if (i >= tokens.len or service != null) return null;
                service = tokens[i];
            } else if (std.mem.eql(u8, tok, "-a")) {
                i += 1;
                if (i >= tokens.len or account != null) return null;
                account = tokens[i];
            } else if (std.mem.eql(u8, tok, "-w")) {
                want_password = true;
            } else {
                return null;
            }
        }
        if (want_password and service != null and account != null and service.?.len > 0 and account.?.len > 0) {
            return .{ .service = service.?, .account = account.? };
        }
        return null;
    }
    if ((std.mem.eql(u8, tokens[0], "secret-tool") or std.mem.eql(u8, tokens[0], "/usr/bin/secret-tool")) and
        std.mem.eql(u8, tokens[1], "lookup"))
    {
        if (tokens.len != 6) return null;
        var service: ?[]const u8 = null;
        var account: ?[]const u8 = null;
        var i: usize = 2;
        while (i + 1 < tokens.len) : (i += 2) {
            if (std.mem.eql(u8, tokens[i], "service") and service == null) {
                service = tokens[i + 1];
            } else if (std.mem.eql(u8, tokens[i], "account") and account == null) {
                account = tokens[i + 1];
            } else {
                return null;
            }
        }
        if (service != null and account != null and service.?.len > 0 and account.?.len > 0) {
            return .{ .service = service.?, .account = account.? };
        }
    }
    return null;
}

/// Update an existing keyring entry directly in macOS Keychain or Linux Secret
/// Service. Never falls back to writing a plaintext file.
pub fn updateKeyring(arena: Allocator, io: Io, reference: config.Keyring, password: []const u8) !void {
    switch (builtin.os.tag) {
        .macos => try @import("macos_keychain.zig").updateOrSave(arena, io, reference.service, reference.account, password),
        .linux => {
            if (!try storeLinux(arena, io, "secret-tool", reference, password)) {
                return error.CredentialStoreUnavailable;
            }
        },
        else => return error.CredentialStoreUnavailable,
    }
}

/// Read a single keyring item without logging its contents or invoking a shell.
pub fn readKeyring(arena: Allocator, io: Io, reference: config.Keyring) !?[]const u8 {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "/usr/bin/security", "find-generic-password", "-s", reference.service, "-a", reference.account, "-w" },
        .linux => &.{ "secret-tool", "lookup", "service", reference.service, "account", reference.account },
        else => return null,
    };
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(128 * 1024),
        .stderr_limit = .limited(4096),
        .timeout = timeout,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.CredentialStoreFailed,
    };
    if (result.term == .exited and result.term.exited == 0) return std.mem.trimEnd(u8, result.stdout, "\r\n");
    // A missing keyring entry is different from denied access.
    if (builtin.os.tag == .macos and (result.term == .exited and result.term.exited == 44 or std.mem.find(u8, result.stderr, "could not be found") != null)) return null;
    if (builtin.os.tag == .linux and (result.stderr.len == 0 or unavailable(result.stderr))) return null;
    return error.CredentialStoreFailed;
}

/// Store a managed credential under a stable platform keyring reference.
/// Linux systems without a secret service may use the caller's private file.
pub fn storeManagedKeyring(arena: Allocator, io: Io, reference: config.Keyring, value: []const u8) !bool {
    switch (builtin.os.tag) {
        .macos => {
            try updateKeyring(arena, io, reference, value);
            return true;
        },
        .linux => return storeLinux(arena, io, "secret-tool", reference, value),
        else => return false,
    }
}

pub fn save(arena: Allocator, io: Io, root: []const u8, provider: config.Provider, email: []const u8, password: []const u8, mode: Mode) !Saved {
    if (mode == .private_file) return saveFile(arena, io, root, password);
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const reference: config.Keyring = .{
        .service = try std.fmt.allocPrint(arena, "com.cairn.mail.{s}.{s}", .{ @tagName(provider), std.fmt.bytesToHex(random, .lower) }),
        .account = email,
    };
    switch (builtin.os.tag) {
        .macos => {
            try @import("macos_keychain.zig").save(arena, io, reference.service, reference.account, password);
            return .{ .keyring = reference };
        },
        .linux => if (try storeLinux(arena, io, "secret-tool", reference, password)) return .{ .keyring = reference },
        else => {},
    }
    return saveFile(arena, io, root, password);
}

test "keyring commands use the platform and quote untrusted arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reference: config.Keyring = .{ .service = "mail secret", .account = "o'neil@example.com" };
    try std.testing.expectEqualStrings("/usr/bin/security find-generic-password -s 'mail secret' -a 'o'\\''neil@example.com' -w", try keyringCommand(arena, reference, .macos));
    try std.testing.expectEqualStrings("secret-tool lookup service 'mail secret' account 'o'\\''neil@example.com'", try keyringCommand(arena, reference, .linux));
    try std.testing.expectEqualStrings("cat '/run/secrets/mail password'", try fileCommand(arena, "/run/secrets/mail password"));
    try std.testing.expect(!unavailable("User dismissed prompt"));
    try std.testing.expect(unavailable("org.freedesktop.DBus.Error.ServiceUnknown"));
    try std.testing.expect(unavailable("The name 'org.freedesktop.secrets' was not provided by any .service files"));

    const parsed_mac = parseKeyringCommand(arena, "/usr/bin/security find-generic-password -s himalaya-mail-password -a gmail -w").?;
    try std.testing.expectEqualStrings("himalaya-mail-password", parsed_mac.service);
    try std.testing.expectEqualStrings("gmail", parsed_mac.account);
    const parsed_quoted = parseKeyringCommand(arena, try keyringCommand(arena, reference, .macos)).?;
    try std.testing.expectEqualStrings(reference.service, parsed_quoted.service);
    try std.testing.expectEqualStrings(reference.account, parsed_quoted.account);
    const parsed_linux = parseKeyringCommand(arena, try keyringCommand(arena, reference, .linux)).?;
    try std.testing.expectEqualStrings(reference.service, parsed_linux.service);
    try std.testing.expectEqualStrings(reference.account, parsed_linux.account);
    try std.testing.expect(parseKeyringCommand(arena, "/usr/bin/security find-generic-password -s svc -a acc -w; echo hi") == null);
    try std.testing.expect(parseKeyringCommand(arena, "/usr/bin/security find-generic-password -s \"$(whoami)\" -a acc -w") == null);
    try std.testing.expect(parseKeyringCommand(arena, "/usr/bin/security find-generic-password -s svc -a acc") == null);
    try std.testing.expect(parseKeyringCommand(arena, "cat /run/secrets/mail-password") == null);
}

test "Linux Secret Service receives the password through stdin" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "mock-secret-tool" });
    const script =
        \\#!/bin/sh
        \\[ "$1" = "store" ] && [ "$3" = "service" ] && [ "$4" = "fixture-service" ] && [ "$5" = "account" ] && [ "$6" = "fixture@example.com" ] || exit 1
        \\[ "$(cat)" = "fixture-password" ] || exit 1
        \\exit 0
        \\
    ;
    const file = try tmp.dir.createFile(io, "mock-secret-tool", .{ .permissions = .fromMode(0o700) });
    try file.writeStreamingAll(io, script);
    file.close(io);
    const reference: config.Keyring = .{ .service = "fixture-service", .account = "fixture@example.com" };
    try std.testing.expect(try storeLinux(arena, io, path, reference, "fixture-password"));
    try std.testing.expect(!try storeLinux(arena, io, "/nonexistent/cairn-secret-tool", reference, "fixture-password"));
}
