const std = @import("std");
const Io = std.Io;
const net = Io.net;
const http = std.http;
const Allocator = std.mem.Allocator;

const max_url_bytes = 8192;
const max_image_bytes = 8 * 1024 * 1024;
const max_redirects = 5;
const max_fetches = 12;
var active_fetches: std.atomic.Value(usize) = .init(0);

pub const Image = struct {
    bytes: []const u8,
    content_type: []const u8,
};

/// Shared HTTP client wrapper so the OS CA bundle is scanned once and memory
/// comes from the server's allocator instead of `page_allocator`.
pub const Proxy = struct {
    gpa: Allocator,
    io: Io,
    init_mutex: Io.Mutex = .init,
    client: ?http.Client = null,

    pub fn init(gpa: Allocator, io: Io) Proxy {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Proxy) void {
        if (self.client) |*client| {
            client.deinit();
            self.client = null;
        }
    }

    fn ensureClient(self: *Proxy, need_tls: bool) !*http.Client {
        self.init_mutex.lockUncancelable(self.io);
        defer self.init_mutex.unlock(self.io);
        if (self.client == null) {
            self.client = .{ .allocator = self.gpa, .io = self.io };
        }
        const client = &self.client.?;
        if (need_tls and client.now == null) {
            const now = Io.Clock.real.now(self.io);
            try client.ca_bundle.rescan(self.gpa, self.io, now);
            client.now = now;
        }
        return client;
    }

    pub fn fetch(self: *Proxy, arena: Allocator, url: []const u8) !Image {
        return fetchWithProxy(arena, self, self.gpa, self.io, url);
    }
};

/// Fetch images on demand. Bound both outgoing concurrency and response size
/// so an email with many remote images cannot monopolize the server.
pub fn fetch(arena: Allocator, gpa: Allocator, io: Io, url: []const u8) !Image {
    return fetchWithProxy(arena, null, gpa, io, url);
}

fn fetchWithProxy(arena: Allocator, proxy: ?*Proxy, gpa: Allocator, io: Io, url: []const u8) !Image {
    const previous = active_fetches.fetchAdd(1, .monotonic);
    defer _ = active_fetches.fetchSub(1, .monotonic);
    if (previous >= max_fetches) return error.ImageProxyBusy;

    const Result = union(enum) {
        image: anyerror!Image,
        timeout: Io.Cancelable!void,
    };
    var results: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.image, fetchImage, .{ arena, proxy, gpa, io, url });
    try select.concurrent(.timeout, Io.sleep, .{ io, .fromSeconds(15), .awake });
    return switch (try select.await()) {
        .image => |result| result,
        .timeout => error.ImageTimeout,
    };
}

fn parseUrl(raw: []const u8) !std.Uri {
    if (raw.len == 0 or raw.len > max_url_bytes) return error.InvalidImageUrl;
    for (raw) |c| {
        if (c <= 0x20 or c == 0x7f) return error.InvalidImageUrl;
    }
    var uri = std.Uri.parse(raw) catch return error.InvalidImageUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        uri.scheme = "http";
    } else if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        uri.scheme = "https";
    } else return error.InvalidImageUrl;
    if (uri.host == null or uri.user != null or uri.password != null or uri.port == 0)
        return error.InvalidImageUrl;
    uri.fragment = null;
    return uri;
}

fn publicAddress(address: net.IpAddress) bool {
    // Do not allow email content to turn the server into an intranet proxy.
    return switch (address) {
        .ip4 => |ip| blk: {
            const a, const b, const c, _ = ip.bytes;
            break :blk !(a == 0 or a == 10 or a == 127 or a >= 224 or
                (a == 100 and b >= 64 and b <= 127) or
                (a == 169 and b == 254) or
                (a == 172 and b >= 16 and b <= 31) or
                (a == 192 and (b == 168 or (b == 0 and (c == 0 or c == 2)) or (b == 88 and c == 99))) or
                (a == 198 and (b == 18 or b == 19 or (b == 51 and c == 100))) or
                (a == 203 and b == 0 and c == 113));
        },
        .ip6 => |ip| blk: {
            const a = ip.bytes;
            // Global unicast only. Exclude documentation, transition and
            // special-purpose ranges that can encapsulate another address.
            break :blk a[0] & 0xe0 == 0x20 and
                !(a[0] == 0x20 and a[1] == 0x01 and (a[2] < 2 or (a[2] == 0x0d and a[3] == 0xb8))) and
                !(a[0] == 0x20 and a[1] == 0x02) and
                !(a[0] == 0x3f and a[1] == 0xff and a[2] & 0xf0 == 0);
        },
    };
}

fn resolvePublic(io: Io, host: net.HostName, port: u16) !net.IpAddress {
    if (net.IpAddress.parse(host.bytes, port)) |address| {
        if (!publicAddress(address)) return error.BlockedImageAddress;
        return address;
    } else |_| {}

    var storage: [32]net.HostName.LookupResult = undefined;
    var resolved: Io.Queue(net.HostName.LookupResult) = .init(&storage);
    try host.lookup(io, &resolved, .{ .port = port });
    var ipv6: ?net.IpAddress = null;
    while (resolved.getOne(io)) |result| {
        switch (result) {
            .canonical_name => {},
            .address => |address| {
                if (!publicAddress(address)) continue;
                if (address == .ip4) return address;
                ipv6 = address;
            },
        }
    } else |err| switch (err) {
        error.Closed => {},
        else => return err,
    }
    return ipv6 orelse error.BlockedImageAddress;
}

fn connectImage(client: *http.Client, proxy: ?*Proxy, uri: std.Uri) !*http.Client.Connection {
    const protocol = http.Client.Protocol.fromUri(uri) orelse return error.InvalidImageUrl;
    const port = uri.port orelse @as(u16, if (protocol == .tls) 443 else 80);
    var host_buffer: [net.HostName.max_len]u8 = undefined;
    const raw_host = uri.host.?.toRaw(&host_buffer) catch return error.InvalidImageUrl;
    const host_bytes = if (raw_host.len > 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
        raw_host[1 .. raw_host.len - 1]
    else
        raw_host;
    if (net.IpAddress.parse(host_bytes, port)) |_| {} else |_| {
        net.HostName.validate(host_bytes) catch return error.InvalidImageUrl;
    }
    const host: net.HostName = .{ .bytes = host_bytes };
    const address = try resolvePublic(client.io, host, port);
    var ip_buffer: [64]u8 = undefined;
    const numeric_host = switch (address) {
        .ip4 => |ip| try std.fmt.bufPrint(&ip_buffer, "{d}.{d}.{d}.{d}", .{ ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3] }),
        .ip6 => |ip| try std.fmt.bufPrint(&ip_buffer, "{f}", .{net.Ip6Address.Unresolved{
            .bytes = ip.bytes,
            .interface_name = null,
        }}),
    };
    if (protocol == .tls) {
        if (proxy) |shared| {
            _ = try shared.ensureClient(true);
        } else if (client.now == null) {
            const now = Io.Clock.real.now(client.io);
            try client.ca_bundle.rescan(client.allocator, client.io, now);
            client.now = now;
        }
    }
    // Connect to the validated numeric address, keeping the original host for
    // Host/SNI. Resolving the original name again would permit DNS rebinding.
    return client.connectTcpOptions(.{
        .host = .{ .bytes = numeric_host },
        .port = port,
        .protocol = protocol,
        .proxied_host = host,
        .proxied_port = port,
    });
}

fn imageType(content_type: ?[]const u8) ?[]const u8 {
    const raw = content_type orelse return null;
    const media = std.mem.trim(u8, raw[0 .. std.mem.findScalar(u8, raw, ';') orelse raw.len], " \t");
    for ([_][]const u8{
        "image/jpeg", "image/png",  "image/gif",    "image/webp",               "image/avif",
        "image/bmp",  "image/tiff", "image/x-icon", "image/vnd.microsoft.icon", "image/svg+xml",
    }) |supported| {
        if (std.ascii.eqlIgnoreCase(media, supported)) return supported;
    }
    return null;
}

fn fetchImage(arena: Allocator, proxy: ?*Proxy, gpa: Allocator, io: Io, url: []const u8) !Image {
    var uri = try parseUrl(url);
    var local_client: http.Client = undefined;
    const client = if (proxy) |shared|
        try shared.ensureClient(std.mem.eql(u8, uri.scheme, "https"))
    else blk: {
        local_client = .{ .allocator = gpa, .io = io };
        break :blk &local_client;
    };
    defer if (proxy == null) local_client.deinit();

    for (0..max_redirects + 1) |redirects| {
        const connection = try connectImage(client, proxy, uri);
        var request = client.request(.GET, uri, .{
            .connection = connection,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
            .extra_headers = &.{.{ .name = "accept", .value = "image/*" }},
        }) catch |err| {
            connection.closing = true;
            client.connection_pool.release(connection, io);
            return err;
        };
        defer {
            connection.closing = true;
            request.deinit();
        }
        try request.sendBodiless();
        var response = try request.receiveHead(&.{});
        if (response.head.status.class() == .redirect) {
            if (redirects == max_redirects) return error.TooManyImageRedirects;
            const location = response.head.location orelse return error.InvalidImageUrl;
            if (location.len > max_url_bytes) return error.InvalidImageUrl;
            const buffer = try arena.alloc(u8, max_url_bytes * 2);
            @memcpy(buffer[0..location.len], location);
            var remaining = buffer;
            const next = std.Uri.resolveInPlace(uri, location.len, &remaining) catch return error.InvalidImageUrl;
            const next_url = try std.fmt.allocPrint(arena, "{f}", .{next});
            uri = try parseUrl(next_url);
            continue;
        }
        if (response.head.status != .ok) return error.ImageUnavailable;
        const content_type = imageType(response.head.content_type) orelse return error.NotAnImage;
        if (response.head.content_encoding != .identity) return error.UnsupportedImageEncoding;
        if (response.head.content_length) |length| {
            if (length > max_image_bytes) return error.ImageTooLarge;
        }
        var transfer_buffer: [1024]u8 = undefined;
        const bytes = try response.reader(&transfer_buffer).allocRemaining(arena, .limited(max_image_bytes));
        if (bytes.len == 0) return error.ImageUnavailable;
        return .{ .bytes = bytes, .content_type = content_type };
    }
    return error.TooManyImageRedirects;
}

test "remote images allow public destinations and block special-use addresses" {
    for ([_][]const u8{ "8.8.8.8", "93.184.216.34", "2606:4700::1111" }) |raw| {
        try std.testing.expect(publicAddress(try net.IpAddress.parse(raw, 80)));
    }
    for ([_][]const u8{
        "0.0.0.0",          "127.0.0.1",   "10.0.0.1",   "100.64.0.1",     "169.254.169.254",
        "172.16.0.1",       "192.168.1.1", "198.18.0.1", "224.0.0.1",      "::1",
        "::ffff:127.0.0.1", "fc00::1",     "fe80::1",    "2002:7f00:1::1",
    }) |raw| {
        try std.testing.expect(!publicAddress(try net.IpAddress.parse(raw, 80)));
    }
    try std.testing.expectError(error.InvalidImageUrl, parseUrl("file:///etc/passwd"));
    try std.testing.expectError(error.InvalidImageUrl, parseUrl("http://user:pass@example.com/a.png"));
    try std.testing.expectError(error.InvalidImageUrl, parseUrl("http://example.com/\r\nX-Test:"));
    try std.testing.expectEqualStrings("http", (try parseUrl("HTTP://example.com/a.png")).scheme);
    try std.testing.expectEqualStrings("image/jpeg", imageType("Image/JPEG; charset=utf-8").?);
    try std.testing.expect(imageType("text/html") == null);
}

test "image proxy rejects a loopback destination before connecting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.BlockedImageAddress, fetch(arena.allocator(), std.testing.allocator, std.testing.io, "http://127.0.0.1:8080/image.png"));
}
