const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const max_config_bytes = 1024 * 1024;

pub const Files = struct {
    base: ?[]const u8,
    managed: ?[]const u8,
    destination: []const u8,

    pub fn paths(self: Files) [2]?[]const u8 {
        return .{ self.base, self.managed };
    }

    pub fn appendArgs(self: Files, arena: Allocator, argv: *std.ArrayList([]const u8)) !void {
        if (self.base == null and self.managed == null) return error.NoAccountConfig;
        for (self.paths()) |path| {
            if (path) |value| try argv.appendSlice(arena, &.{ "-c", value });
        }
    }

    pub fn withStaged(self: Files, path: []const u8) Files {
        var result = self;
        result.managed = path;
        return result;
    }
};

fn fileKind(io: Io, path: []const u8) !?Io.File.Kind {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.kind;
}

test "locate falls back from XDG_CONFIG_HOME to HOME and ignores dangling symlinks" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const xdg = try std.fs.path.join(arena, &.{ home, "xdg" });
    try tmp.dir.createDirPath(io, "xdg/neverest");
    try tmp.dir.symLink(io, "missing.toml", "xdg/neverest/config.toml", .{});
    try tmp.dir.createDirPath(io, ".config/neverest");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/neverest/config.toml", .data = "[accounts.gmail]\n" });

    const fallback = try locate(arena, io, home, xdg, "neverest");
    try std.testing.expect(fallback.base != null);
    try std.testing.expect(std.mem.endsWith(u8, fallback.base.?, "/.config/neverest/config.toml"));
    try std.testing.expect(fallback.managed == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/neverest/cairn.toml", .data = "# managed\n" });
    const custom = try locate(arena, io, home, xdg, "neverest");
    try std.testing.expect(custom.base == null);
    try std.testing.expect(custom.managed != null);
    try std.testing.expect(std.mem.endsWith(u8, custom.managed.?, "/xdg/neverest/cairn.toml"));
}

fn atDirectory(arena: Allocator, io: Io, directory: []const u8, tool: []const u8) !Files {
    const base = try std.fs.path.join(arena, &.{ directory, tool, "config.toml" });
    const managed = try std.fs.path.join(arena, &.{ directory, tool, "cairn.toml" });
    const base_kind = try fileKind(io, base);
    const managed_kind = try fileKind(io, managed);
    // Generated accounts live in a distinct file. The two embedded CLIs
    // support repeated -c arguments and merge the files in order.
    return .{
        .base = if (base_kind != null) base else null,
        .managed = if (managed_kind != null) managed else null,
        .destination = managed,
    };
}

pub fn locate(arena: Allocator, io: Io, home: []const u8, xdg: []const u8, tool: []const u8) !Files {
    const custom = if (std.fs.path.isAbsolute(xdg)) try atDirectory(arena, io, xdg, tool) else null;
    if (custom) |files| {
        if (files.base != null or files.managed != null) return files;
    }
    if (std.fs.path.isAbsolute(home)) {
        const home_config = try std.fs.path.join(arena, &.{ home, ".config" });
        const files = try atDirectory(arena, io, home_config, tool);
        if (files.base != null or files.managed != null) return files;
        return custom orelse files;
    }
    return custom orelse error.NoAccountConfig;
}
