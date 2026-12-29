//! File-based macOS Keychain items readable by the built-in security CLI.
//! Writes go through `/usr/bin/security -i` with hex-encoded secret bytes on
//! stdin so passwords never appear in argv/disk and items keep Apple's
//! `apple-tool:` partition instead of an ad-hoc `cdhash:` that breaks
//! `/usr/bin/security` and triggers repeated Keychain prompts on every sync.
const std = @import("std");
const process_stdin = @import("process_stdin.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const security_bin = "/usr/bin/security";
const command_timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };

const Ref = *const anyopaque;
const Index = isize;
const Status = i32;
const utf8: u32 = 0x08000100;
const not_found: Status = -25300;

const KeyCallbacks = extern struct {
    version: Index,
    retain: ?*const anyopaque,
    release: ?*const anyopaque,
    copy_description: ?*const anyopaque,
    equal: ?*const anyopaque,
    hash: ?*const anyopaque,
};

extern "c" var kCFTypeDictionaryKeyCallBacks: KeyCallbacks;
extern "c" var kCFTypeDictionaryValueCallBacks: extern struct {
    version: Index,
    retain: ?*const anyopaque,
    release: ?*const anyopaque,
    copy_description: ?*const anyopaque,
    equal: ?*const anyopaque,
};
extern "c" fn CFStringCreateWithBytes(?Ref, [*]const u8, Index, u32, u8) ?Ref;
extern "c" fn CFDictionaryCreate(?Ref, [*]const Ref, [*]const Ref, Index, *const KeyCallbacks, *const anyopaque) ?Ref;
extern "c" fn CFRelease(Ref) void;

extern "c" var kSecClass: Ref;
extern "c" var kSecClassGenericPassword: Ref;
extern "c" var kSecAttrAccount: Ref;
extern "c" var kSecAttrService: Ref;
extern "c" fn SecItemDelete(Ref) Status;

fn string(value: []const u8) !Ref {
    return CFStringCreateWithBytes(null, value.ptr, @intCast(value.len), utf8, 0) orelse error.CredentialStoreFailed;
}

fn dictionary(keys: []const Ref, values: []const Ref) !Ref {
    return CFDictionaryCreate(null, keys.ptr, values.ptr, @intCast(keys.len), &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse error.CredentialStoreFailed;
}

fn validateArg(value: []const u8) !void {
    if (value.len == 0) return error.CredentialStoreFailed;
    for (value) |c| {
        if (c < 0x20 or c == 0x7f) return error.CredentialStoreFailed;
    }
}

fn appendQuoted(out: *std.ArrayList(u8), arena: Allocator, value: []const u8) !void {
    try validateArg(value);
    try out.append(arena, '"');
    for (value) |c| {
        if (c == '"' or c == '\\') try out.append(arena, '\\');
        try out.append(arena, c);
    }
    try out.append(arena, '"');
}

fn appendHex(out: *std.ArrayList(u8), arena: Allocator, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    for (bytes) |b| {
        try out.append(arena, digits[b >> 4]);
        try out.append(arena, digits[b & 0x0f]);
    }
}

fn exitCode(result: std.process.RunResult) u8 {
    return switch (result.term) {
        .exited => |code| code,
        else => 255,
    };
}

fn addViaSecurity(arena: Allocator, io: Io, service: []const u8, account: []const u8, password: []const u8, keychain_path: ?[]const u8) !void {
    try validateArg(service);
    try validateArg(account);
    if (password.len == 0) return error.InvalidAppPassword;

    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, "add-generic-password -s ");
    try appendQuoted(&line, arena, service);
    try line.appendSlice(arena, " -a ");
    try appendQuoted(&line, arena, account);
    try line.appendSlice(arena, " -T " ++ security_bin ++ " -X ");
    try appendHex(&line, arena, password);
    if (keychain_path) |path| {
        try line.append(arena, ' ');
        try appendQuoted(&line, arena, path);
    }
    try line.append(arena, '\n');

    const result = process_stdin.run(arena, io, &.{ security_bin, "-i" }, line.items, command_timeout) catch return error.CredentialStoreFailed;
    if (exitCode(result) != 0) {
        if (std.mem.find(u8, result.stderr, "already exists") != null) return error.CredentialAlreadyExists;
        return error.CredentialStoreFailed;
    }
}

fn deleteViaSecurity(arena: Allocator, io: Io, service: []const u8, account: []const u8, keychain_path: ?[]const u8) !void {
    try validateArg(service);
    try validateArg(account);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ security_bin, "delete-generic-password", "-s", service, "-a", account });
    if (keychain_path) |path| try argv.append(arena, path);
    const result = std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = command_timeout,
    }) catch return error.CredentialStoreFailed;
    const code = exitCode(result);
    // Exit 44 is errSecItemNotFound from /usr/bin/security.
    if (code != 0 and code != 44) return error.CredentialStoreFailed;
}

pub fn save(arena: Allocator, io: Io, service: []const u8, account: []const u8, password: []const u8) !void {
    try addViaSecurity(arena, io, service, account, password, null);
}

/// Replace an existing item cleanly via delete + add through `/usr/bin/security -i`
/// (avoiding `-U -T` which triggers a "change access" prompt, and avoiding
/// `SecItemUpdate` from an ad-hoc-signed binary which poisons `partition_id`
/// with a `cdhash:` that breaks `/usr/bin/security`).
pub fn updateOrSave(arena: Allocator, io: Io, service: []const u8, account: []const u8, password: []const u8) !void {
    try deleteViaSecurity(arena, io, service, account, null);
    try addViaSecurity(arena, io, service, account, password, null);
}

pub fn remove(service: []const u8, account: []const u8) !void {
    const service_string = try string(service);
    defer CFRelease(service_string);
    const account_string = try string(account);
    defer CFRelease(account_string);
    const query = try dictionary(
        &.{ kSecClass, kSecAttrService, kSecAttrAccount },
        &.{ kSecClassGenericPassword, service_string, account_string },
    );
    defer CFRelease(query);
    switch (SecItemDelete(query)) {
        0, not_found => {},
        else => return error.CredentialStoreFailed,
    }
}

test "security -i creates and rotates a temporary Keychain item without prompts or cdhash" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "fixture.keychain-db" });
    const unlock = "fixture-keychain-unlock";

    const create = try std.process.run(arena, io, .{
        .argv = &.{ security_bin, "create-keychain", "-p", unlock, path },
        .timeout = command_timeout,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    if (exitCode(create) != 0) return error.SkipZigTest;
    const unlock_res = try std.process.run(arena, io, .{
        .argv = &.{ security_bin, "unlock-keychain", "-p", unlock, path },
        .timeout = command_timeout,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    if (exitCode(unlock_res) != 0) return error.SkipZigTest;

    const first_pw = "p@ss 'with' \"quotes\" \\ & space";
    try addViaSecurity(arena, io, "com.cairn.fixture", "o'neil@example.com", first_pw, path);
    const read1 = try std.process.run(arena, io, .{
        .argv = &.{ security_bin, "find-generic-password", "-s", "com.cairn.fixture", "-a", "o'neil@example.com", "-w", path },
        .timeout = command_timeout,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    try std.testing.expectEqual(@as(u8, 0), exitCode(read1));
    try std.testing.expectEqualStrings(first_pw, std.mem.trim(u8, read1.stdout, "\r\n"));

    try deleteViaSecurity(arena, io, "com.cairn.fixture", "o'neil@example.com", path);
    try addViaSecurity(arena, io, "com.cairn.fixture", "o'neil@example.com", "rotated-password", path);
    const read2 = try std.process.run(arena, io, .{
        .argv = &.{ security_bin, "find-generic-password", "-s", "com.cairn.fixture", "-a", "o'neil@example.com", "-w", path },
        .timeout = command_timeout,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    try std.testing.expectEqual(@as(u8, 0), exitCode(read2));
    try std.testing.expectEqualStrings("rotated-password", std.mem.trim(u8, read2.stdout, "\r\n"));

    // Verify metadata (without -d) has no cdhash partition poisoning.
    const dump = try std.process.run(arena, io, .{
        .argv = &.{ security_bin, "dump-keychain", "-a", path },
        .timeout = command_timeout,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4096),
    });
    try std.testing.expect(std.mem.find(u8, dump.stdout, "cdhash:") == null);
    try std.testing.expect(std.mem.find(u8, dump.stdout, "/usr/bin/security") != null);
}
