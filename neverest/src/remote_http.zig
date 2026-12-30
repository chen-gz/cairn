//! Shared authenticated HTTP transport for synchronization connectors.
//! Each client is bound to one validated credential origin.
const std = @import("std");
const carillon = @import("carillon");
const himalaya = @import("himalaya");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const http = std.http;

pub const max_json_bytes = 8 * 1024 * 1024;

pub const Options = struct {
    environ: ?*const std.process.Environ.Map = null,
    https_proxy: ?*http.Client.Proxy = null,
    http_proxy: ?*http.Client.Proxy = null,
    extra_ca: ?[]const u8 = null,
};

/// Load the existing per-source proxy and additional CA options. The
/// source-specific settings take precedence over inherited environment values.
pub fn configuredOptions(arena: Allocator, config: himalaya.config.Config, name: []const u8, comptime source: []const u8, inherited: Options) !Options {
    var options = inherited;
    if (config.string(arena, name, source ++ ".proxy.url")) |value| {
        const uri = std.Uri.parse(value) catch return error.InvalidRemoteProxy;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or uri.query != null or uri.fragment != null) return error.UnsupportedRemoteProxyProtocol;
        const path = try uri.path.toRawMaybeAlloc(arena);
        if (path.len != 0 and !mem.eql(u8, path, "/")) return error.InvalidRemoteProxy;
        const host = try (uri.host orelse return error.InvalidRemoteProxy).toRawMaybeAlloc(arena);
        if (host.len == 0) return error.InvalidRemoteProxy;
        const authorization = if (uri.user != null or uri.password != null) blk: {
            const basic = http.Client.basic_authorization;
            const buffer = try arena.alloc(u8, basic.valueLengthFromUri(uri));
            break :blk basic.value(uri, buffer);
        } else null;
        const proxy = try arena.create(http.Client.Proxy);
        proxy.* = .{ .protocol = .plain, .host = .{ .bytes = host }, .authorization = authorization, .port = uri.port orelse 80, .supports_connect = true };
        options.https_proxy = proxy;
        options.http_proxy = proxy;
    }
    if (config.string(arena, name, source ++ ".tls.cert")) |value| {
        const path = if (mem.startsWith(u8, value, "~/")) try std.fs.path.join(arena, &.{ config.home, value[2..] }) else value;
        if (!std.fs.path.isAbsolute(path)) return error.InvalidRemoteCertificatePath;
        options.extra_ca = path;
    }
    return options;
}

pub const Payload = struct {
    bytes: []const u8,
    content_type: []const u8,
};

/// Persist a non-idempotent request's hold after the authenticated
/// connection is ready to transmit. The timeout task is joined before
/// its caller reads the outcome, including on cancellation.
pub const Handover = struct {
    context: *anyopaque,
    mark: *const fn (*anyopaque) anyerror!void,
    started: bool = false,
    mark_error: ?anyerror = null,

    fn begin(self: *Handover) !void {
        self.mark(self.context) catch |err| {
            self.mark_error = err;
            return err;
        };
        self.started = true;
    }
};

pub const Response = struct {
    status: u16,
    body: []const u8,
    headers: []const http.Header = &.{},

    pub fn header(self: Response, name: []const u8) ?[]const u8 {
        for (self.headers) |entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
        return null;
    }

    pub fn expect(self: Response, expected: u16) !void {
        if (self.status == expected) return;
        return switch (self.status) {
            401 => error.RemoteAuthenticationFailed,
            403 => error.RemotePermissionDenied,
            404 => error.RemoteNotFound,
            410 => error.RemoteCursorExpired,
            429 => error.RemoteRateLimited,
            500...599 => error.RemoteServerFailure,
            else => error.RemoteRequestRejected,
        };
    }

    pub fn json(self: Response, comptime T: type, arena: Allocator) !T {
        return std.json.parseFromSliceLeaky(T, arena, self.body, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
    }
};

pub const Origin = struct {
    host: []const u8,
    port: u16 = 443,
    secure: bool = true,

    pub fn parse(arena: Allocator, value: []const u8) !Origin {
        return fromUri(arena, try checkedUri(arena, value, false));
    }

    /// DAV also allows an explicitly configured HTTP server on a trusted
    /// network. Other connectors keep their required HTTPS origin.
    pub fn parseDav(arena: Allocator, value: []const u8) !Origin {
        return fromUri(arena, try checkedUri(arena, value, true));
    }

    fn fromUri(arena: Allocator, uri: std.Uri) !Origin {
        const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        return .{ .host = try (uri.host orelse return error.InvalidRemoteLink).toRawMaybeAlloc(arena), .port = uri.port orelse (if (secure) @as(u16, 443) else 80), .secure = secure };
    }

    pub fn check(self: Origin, arena: Allocator, value: []const u8) !std.Uri {
        const uri = try checkedUri(arena, value, !self.secure);
        if (!self.eql(try fromUri(arena, uri))) return error.InvalidRemoteLink;
        return uri;
    }

    pub fn eql(self: Origin, other: Origin) bool {
        return self.secure == other.secure and self.port == other.port and std.ascii.eqlIgnoreCase(self.host, other.host);
    }
};

pub const Client = struct {
    http_client: http.Client,
    proxy: ?*http.Client.Proxy,
    authorization: []const u8,
    origin: Origin,

    pub fn init(gpa: Allocator, arena: Allocator, io: Io, origin: Origin, authorization: []const u8, options: Options) !Client {
        if (!safeHeaderValue(authorization)) return error.InvalidRemoteCredential;
        var client: http.Client = .{ .allocator = gpa, .io = io, .https_proxy = options.https_proxy, .http_proxy = options.http_proxy };
        errdefer client.deinit();
        if (options.environ) |environ| try client.initDefaultProxies(arena, environ);
        // Zig's HTTP CONNECT path returns the underlying proxy connection
        // without establishing TLS to the target. Own the authenticated
        // tunnel explicitly instead of letting a request fall back to it.
        const proxy = if (origin.secure) client.https_proxy else client.http_proxy;
        client.https_proxy = null;
        client.http_proxy = null;
        if (origin.secure and (proxy != null or options.extra_ca != null)) {
            const now = Io.Clock.real.now(io);
            try client.ca_bundle.rescan(gpa, io, now);
            if (options.extra_ca) |path| try client.ca_bundle.addCertsFromFilePathAbsolute(gpa, io, now, path);
            client.now = now;
        }
        return .{ .http_client = client, .proxy = proxy, .authorization = authorization, .origin = origin };
    }

    pub fn deinit(self: *Client) void {
        self.http_client.deinit();
    }

    pub fn request(self: *Client, arena: Allocator, method: http.Method, url_value: []const u8, payload: ?Payload, limit: usize) !Response {
        return self.requestMarked(arena, method, url_value, payload, limit, null);
    }

    pub fn requestMarked(self: *Client, arena: Allocator, method: http.Method, url_value: []const u8, payload: ?Payload, limit: usize, handover: ?*Handover) !Response {
        const uri = try self.origin.check(arena, url_value);
        return carillon.timeout.run(Response, self.http_client.io, 60, perform, .{ self, arena, method, uri, payload, limit, handover });
    }

    /// WebDAV requires extension methods and request headers which are not
    /// represented by std.http.Method. Use the same TLS/proxy connection
    /// and HTTP response reader as the standard tunneled requests.
    pub fn requestRaw(self: *Client, arena: Allocator, method: []const u8, url_value: []const u8, payload: ?Payload, headers: []const http.Header, limit: usize, read_errors: bool, handover: ?*Handover) !Response {
        if (method.len == 0) return error.InvalidRemoteMethod;
        for (method) |byte| if (!std.ascii.isUpper(byte) and byte != '-') return error.InvalidRemoteMethod;
        if (payload) |body| if (!safeHeaderValue(body.content_type)) return error.InvalidRemoteHeader;
        for (headers) |header| {
            if (header.name.len == 0 or !safeHeaderValue(header.value)) return error.InvalidRemoteHeader;
            for (header.name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.InvalidRemoteHeader;
            for ([_][]const u8{ "Host", "Authorization", "Proxy-Authorization", "Content-Length", "Transfer-Encoding", "Connection", "Content-Type", "Accept-Encoding" }) |reserved| {
                if (std.ascii.eqlIgnoreCase(header.name, reserved)) return error.InvalidRemoteHeader;
            }
        }
        const uri = try self.origin.check(arena, url_value);
        return carillon.timeout.run(Response, self.http_client.io, 60, performRaw, .{ self, arena, method, uri, payload, headers, limit, true, read_errors, handover });
    }

    fn perform(self: *Client, arena: Allocator, method: http.Method, uri: std.Uri, payload: ?Payload, limit: usize, handover: ?*Handover) !Response {
        if (self.proxy != null) return self.performRaw(arena, @tagName(method), uri, payload, &.{}, limit, false, false, handover);
        var req = try self.http_client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = if (self.authorization.len != 0) .{ .override = self.authorization } else .omit,
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = if (payload) |body| &.{.{ .name = "content-type", .value = body.content_type }} else &.{},
        });
        defer req.deinit();
        if (handover) |guard| try guard.begin();
        if (payload) |body| {
            req.transfer_encoding = .{ .content_length = body.bytes.len };
            var send = try req.sendBodyUnflushed(&.{});
            try send.writer.writeAll(body.bytes);
            try send.end();
            try req.connection.?.flush();
        } else try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        const status = @backingInt(response.head.status);
        if (!hasResponseBody(status)) {
            if (req.connection) |connection| connection.closing = true;
            return .{ .status = status, .body = "" };
        }
        if (response.head.content_encoding != .identity or (response.head.transfer_encoding != .none and response.head.content_length != null)) return error.InvalidRemoteResponse;
        var buffer: [8192]u8 = undefined;
        const body = try response.reader(&buffer).allocRemaining(arena, .limited(limit));
        try completeBody(req.reader.state);
        return .{ .status = status, .body = body };
    }

    fn performRaw(self: *Client, arena: Allocator, method: []const u8, uri: std.Uri, payload: ?Payload, headers: []const http.Header, limit: usize, capture_headers: bool, read_errors: bool, handover: ?*Handover) !Response {
        const proxy = self.proxy;
        if (proxy) |endpoint| if (endpoint.protocol != .plain) return error.UnsupportedRemoteProxyProtocol;
        var scratch = std.heap.ArenaAllocator.init(self.http_client.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const host = connectHost(self.origin.host);
        const connection = try carillon.imap.Connection.open(a, self.http_client.io, .{
            .host = if (proxy) |endpoint| endpoint.host.bytes else host,
            .port = if (proxy) |endpoint| endpoint.port else self.origin.port,
            .transport = .local_plain,
        });
        defer connection.close();

        // The remote credential is sent only inside TLS to its origin.
        var request_head: Io.Writer.Allocating = .init(a);
        const writer = &request_head.writer;
        if (self.origin.secure) {
            if (proxy) |endpoint| {
                const authority = try hostPort(a, self.origin, true);
                try writer.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ authority, authority });
                try proxyAuthorization(writer, endpoint);
                try writer.writeAll("\r\n");
                try connection.send(request_head.written());
                var proxy_reader = responseReader(connection.reader());
                const proxy_head = try http.Client.Response.Head.parse(try proxy_reader.receiveHead());
                if (proxy_head.status != .ok or proxy_head.transfer_encoding != .none or (proxy_head.content_length orelse 0) != 0) return error.RemoteProxyRejected;
                request_head.clearRetainingCapacity();
            }
            if (self.http_client.now == null) {
                const now = Io.Clock.real.now(self.http_client.io);
                try self.http_client.ca_bundle.rescan(self.http_client.allocator, self.http_client.io, now);
                self.http_client.now = now;
            }
            try connection.startTlsWithBundle(host, .{
                .gpa = self.http_client.allocator,
                .lock = &self.http_client.ca_bundle_lock,
                .bundle = &self.http_client.ca_bundle,
            });
        }
        try writer.print("{s} ", .{method});
        if (proxy != null and !self.origin.secure) {
            try uri.writeToStream(writer, .{ .scheme = true, .authority = true, .path = true, .query = true });
        } else try uri.writeToStream(writer, .{ .path = true, .query = true });
        try writer.print(" HTTP/1.1\r\nHost: {s}\r\nAccept-Encoding: identity\r\nConnection: close\r\n", .{try hostPort(a, self.origin, false)});
        if (self.authorization.len != 0) try writer.print("Authorization: {s}\r\n", .{self.authorization});
        if (!self.origin.secure) if (proxy) |endpoint| try proxyAuthorization(writer, endpoint);
        for (headers) |header| try writer.print("{s}: {s}\r\n", .{ header.name, header.value });
        if (payload) |body| {
            try writer.print("Content-Type: {s}\r\nContent-Length: {d}\r\n", .{ body.content_type, body.bytes.len });
        }
        try writer.writeAll("\r\n");
        if (handover) |guard| try guard.begin();
        try connection.send(request_head.written());
        if (payload) |body| try connection.send(body.bytes);

        var response_reader = responseReader(connection.reader());
        var head = try http.Client.Response.Head.parse(try response_reader.receiveHead());
        var informational: usize = 0;
        while (head.status.class() == .informational) {
            if (head.status == .switching_protocols or informational == 8) return error.InvalidRemoteResponse;
            informational += 1;
            head = try http.Client.Response.Head.parse(try response_reader.receiveHead());
        }
        const status = @backingInt(head.status);
        const saved_headers = if (capture_headers) try captureHeaders(arena, head) else &.{};
        if (mem.eql(u8, method, "HEAD") or (!hasResponseBody(status) and !(read_errors and status >= 400))) return .{ .status = status, .body = "", .headers = saved_headers };
        if (head.content_encoding != .identity or (head.transfer_encoding != .none and head.content_length != null)) return error.InvalidRemoteResponse;
        var buffer: [8192]u8 = undefined;
        const body = try response_reader.bodyReader(&buffer, head.transfer_encoding, head.content_length).allocRemaining(arena, .limited(limit));
        try completeBody(response_reader.state);
        return .{ .status = status, .body = body, .headers = saved_headers };
    }

    pub fn get(self: *Client, arena: Allocator, url_value: []const u8) !Response {
        return self.request(arena, .GET, url_value, null, max_json_bytes);
    }
};

fn hasResponseBody(status: u16) bool {
    // Error statuses and accepted/no-content responses already decide an
    // operation. A truncated attached diagnostic cannot undo that verdict.
    return status >= 200 and status < 300 and status != 202 and status != 204;
}

fn completeBody(state: http.Reader.State) !void {
    switch (state) {
        .ready, .body_none => {},
        else => return error.RemoteResponseTruncated,
    }
}

fn responseReader(input: *Io.Reader) http.Reader {
    return .{ .in = input, .interface = undefined, .state = .ready, .max_head_len = 64 * 1024, .side = .response };
}

pub fn segment(arena: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0 or mem.eql(u8, raw, ".") or mem.eql(u8, raw, "..")) return error.InvalidRemoteIdentifier;
    for (raw) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidRemoteIdentifier;
    return std.fmt.allocPrint(arena, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = raw }, .formatEscaped)});
}

fn checkedUri(arena: Allocator, value: []const u8, allow_http: bool) !std.Uri {
    if (value.len > 64 * 1024) return error.InvalidRemoteLink;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\') return error.InvalidRemoteLink;
    const uri = std.Uri.parse(value) catch return error.InvalidRemoteLink;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !(allow_http and std.ascii.eqlIgnoreCase(uri.scheme, "http"))) or uri.user != null or uri.password != null or uri.fragment != null or uri.port == 0) return error.InvalidRemoteLink;
    const host = try (uri.host orelse return error.InvalidRemoteLink).toRawMaybeAlloc(arena);
    if (host.len == 0 or mem.findAny(u8, host, "/\\@\r\n\x00") != null) return error.InvalidRemoteLink;
    for (host) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidRemoteLink;
    const path = try uri.path.toRawMaybeAlloc(arena);
    if (mem.findAny(u8, path, "\\\x00\r\n") != null) return error.InvalidRemoteLink;
    return uri;
}

fn hostPort(arena: Allocator, origin: Origin, always_port: bool) ![]const u8 {
    if (always_port or origin.port != (if (origin.secure) @as(u16, 443) else 80)) return std.fmt.allocPrint(arena, "{s}:{d}", .{ origin.host, origin.port });
    return origin.host;
}

fn connectHost(host: []const u8) []const u8 {
    return if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
}

fn safeHeaderValue(value: []const u8) bool {
    for (value) |byte| if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;
    return true;
}

fn proxyAuthorization(writer: *Io.Writer, endpoint: *const http.Client.Proxy) !void {
    if (endpoint.authorization) |authorization| {
        if (!safeHeaderValue(authorization)) return error.InvalidRemoteProxy;
        try writer.print("Proxy-Authorization: {s}\r\n", .{authorization});
    }
}

fn captureHeaders(arena: Allocator, head: http.Client.Response.Head) ![]const http.Header {
    var result: std.ArrayList(http.Header) = .empty;
    var iterator = head.iterateHeaders();
    while (iterator.next()) |header| {
        try result.append(arena, .{ .name = try arena.dupe(u8, header.name), .value = try arena.dupe(u8, header.value) });
    }
    return result.toOwnedSlice(arena);
}

test "credentialed HTTP requests stay within the configured HTTPS origin" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const origin = try Origin.parse(a, "https://people.googleapis.com/v1/");
    _ = try origin.check(a, "https://people.googleapis.com/v1/people/me/connections");
    try std.testing.expectError(error.InvalidRemoteLink, origin.check(a, "https://www.googleapis.com/calendar/v3/users/me/calendarList"));
    try std.testing.expectError(error.InvalidRemoteLink, origin.check(a, "https://people.googleapis.com:444/v1/people/me"));
    try std.testing.expectError(error.InvalidRemoteLink, origin.check(a, "https://people.googleapis.com@elsewhere.invalid/"));
    try std.testing.expectError(error.InvalidRemoteLink, origin.check(a, "http://people.googleapis.com/v1/people/me"));
}
