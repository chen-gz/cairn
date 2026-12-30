//! Microsoft Graph authentication and resource validation atop the shared
//! HTTPS transport. Graph paging links remain confined to their resource.
const std = @import("std");
const carillon = @import("carillon");
const himalaya = @import("himalaya");
const remote = @import("remote_http.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const http = std.http;

pub const base = "https://graph.microsoft.com/v1.0";
pub const max_json_bytes = remote.max_json_bytes;
pub const Options = remote.Options;
pub const Payload = remote.Payload;
pub const Handover = remote.Handover;

pub const Response = struct {
    status: u16,
    body: []const u8,

    pub fn expect(self: Response, expected: u16) !void {
        if (self.status == expected) return;
        return switch (self.status) {
            401 => error.GraphAuthenticationFailed,
            403 => error.GraphPermissionDenied,
            404 => error.GraphNotFound,
            410 => error.GraphCursorExpired,
            429 => error.GraphRateLimited,
            500...599 => error.GraphServerFailure,
            else => error.GraphRequestRejected,
        };
    }

    pub fn json(self: Response, comptime T: type, arena: Allocator) !T {
        return (remote.Response{ .status = self.status, .body = self.body }).json(T, arena);
    }
};

pub const Client = struct {
    transport: remote.Client,
    user_base: []const u8,

    pub fn init(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !Client {
        const parsed: carillon.config.Config = .{ .documents = config.documents };
        const credential = try parsed.credential(arena, name, "msgraph.auth.token");
        const token = try credential.resolve(arena, io);
        const user = config.string(arena, name, "msgraph.user-id") orelse "me";
        const user_base = if (mem.eql(u8, user, "me"))
            base ++ "/me"
        else
            try std.fmt.allocPrint(arena, base ++ "/users/{s}", .{try segment(arena, user)});
        const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{token});
        const origin = try remote.Origin.parse(arena, base);
        return .{ .transport = try remote.Client.init(gpa, arena, io, origin, bearer, try remote.configuredOptions(arena, config, name, "msgraph", options)), .user_base = user_base };
    }

    pub fn deinit(self: *Client) void {
        self.transport.deinit();
    }

    pub fn url(self: *const Client, arena: Allocator, comptime format: []const u8, args: anytype) ![]const u8 {
        const suffix = try std.fmt.allocPrint(arena, format, args);
        return mem.concat(arena, u8, &.{ self.user_base, suffix });
    }

    pub fn request(self: *Client, arena: Allocator, method: http.Method, url_value: []const u8, payload: ?Payload, limit: usize) !Response {
        return self.requestMarked(arena, method, url_value, payload, limit, null);
    }

    pub fn requestMarked(self: *Client, arena: Allocator, method: http.Method, url_value: []const u8, payload: ?Payload, limit: usize, handover: ?*Handover) !Response {
        _ = try checkedUri(arena, url_value);
        const response = try self.transport.requestMarked(arena, method, url_value, payload, limit, handover);
        return .{ .status = response.status, .body = response.body };
    }

    pub fn get(self: *Client, arena: Allocator, url_value: []const u8) !Response {
        return self.request(arena, .GET, url_value, null, max_json_bytes);
    }
};

pub fn segment(arena: Allocator, raw: []const u8) ![]const u8 {
    return remote.segment(arena, raw) catch |err| switch (err) {
        error.InvalidRemoteIdentifier => error.InvalidGraphIdentifier,
        else => return err,
    };
}

pub fn checkedUri(arena: Allocator, value: []const u8) !std.Uri {
    if (value.len > 64 * 1024) return error.InvalidGraphLink;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\') return error.InvalidGraphLink;
    const uri = std.Uri.parse(value) catch return error.InvalidGraphLink;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null or uri.fragment != null or (uri.port orelse 443) != 443) return error.InvalidGraphLink;
    const host = try (uri.host orelse return error.InvalidGraphLink).toRawMaybeAlloc(arena);
    if (!std.ascii.eqlIgnoreCase(host, "graph.microsoft.com")) return error.InvalidGraphLink;
    const path = try uri.path.toRawMaybeAlloc(arena);
    if (!mem.startsWith(u8, path, "/v1.0/") or mem.findAny(u8, path, "\\\x00\r\n") != null) return error.InvalidGraphLink;
    return uri;
}

/// Graph paging URLs are opaque, but their resource must remain the same.
/// Never follow an expired, corrupted or cross-folder cursor with a bearer.
pub fn sameResource(arena: Allocator, expected: []const u8, candidate: []const u8) !void {
    const first = try checkedUri(arena, expected);
    const next = try checkedUri(arena, candidate);
    if (!mem.eql(u8, try first.path.toRawMaybeAlloc(arena), try next.path.toRawMaybeAlloc(arena))) return error.InvalidGraphLink;
    if (next.query == null) return error.InvalidGraphLink;
}

pub fn mimePayload(arena: Allocator, raw: []const u8) !Payload {
    const encoder = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(raw.len));
    return .{ .bytes = encoder.encode(encoded, raw), .content_type = "text/plain" };
}

test "Graph links stay on their authenticated resource" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const url = base ++ "/me/mailFolders/a%2Fb/messages/delta";
    try sameResource(arena, url, url ++ "?$deltatoken=opaque");
    try std.testing.expectEqualStrings("A%2FB%25%40", try segment(arena, "A/B%@"));
    try std.testing.expectError(error.InvalidGraphLink, sameResource(arena, url, base ++ "/me/mailFolders/other/messages/delta?$deltatoken=x"));
    try std.testing.expectError(error.InvalidGraphLink, checkedUri(arena, "https://graph.microsoft.com.evil.invalid/v1.0/me"));
    try std.testing.expectError(error.InvalidGraphLink, checkedUri(arena, "https://graph.microsoft.com@evil.invalid/v1.0/me"));
    try std.testing.expectError(error.InvalidGraphLink, checkedUri(arena, "http://graph.microsoft.com/v1.0/me"));
}
