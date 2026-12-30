const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const max_config_bytes = 1024 * 1024;

pub const Files = struct {
    imported_base: ?[]const u8 = null,
    imported_managed: ?[]const u8 = null,
    base: ?[]const u8,
    managed: ?[]const u8,
    destination: []const u8,

    pub fn paths(self: Files) [4]?[]const u8 {
        return .{ self.imported_base, self.imported_managed, self.base, self.managed };
    }

    pub fn empty(self: Files) bool {
        for (self.paths()) |path| if (path != null) return false;
        return true;
    }

    pub fn appendArgs(self: Files, arena: Allocator, argv: *std.ArrayList([]const u8)) !void {
        if (self.empty()) return error.NoAccountConfig;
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
    try std.testing.expect(fallback.imported_base != null);
    try std.testing.expect(std.mem.endsWith(u8, fallback.imported_base.?, "/.config/neverest/config.toml"));
    try std.testing.expect(fallback.imported_managed == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/neverest/cairn.toml", .data = "# managed\n" });
    const custom = try locate(arena, io, home, xdg, "neverest");
    try std.testing.expect(custom.imported_base == null);
    try std.testing.expect(custom.imported_managed != null);
    try std.testing.expect(std.mem.endsWith(u8, custom.imported_managed.?, "/xdg/neverest/cairn.toml"));
}

fn atDirectory(arena: Allocator, io: Io, directory: []const u8, tool: []const u8) !Files {
    const base = try std.fs.path.join(arena, &.{ directory, tool, "config.toml" });
    const managed = try std.fs.path.join(arena, &.{ directory, tool, "cairn.toml" });
    const base_kind = try fileKind(io, base);
    const managed_kind = try fileKind(io, managed);
    // Generated accounts live in a distinct file. The native CLIs support
    // repeated -c arguments and merge the files in order.
    return .{
        .base = if (base_kind != null) base else null,
        .managed = if (managed_kind != null) managed else null,
        .destination = managed,
    };
}

fn legacyLocate(arena: Allocator, io: Io, home: []const u8, xdg: []const u8, tool: []const u8) !Files {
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

fn nativeTool(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "himalaya") or std.mem.eql(u8, tool, "carillon");
}

fn cairnDirectory(arena: Allocator, home: []const u8, xdg: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(xdg)) return std.fs.path.join(arena, &.{ xdg, "cairn" });
    if (!std.fs.path.isAbsolute(home)) return error.NoAccountConfig;
    return std.fs.path.join(arena, &.{ home, ".config", "cairn" });
}

fn migrationMarker(arena: Allocator, files: Files) ![]const u8 {
    const directory = std.fs.path.dirname(files.destination) orelse return error.NoAccountConfig;
    return std.fs.path.join(arena, &.{ directory, ".legacy-imported" });
}

/// Neverest and Himalaya read the same ordered account documents. Legacy
/// owner settings remain readable until Cairn imports them privately.
pub fn locate(arena: Allocator, io: Io, home: []const u8, xdg: []const u8, tool: []const u8) !Files {
    const shared_mail = std.mem.eql(u8, tool, "himalaya") or std.mem.eql(u8, tool, "neverest");
    const native = if (shared_mail) "himalaya" else tool;
    if (!nativeTool(native)) return legacyLocate(arena, io, home, xdg, tool);
    const directory = try cairnDirectory(arena, home, xdg);
    var central = try atDirectory(arena, io, directory, native);
    if (central.base == null and central.managed == null and try fileKind(io, try migrationMarker(arena, central)) == null) {
        const legacy = try legacyLocate(arena, io, home, xdg, native);
        central.base = legacy.base;
        central.managed = legacy.managed;
    }
    if (shared_mail) {
        const paths = try ownerImportPaths(arena, central);
        if (try fileKind(io, paths.marker) != null) {
            const marker = try Io.Dir.cwd().readFileAlloc(io, paths.marker, arena, .limited(64));
            central.imported_base = if (try fileKind(io, paths.base) != null) paths.base else null;
            if (!std.mem.eql(u8, marker, "base-only\n")) central.imported_managed = if (try fileKind(io, paths.managed) != null) paths.managed else null;
        } else {
            const legacy = try legacyLocate(arena, io, home, xdg, "neverest");
            central.imported_base = legacy.base;
            central.imported_managed = legacy.managed;
        }
    }
    return central;
}

const OwnerImportPaths = struct { base: []const u8, managed: []const u8, marker: []const u8 };

fn ownerImportPaths(arena: Allocator, files: Files) !OwnerImportPaths {
    const directory = std.fs.path.dirname(files.destination) orelse return error.NoAccountConfig;
    return .{
        .base = try std.fs.path.join(arena, &.{ directory, "legacy-neverest.toml" }),
        .managed = try std.fs.path.join(arena, &.{ directory, "legacy-neverest-managed.toml" }),
        .marker = try std.fs.path.join(arena, &.{ directory, ".neverest-imported" }),
    };
}

fn copyPrivate(arena: Allocator, io: Io, original: ?[]const u8, destination: []const u8) !void {
    const path = original orelse return;
    if (try fileKind(io, destination) != null) return;
    const contents = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_config_bytes));
    var file = try Io.Dir.cwd().createFileAtomic(io, destination, .{ .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, contents);
    try file.file.sync(io);
    file.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

/// Import legacy files once, without changing or deleting the source files.
/// A marker prevents resurrecting a legacy configuration after the user
/// later removes a centrally managed account. Each copy is atomic and an
/// interrupted import is safe to retry.
pub fn migrateNative(arena: Allocator, io: Io, home: []const u8, xdg: []const u8, tool: []const u8) !void {
    if (!nativeTool(tool)) return;
    const root = try cairnDirectory(arena, home, xdg);
    const central = try atDirectory(arena, io, root, tool);
    const marker = try migrationMarker(arena, central);
    if (try fileKind(io, marker) != null) return;
    const legacy = try legacyLocate(arena, io, home, xdg, tool);
    const directory = std.fs.path.dirname(central.destination) orelse return error.NoAccountConfig;
    if (central.base == null and central.managed == null and legacy.base == null and legacy.managed == null) return;
    _ = try Io.Dir.cwd().createDirPathStatus(io, directory, .fromMode(0o700));
    const base = try std.fs.path.join(arena, &.{ directory, "config.toml" });
    try copyPrivate(arena, io, legacy.base, base);
    try copyPrivate(arena, io, legacy.managed, central.destination);
    const file = Io.Dir.createFileAbsolute(io, marker, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    defer file.close(io);
    try file.sync(io);
}

/// Preserve external owner configuration in the shared configuration folder.
/// Managed configuration can be regenerated from Cairn's account definitions.
pub fn migrateOwner(arena: Allocator, io: Io, home: []const u8, xdg: []const u8, regenerates_managed: bool) !void {
    const root = try cairnDirectory(arena, home, xdg);
    const central = try atDirectory(arena, io, root, "himalaya");
    const paths = try ownerImportPaths(arena, central);
    if (try fileKind(io, paths.marker) != null) return;
    const legacy = try legacyLocate(arena, io, home, xdg, "neverest");
    if (legacy.empty() and central.empty() and !regenerates_managed) return;
    const directory = std.fs.path.dirname(central.destination) orelse return error.NoAccountConfig;
    _ = try Io.Dir.cwd().createDirPathStatus(io, directory, .fromMode(0o700));
    try copyPrivate(arena, io, legacy.base, paths.base);
    if (!regenerates_managed) try copyPrivate(arena, io, legacy.managed, paths.managed);
    var marker = try Io.Dir.cwd().createFileAtomic(io, paths.marker, .{ .permissions = .fromMode(0o600) });
    defer marker.deinit(io);
    try marker.file.writeStreamingAll(io, if (regenerates_managed) "base-only\n" else "base-and-managed\n");
    try marker.file.sync(io);
    marker.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
}

test "Cairn imports legacy native configuration once and preserves its source" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const xdg = try std.fs.path.join(arena, &.{ home, "xdg" });
    for ([_][]const u8{ "himalaya", "carillon" }) |tool| {
        const dir = try std.fs.path.join(arena, &.{ "xdg", tool });
        try tmp.dir.createDirPath(io, dir);
        const old = try std.fs.path.join(arena, &.{ dir, "config.toml" });
        try tmp.dir.writeFile(io, .{ .sub_path = old, .data = "[accounts.legacy]\n" });
        const managed = try std.fs.path.join(arena, &.{ dir, "cairn.toml" });
        try tmp.dir.writeFile(io, .{ .sub_path = managed, .data = "[accounts.generated]\n" });
        try migrateNative(arena, io, home, xdg, tool);
        const files = try locate(arena, io, home, xdg, tool);
        const expected = try std.fs.path.join(arena, &.{ xdg, "cairn", tool, "config.toml" });
        try std.testing.expectEqualStrings(expected, files.base.?);
        try std.testing.expectEqualStrings("[accounts.legacy]\n", try Io.Dir.cwd().readFileAlloc(io, files.base.?, arena, .limited(256)));
        try std.testing.expectEqualStrings("[accounts.generated]\n", try Io.Dir.cwd().readFileAlloc(io, files.managed.?, arena, .limited(256)));
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast((try Io.Dir.cwd().statFile(io, files.base.?, .{})).permissions.toMode())) & 0o077);
        try std.testing.expectEqualStrings("[accounts.legacy]\n", try tmp.dir.readFileAlloc(io, old, arena, .limited(256)));
        try Io.Dir.cwd().deleteFile(io, files.base.?);
        try Io.Dir.cwd().deleteFile(io, files.managed.?);
        try migrateNative(arena, io, home, xdg, tool);
        const removed = try locate(arena, io, home, xdg, tool);
        try std.testing.expect(removed.base == null and removed.managed == null);
    }
}

test "Neverest and Himalaya load the same private legacy imports and shared overlay" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const xdg = try std.fs.path.join(arena, &.{ home, "xdg" });
    try tmp.dir.createDirPath(io, "xdg/neverest");
    try tmp.dir.createDirPath(io, "xdg/himalaya");
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/neverest/config.toml", .data = "[accounts.external]\nimap.server = 'imaps://localhost'\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/neverest/cairn.toml", .data = "[accounts.old-managed]\nstore.root = '/old'\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg/himalaya/config.toml", .data = "[accounts.external]\npimdir.root = '/shared'\n" });
    const before = try locate(arena, io, home, xdg, "neverest");
    const before_producer = try locate(arena, io, home, xdg, "himalaya");
    try std.testing.expectEqualStrings(before.imported_base.?, before_producer.imported_base.?);
    try std.testing.expectEqualStrings(before.base.?, before_producer.base.?);
    try migrateNative(arena, io, home, xdg, "himalaya");
    try migrateOwner(arena, io, home, xdg, true);
    const owner = try locate(arena, io, home, xdg, "neverest");
    const producer = try locate(arena, io, home, xdg, "himalaya");
    try std.testing.expectEqualStrings(owner.imported_base.?, producer.imported_base.?);
    try std.testing.expectEqualStrings(owner.base.?, producer.base.?);
    try std.testing.expectEqualStrings(owner.destination, producer.destination);
    try std.testing.expect(owner.imported_managed == null);
    try std.testing.expectEqualStrings("[accounts.external]\nimap.server = 'imaps://localhost'\n", try Io.Dir.cwd().readFileAlloc(io, owner.imported_base.?, arena, .limited(256)));
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast((try Io.Dir.cwd().statFile(io, owner.imported_base.?, .{})).permissions.toMode())) & 0o077);
    try Io.Dir.cwd().deleteFile(io, owner.imported_base.?);
    try migrateOwner(arena, io, home, xdg, true);
    try std.testing.expect((try locate(arena, io, home, xdg, "neverest")).imported_base == null);
    try std.testing.expectEqualStrings("[accounts.external]\nimap.server = 'imaps://localhost'\n", try tmp.dir.readFileAlloc(io, "xdg/neverest/config.toml", arena, .limited(256)));
}
