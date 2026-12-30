//! Gmail REST uses the shared Google credential and origin-bound HTTPS client.
const std = @import("std");
const himalaya = @import("himalaya");
const google = @import("google_http.zig");
const remote = @import("remote_http.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const base = "https://gmail.googleapis.com/gmail/v1";
pub const credential = "gmail.auth.token";
pub const Options = remote.Options;
pub const max_raw_json_bytes = himalaya.mail.max_message_bytes / 3 * 4 + remote.max_json_bytes;

pub const Client = struct {
    transport: remote.Client,
    user_base: []const u8,
    units_per_minute: u32,
    next_request: i96 = 0,

    pub fn init(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !Client {
        const user = config.string(arena, name, "gmail.user-id") orelse "me";
        const user_base = try std.fmt.allocPrint(arena, base ++ "/users/{s}", .{try remote.segment(arena, user)});
        const quota = if (config.raw(arena, name, "gmail.units-per-minute")) |value| std.fmt.parseInt(u32, value, 10) catch return error.InvalidConfig else 6000;
        if (quota == 0) return error.InvalidConfig;
        return .{ .transport = try google.init(gpa, arena, io, config, name, credential, base, options), .user_base = user_base, .units_per_minute = quota };
    }

    pub fn deinit(self: *Client) void {
        self.transport.deinit();
    }

    pub fn url(self: *const Client, arena: Allocator, comptime format: []const u8, args: anytype) ![]const u8 {
        return mem.concat(arena, u8, &.{ self.user_base, try std.fmt.allocPrint(arena, format, args) });
    }

    // Pace all requests in quota units across the session. Waiting uses
    // the same cancelable I/O backend as the network requests.
    fn pace(self: *Client, units: u32) !void {
        const io = self.transport.http_client.io;
        const now = Io.Clock.awake.now(io).nanoseconds;
        if (self.next_request > now) try Io.sleep(io, .fromNanoseconds(self.next_request - now), .awake);
        const interval = @max(@divTrunc(@as(i96, units) * 60 * std.time.ns_per_s, self.units_per_minute), @divTrunc(@as(i96, units) * std.time.ns_per_s, 200));
        self.next_request = Io.Clock.awake.now(io).nanoseconds + interval;
    }

    pub fn request(self: *Client, arena: Allocator, method: std.http.Method, address: []const u8, payload: ?remote.Payload, limit: usize, units: u32, handover: ?*remote.Handover) !remote.Response {
        try self.pace(units);
        return self.transport.requestMarked(arena, method, address, payload, limit, handover);
    }

    pub fn get(self: *Client, arena: Allocator, address: []const u8, units: u32) !remote.Response {
        return self.request(arena, .GET, address, null, remote.max_json_bytes, units, null);
    }
};

pub fn configured(config: himalaya.config.Config, arena: Allocator, name: []const u8) bool {
    return google.configured(config, arena, name, credential);
}

pub fn encodeRaw(arena: Allocator, raw: []const u8) ![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(raw.len)), raw);
}

pub fn decodeRaw(arena: Allocator, raw: []const u8) ![]const u8 {
    var compact: std.ArrayList(u8) = .empty;
    const input = if (mem.findAny(u8, raw, " \t\r\n") != null) blk: {
        for (raw) |byte| if (mem.findScalar(u8, " \t\r\n", byte) == null) try compact.append(arena, byte);
        break :blk compact.items;
    } else raw;
    const decoder = if (mem.endsWith(u8, input, "=")) std.base64.url_safe.Decoder else std.base64.url_safe_no_pad.Decoder;
    const size = try decoder.calcSizeForSlice(input);
    if (size > himalaya.mail.max_message_bytes) return error.MessageTooLarge;
    const result = try arena.alloc(u8, size);
    try decoder.decode(result, input);
    return result;
}

test "Gmail raw MIME accepts padded and unpadded base64url" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const raw = "\xf8\xff\r\nFixture";
    const encoded = try encodeRaw(arena, raw);
    try std.testing.expect(mem.findAny(u8, encoded, "+/=") == null);
    try std.testing.expectEqualStrings(raw, try decodeRaw(arena, encoded));
    try std.testing.expectEqualStrings("a", try decodeRaw(arena, "YQ==\r\n"));
}
