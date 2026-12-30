//! Google REST authentication and opaque page/sync token query encoding.
const std = @import("std");
const carillon = @import("carillon");
const himalaya = @import("himalaya");
const remote = @import("remote_http.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Client = remote.Client;
pub const Options = remote.Options;
pub const Response = remote.Response;

pub fn init(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, comptime key: []const u8, base: []const u8, options: Options) !Client {
    const parsed: carillon.config.Config = .{ .documents = config.documents };
    const credential = try parsed.credential(arena, name, key);
    const token = try credential.resolve(arena, io);
    const authorization = try std.fmt.allocPrint(arena, "Bearer {s}", .{token});
    const origin = try remote.Origin.parse(arena, base);
    const source = comptime key[0..std.mem.findScalar(u8, key, '.').?];
    return remote.Client.init(gpa, arena, io, origin, authorization, try remote.configuredOptions(arena, config, name, source, options));
}

pub fn configured(config: himalaya.config.Config, arena: Allocator, name: []const u8, comptime key: []const u8) bool {
    return config.raw(arena, name, key ++ ".command") != null or config.raw(arena, name, key ++ ".raw") != null;
}

pub fn value(arena: Allocator, raw: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = raw }, .formatEscaped)});
}

pub fn appendQuery(writer: *Io.Writer, arena: Allocator, key: []const u8, optional: ?[]const u8) !void {
    if (optional) |raw| try writer.print("&{s}={s}", .{ key, try value(arena, raw) });
}

test "opaque Google page tokens are encoded without changing query structure" {
    const arena = std.testing.allocator;
    const escaped = try value(arena, "a+b/x&foreign=1");
    defer arena.free(escaped);
    try std.testing.expectEqualStrings("a%2Bb%2Fx%26foreign%3D1", escaped);
}
