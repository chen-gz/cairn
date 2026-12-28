const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

const filename = "api-token";
const directory_permissions: Io.File.Permissions = .fromMode(0o700);
const file_permissions: Io.File.Permissions = .fromMode(0o600);

fn requireOwnedType(fd: posix.fd_t, kind: u32) !void {
    const info = if (builtin.os.tag == .linux) blk: {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const result = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .TYPE = true }, &stat);
        if (linux.errno(result) != .SUCCESS or !stat.mask.UID or !stat.mask.TYPE)
            return error.TokenMetadataUnavailable;
        break :blk .{ .uid = stat.uid, .mode = stat.mode };
    } else blk: {
        var stat: std.c.Stat = undefined;
        if (std.c.fstat(fd, &stat) != 0) return error.TokenMetadataUnavailable;
        break :blk .{ .uid = stat.uid, .mode = stat.mode };
    };
    if (info.uid != std.c.getuid() or info.mode & posix.S.IFMT != kind)
        return error.UnsafeTokenStorage;
}

fn readExisting(arena: std.mem.Allocator, io: Io, dir: Io.Dir) !?[]const u8 {
    // Nonblocking open also avoids hanging if the path is a FIFO.
    const fd = posix.openatZ(dir.handle, filename, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    try requireOwnedType(fd, posix.S.IFREG);
    try file.setPermissions(io, file_permissions);

    var contents: [257]u8 = undefined;
    const len = try file.readPositionalAll(io, &contents, 0);
    if (len > 256) return error.InvalidToken;
    const token = std.mem.trim(u8, contents[0..len], " \t\r\n\x0b\x0c");
    if (token.len < 32) return error.InvalidToken;
    for (token) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_')
            return error.InvalidToken;
    }
    return try arena.dupe(u8, token);
}

/// The CLI and macOS App share this XDG configuration directory.
pub fn loadOrCreate(arena: std.mem.Allocator, io: Io, home: []const u8, xdg: []const u8) ![]const u8 {
    const path = if (std.fs.path.isAbsolute(xdg))
        try std.fs.path.join(arena, &.{ xdg, "cairn" })
    else blk: {
        if (!std.fs.path.isAbsolute(home)) return error.MissingHome;
        break :blk try std.fs.path.join(arena, &.{ home, ".config", "cairn" });
    };
    defer arena.free(path);
    const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{
        .permissions = directory_permissions,
        .open_options = .{ .follow_symlinks = false, .iterate = true },
    });
    defer dir.close(io);
    try requireOwnedType(dir.handle, posix.S.IFDIR);
    try dir.setPermissions(io, directory_permissions);

    if (try readExisting(arena, io, dir)) |token| return token;

    var random: [48]u8 = undefined;
    try io.randomSecure(&random);
    const token = std.fmt.bytesToHex(random[0..32].*, .lower);
    var name_buffer: [".api-token-".len + 32]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buffer, ".api-token-{s}", .{
        std.fmt.bytesToHex(random[32..48].*, .lower),
    }) catch unreachable;

    const file = try dir.createFile(io, name, .{
        .exclusive = true,
        .permissions = file_permissions,
    });
    defer dir.deleteFile(io, name) catch {};
    defer file.close(io);
    try file.setPermissions(io, file_permissions);
    try file.writeStreamingAll(io, &token);
    try file.sync(io);

    // Publish the complete token atomically, preserving any concurrent winner.
    dir.hardLink(name, dir, filename, io, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => return (try readExisting(arena, io, dir)) orelse error.InvalidToken,
        else => return err,
    };
    return try arena.dupe(u8, &token);
}
