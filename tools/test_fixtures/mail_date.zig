//! Read the Date header of a synthetic MIME message for fixture responses.
const std = @import("std");
const himalaya = @import("himalaya");

pub fn header(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const headers = try himalaya.mime.parseHeaders(arena, himalaya.mime.splitHeaderAndBody(raw).headers);
    return himalaya.mime.findHeader(headers, "Date");
}

pub fn instant(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const value = (try header(arena, raw)) orelse return null;
    return himalaya.mail.dateInstant(arena, value);
}
