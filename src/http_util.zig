//! HTTP host/origin/auth validation, query parsing, and percent-decoding helpers.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const mem = std.mem;
const ascii = std.ascii;
const Allocator = mem.Allocator;

pub fn isLoopbackHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (Io.net.IpAddress.parseIp4(host, 0)) |addr| {
        return addr.ip4.bytes[0] == 127;
    } else |_| {}
    const v6 = if (host[0] == '[') blk: {
        if (host.len < 3 or host[host.len - 1] != ']') return false;
        break :blk host[1 .. host.len - 1];
    } else host;
    if (Io.net.IpAddress.parseIp6(v6, 0)) |addr| {
        const ipv6_loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        return mem.eql(u8, &addr.ip6.bytes, &ipv6_loopback);
    } else |_| {}
    return false;
}

pub fn normalizeListenHost(host: []const u8) []const u8 {
    if (ascii.eqlIgnoreCase(host, "localhost")) return "127.0.0.1";
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        return host[1 .. host.len - 1];
    }
    return host;
}


pub fn checkQueryToken(arena: Allocator, target: []const u8, expected: []const u8) bool {
    const q_tok = getEventsQueryToken(arena, target) orelse return false;
    return q_tok.len == expected.len and mem.eql(u8, q_tok, expected);
}

pub fn isEventsPath(target: []const u8) bool {
    const q_idx = mem.findScalar(u8, target, '?');
    const path_raw = if (q_idx) |i| target[0..i] else target;
    const path = if (path_raw.len > 1 and path_raw[path_raw.len - 1] == '/')
        path_raw[0 .. path_raw.len - 1]
    else
        path_raw;
    return mem.eql(u8, path, "/events");
}

pub fn getEventsQueryToken(arena: Allocator, target: []const u8) ?[]const u8 {
    const q_idx = mem.findScalar(u8, target, '?') orelse return null;
    const raw = getQueryParam(target[q_idx + 1 ..], "token") orelse return null;
    return percentDecodeQuery(arena, raw) catch null;
}

const HostAuthority = struct {
    name: []const u8,
    port: ?u16 = null,
};

fn parseHostAuthority(host: []const u8) ?HostAuthority {
    if (host.len == 0) return null;
    const end = if (host[0] == '[')
        (mem.findScalar(u8, host, ']') orelse return null) + 1
    else
        mem.findScalar(u8, host, ':') orelse host.len;
    const name = host[0..end];
    if (name.len == 0) return null;
    if (name[0] == '[') {
        if (name.len < 3) return null;
        _ = Io.net.IpAddress.parseIp6(name[1 .. name.len - 1], 0) catch return null;
    } else {
        if (name.len > 253) return null;
        var labels = mem.splitScalar(u8, name, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return null;
            for (label) |c| {
                if (!ascii.isAlphanumeric(c) and c != '-') return null;
            }
        }
    }
    if (end == host.len) return .{ .name = name };
    if (host[end] != ':' or end + 1 == host.len) return null;
    for (host[end + 1 ..]) |c| {
        if (!ascii.isDigit(c)) return null;
    }
    const port = std.fmt.parseInt(u16, host[end + 1 ..], 10) catch return null;
    if (port == 0) return null;
    return .{ .name = name, .port = port };
}

/// Extra reverse-proxy authorities must be explicitly configured.
pub fn validateAllowedHosts(raw: []const u8) bool {
    if (raw.len == 0) return true;
    var entries = mem.splitScalar(u8, raw, ',');
    while (entries.next()) |entry| {
        _ = parseHostAuthority(mem.trim(u8, entry, " \t")) orelse return false;
    }
    return true;
}

pub fn validRequestHost(host_opt: ?[]const u8, listen_host: []const u8, allowed_hosts: []const u8) bool {
    const host = parseHostAuthority(host_opt orelse return false) orelse return false;
    if (isLoopbackHost(host.name)) return true;
    // Authenticated non-loopback listeners retain their default direct/LAN access.
    if (!isLoopbackHost(listen_host) and allowed_hosts.len == 0) return true;
    var entries = mem.splitScalar(u8, allowed_hosts, ',');
    while (entries.next()) |entry| {
        const allowed = parseHostAuthority(mem.trim(u8, entry, " \t")) orelse continue;
        if (ascii.eqlIgnoreCase(host.name, allowed.name) and
            (allowed.port == null or allowed.port == host.port)) return true;
    }
    return false;
}

test "loopback Host validation allows only local or configured authorities" {
    for ([_][]const u8{ "localhost", "127.0.0.1:3579", "[::1]:3579" }) |host| {
        try std.testing.expect(validRequestHost(host, "127.0.0.1", ""));
    }
    const allowed = "mail.example.com, other.example.com:8443";
    try std.testing.expect(!validRequestHost("mail.example.com", "127.0.0.1", ""));
    try std.testing.expect(validRequestHost("MAIL.example.com", "127.0.0.1", allowed));
    try std.testing.expect(validRequestHost("mail.example.com:443", "127.0.0.1", allowed));
    try std.testing.expect(validRequestHost("other.example.com:8443", "127.0.0.1", allowed));
    for ([_][]const u8{ "evil.example:3579", "localhost.evil.example", "mail.example.com.evil.example", "mail.example.com:bad", "mail.example.com@evil.example", "mail.example.com\\evil.example", "other.example.com:443", "localhost:bad", "localhost@evil.example" }) |host| {
        try std.testing.expect(!validRequestHost(host, "127.0.0.1", allowed));
    }
    try std.testing.expect(!validRequestHost(null, "127.0.0.1", allowed));
    try std.testing.expect(validateAllowedHosts(allowed));
    for ([_][]const u8{ "https://mail.example.com", "*.example.com", "mail.example.com,", "mail.example.com:0", "mail.example.com/path" }) |invalid| {
        try std.testing.expect(!validateAllowedHosts(invalid));
    }
}

pub fn checkSameOrigin(origin_opt: ?[]const u8, host_opt: ?[]const u8) bool {
    const origin = origin_opt orelse return true; // Non-browser CLI clients omit Origin.
    const host = host_opt orelse return false;
    const scheme_sep = mem.find(u8, origin, "://") orelse return false;
    if (!mem.eql(u8, origin[0..scheme_sep], "http") and !mem.eql(u8, origin[0..scheme_sep], "https")) return false;
    const rest = origin[scheme_sep + 3 ..];
    const authority_end = mem.findAny(u8, rest, "/?#") orelse rest.len;
    const origin_host = rest[0..authority_end];
    if (origin_host.len == 0 or authority_end != rest.len) return false;
    if (mem.findScalar(u8, origin_host, '@') != null) return false;
    const origin_authority = parseHostAuthority(origin_host) orelse return false;
    const request_authority = parseHostAuthority(host) orelse return false;
    const default_port: u16 = if (mem.eql(u8, origin[0..scheme_sep], "https")) 443 else 80;
    return ascii.eqlIgnoreCase(origin_authority.name, request_authority.name) and
        (origin_authority.port orelse default_port) == (request_authority.port orelse default_port);
}

pub fn isJsonContentType(ct_opt: ?[]const u8) bool {
    const ct = ct_opt orelse return false;
    const semi = mem.findScalar(u8, ct, ';') orelse ct.len;
    return ascii.eqlIgnoreCase(mem.trim(u8, ct[0..semi], " \t"), "application/json");
}

pub fn jsonError(arena: Allocator, message: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(arena, .{ .@"error" = message }, .{});
}

pub fn checkBearerToken(auth_header: ?[]const u8, expected: []const u8) bool {
    const h = auth_header orelse return false;
    const prefix = "Bearer ";
    if (h.len < prefix.len or !ascii.eqlIgnoreCase(h[0..prefix.len], prefix)) return false;
    const token = mem.trim(u8, h[prefix.len..], " \t");
    if (token.len != expected.len) return false;
    return mem.eql(u8, token, expected);
}

pub fn parseBoolParam(val: ?[]const u8) bool {
    const v = val orelse return false;
    return mem.eql(u8, v, "1") or ascii.eqlIgnoreCase(v, "true") or ascii.eqlIgnoreCase(v, "yes");
}

pub fn getQueryParam(query: []const u8, key: []const u8) ?[]const u8 {
    if (query.len == 0) return null;
    var it = mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = mem.findScalar(u8, pair, '=') orelse continue;
        if (mem.eql(u8, pair[0..eq], key)) {
            return pair[eq + 1 ..];
        }
    }
    return null;
}

pub fn percentDecodePath(arena: Allocator, input: []const u8) ![]u8 {
    return percentDecodeImpl(arena, input, false);
}

pub fn percentDecodeQuery(arena: Allocator, input: []const u8) ![]u8 {
    return percentDecodeImpl(arena, input, true);
}

fn percentDecodeImpl(arena: Allocator, input: []const u8, plus_as_space: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (plus_as_space and input[i] == '+') {
            try out.append(arena, ' ');
            i += 1;
        } else if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexDigit(input[i + 1]);
            const lo = hexDigit(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(arena, (hi.? << 4) | lo.?);
                i += 3;
                continue;
            }
            try out.append(arena, input[i]);
            i += 1;
        } else {
            try out.append(arena, input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}


test "isLoopbackHost and normalizeListenHost validate loopback addresses strictly" {
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("LOCALHOST"));
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("127.0.0.2"));
    try std.testing.expect(isLoopbackHost("127.255.255.254"));
    try std.testing.expect(isLoopbackHost("::1"));
    try std.testing.expect(isLoopbackHost("[::1]"));
    try std.testing.expect(isLoopbackHost("[0:0:0:0:0:0:0:1]"));

    try std.testing.expect(!isLoopbackHost(""));
    try std.testing.expect(!isLoopbackHost("127.evil.com"));
    try std.testing.expect(!isLoopbackHost("127.0.0"));
    try std.testing.expect(!isLoopbackHost("127.0.0.256"));
    try std.testing.expect(!isLoopbackHost("[::1"));
    try std.testing.expect(!isLoopbackHost("::1]"));
    try std.testing.expect(!isLoopbackHost("[::2]"));
    try std.testing.expect(!isLoopbackHost("0.0.0.0"));
    try std.testing.expect(!isLoopbackHost("192.168.1.1"));

    try std.testing.expectEqualStrings("127.0.0.1", normalizeListenHost("localhost"));
    try std.testing.expectEqualStrings("127.0.0.1", normalizeListenHost("LOCALHOST"));
    try std.testing.expectEqualStrings("::1", normalizeListenHost("[::1]"));
    try std.testing.expectEqualStrings("127.0.0.1", normalizeListenHost("127.0.0.1"));
}


test "checkSameOrigin rejects userinfo, query/fragment bypasses, and empty scheme" {
    try std.testing.expect(checkSameOrigin("http://127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579/path", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579?q=1", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579#frag", "127.0.0.1:3579"));

    try std.testing.expect(!checkSameOrigin("http://evil@127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579@evil.com", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://evil.com?127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://evil.com#127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("://127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("null", "127.0.0.1:3579"));
}
