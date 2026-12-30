//! DAV resource URLs and compatibility keys. Collection ids follow the
//! spelling in the server listing; member ids canonicalize percent escapes
//! the same way as the upstream owner.
const std = @import("std");
const remote = @import("remote_http.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub fn normalize(arena: Allocator, raw: []const u8) ![]const u8 {
    const value = if (mem.find(u8, raw, "://") == null)
        try std.fmt.allocPrint(arena, "https://{s}", .{raw})
    else
        raw;
    const url = try encodedReference(arena, value);
    _ = try remote.Origin.parseDav(arena, url);
    return url;
}

fn encodedReference(arena: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0 or raw.len > 64 * 1024) return error.InvalidDavHref;
    var output: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const byte = raw[i];
        if (byte < 0x20 or byte == 0x7f or byte == '\\' or byte == '#') return error.InvalidDavHref;
        if (byte == '%' and i + 2 < raw.len and std.ascii.isHex(raw[i + 1]) and std.ascii.isHex(raw[i + 2])) {
            try output.appendSlice(arena, raw[i..][0..3]);
            i += 2;
        } else if (byte == ' ' or byte >= 0x80 or byte == '%') {
            const hex = std.fmt.bytesToHex([_]u8{byte}, .upper);
            try output.append(arena, '%');
            try output.appendSlice(arena, &hex);
        } else try output.append(arena, byte);
    }
    return output.toOwnedSlice(arena);
}

pub fn resolve(arena: Allocator, base: []const u8, href: []const u8) ![]const u8 {
    const encoded = try encodedReference(arena, href);
    var reference = encoded;
    // DAV implementations sometimes serve urn:uuid:... as a relative file
    // name. Avoid interpreting its colon as a new URI scheme.
    if (!mem.startsWith(u8, reference, "/") and mem.find(u8, reference, "://") == null and mem.findScalar(u8, reference, ':') != null) {
        reference = try std.fmt.allocPrint(arena, "./{s}", .{reference});
    }
    const base_uri = std.Uri.parse(base) catch return error.InvalidDavHref;
    var buffer = try arena.alloc(u8, reference.len + base.len + 16);
    @memcpy(buffer[0..reference.len], reference);
    const uri = std.Uri.resolveInPlace(base_uri, reference.len, &buffer) catch return error.InvalidDavHref;
    const value = try std.fmt.allocPrint(arena, "{f}", .{uri});
    _ = try remote.Origin.parseDav(arena, value);
    return value;
}

/// Correct relative DAV resolution requires a directory trailing slash.
pub fn asDirectory(arena: Allocator, url: []const u8) ![]const u8 {
    var uri = std.Uri.parse(url) catch return error.InvalidDavHref;
    if (uri.query != null) return error.InvalidDavHref;
    const raw_path = uri.path.percent_encoded;
    if (!mem.endsWith(u8, raw_path, "/")) uri.path = .{ .percent_encoded = try mem.concat(arena, u8, &.{ raw_path, "/" }) };
    return std.fmt.allocPrint(arena, "{f}", .{uri});
}

pub fn path(url: []const u8) ![]const u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidDavHref;
    if (uri.query != null) return error.InvalidDavHref;
    return uri.path.percent_encoded;
}

pub fn requestPath(url: []const u8) ![]const u8 {
    return path(url);
}

pub fn samePath(arena: Allocator, first: []const u8, second: []const u8) !bool {
    var left = mem.tokenizeScalar(u8, first, '/');
    var right = mem.tokenizeScalar(u8, second, '/');
    while (left.next()) |segment| {
        const other = right.next() orelse return false;
        const a = try (std.Uri.Component{ .percent_encoded = segment }).toRawMaybeAlloc(arena);
        const b = try (std.Uri.Component{ .percent_encoded = other }).toRawMaybeAlloc(arena);
        if (!mem.eql(u8, a, b)) return false;
    }
    return right.next() == null;
}

pub fn memberOf(arena: Allocator, collection_url: []const u8, member_url: []const u8) !bool {
    const resource = mem.trimEnd(u8, try path(member_url), "/");
    const slash = mem.findScalarLast(u8, resource, '/') orelse return false;
    if (slash + 1 == resource.len) return false;
    if (!try samePath(arena, resource[0..slash], try path(collection_url))) return false;
    const decoded = try (std.Uri.Component{ .percent_encoded = resource[slash + 1 ..] }).toRawMaybeAlloc(arena);
    return decoded.len != 0 and !mem.eql(u8, decoded, ".") and !mem.eql(u8, decoded, "..");
}

fn servedSegment(href: []const u8) []const u8 {
    const raw = href[0 .. mem.findAny(u8, href, "?#") orelse href.len];
    const trimmed = mem.trimEnd(u8, raw, "/");
    return trimmed[if (mem.findScalarLast(u8, trimmed, '/')) |slash| slash + 1 else 0..];
}

pub fn collectionId(arena: Allocator, home: []const u8, href: []const u8, resolved: []const u8) ![]const u8 {
    const resource = mem.trimEnd(u8, try path(resolved), "/");
    const slash = mem.findScalarLast(u8, resource, '/') orelse return error.InvalidDavHref;
    if (try samePath(arena, resource[0..slash], try path(home))) {
        const id = servedSegment(href);
        if (id.len == 0) return error.InvalidDavHref;
        return id;
    }
    if (resource.len == 0) return error.InvalidDavHref;
    return resource;
}

pub fn memberId(arena: Allocator, href: []const u8) ![]const u8 {
    const segment = servedSegment(href);
    if (segment.len == 0) return error.InvalidDavHref;
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < segment.len) : (i += 1) {
        if (segment[i] == '%' and i + 2 < segment.len) {
            const byte = std.fmt.parseInt(u8, segment[i + 1 ..][0..2], 16) catch {
                try result.append(arena, segment[i]);
                continue;
            };
            if (std.ascii.isAlphanumeric(byte) or mem.findScalar(u8, "-._~", byte) != null) {
                try result.append(arena, byte);
            } else {
                const hex = std.fmt.bytesToHex([_]u8{byte}, .upper);
                try result.append(arena, '%');
                try result.appendSlice(arena, &hex);
            }
            i += 2;
        } else if (segment[i] == ':') {
            try result.appendSlice(arena, "%3A");
        } else try result.append(arena, segment[i]);
    }
    const id = try result.toOwnedSlice(arena);
    if (id.len == 0 or id[0] == 1 or mem.eql(u8, id, ".") or mem.eql(u8, id, "..")) return error.InvalidDavHref;
    return id;
}

const Family = enum { card, cal };

fn icloudFamily(host: []const u8) ?Family {
    if (std.ascii.eqlIgnoreCase(host, "contacts.icloud.com")) return .card;
    if (std.ascii.eqlIgnoreCase(host, "caldav.icloud.com")) return .cal;
    if (host.len < 4 or std.ascii.toLower(host[0]) != 'p') return null;
    var index: usize = 1;
    while (index < host.len and std.ascii.isDigit(host[index])) : (index += 1) {}
    if (index == 1 or index >= host.len or host[index] != '-') return null;
    const rest = host[index + 1 ..];
    if (std.ascii.eqlIgnoreCase(rest, "contacts.icloud.com")) return .card;
    if (std.ascii.eqlIgnoreCase(rest, "caldav.icloud.com")) return .cal;
    return null;
}

/// A configured iCloud service may refer to its numbered server shards.
/// Never pass credentials to an unrelated redirect destination.
pub fn allowed(initial: remote.Origin, target: remote.Origin, anonymous: bool) bool {
    if (initial.eql(target)) return true;
    if (initial.secure and !target.secure) return false;
    if (!initial.secure and target.secure and std.ascii.eqlIgnoreCase(initial.host, target.host) and (initial.port == target.port or (initial.port == 80 and target.port == 443))) return true;
    if (anonymous) return true;
    if (initial.secure and target.secure and initial.port == 443 and target.port == 443) {
        if (icloudFamily(initial.host)) |family| return icloudFamily(target.host) == family;
    }
    return false;
}

test "DAV URLs retain upstream collection spelling and canonical member identity" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const home = "https://contacts.icloud.com/home/";
    const href = "/home/My%20Contacts/";
    const resolved = try resolve(a, home, href);
    try std.testing.expectEqualStrings("My%20Contacts", try collectionId(a, home, href, resolved));
    const raw_href = "/home/My Contacts/";
    try std.testing.expectEqualStrings("My Contacts", try collectionId(a, home, raw_href, try resolve(a, home, raw_href)));
    const detached = "/other/calendars/one/events/";
    try std.testing.expectEqualStrings("/other/calendars/one/events", try collectionId(a, home, detached, try resolve(a, home, detached)));
    try std.testing.expectEqualStrings("urn%3Auuid%3Ax.vcf", try memberId(a, "/home/book/urn:uuid:x.vcf"));
    try std.testing.expectEqualStrings("urn%3Auuid%3Ax.vcf", try memberId(a, "/home/book/urn%3auuid%3ax.vcf"));
    try std.testing.expect(try memberOf(a, resolved, try resolve(a, resolved, "urn%3Auuid%3Ax.vcf")));
    try std.testing.expect(!try memberOf(a, resolved, try resolve(a, resolved, "/home/another/urn%3Auuid%3Ax.vcf")));
    const original = try remote.Origin.parse(a, home);
    try std.testing.expect(allowed(original, try remote.Origin.parse(a, "https://p123-contacts.icloud.com/"), false));
    try std.testing.expect(!allowed(original, try remote.Origin.parse(a, "https://p123-contacts.icloud.com.evil.invalid/"), false));
    try std.testing.expect(!allowed(original, try remote.Origin.parse(a, "https://caldav.icloud.com/"), false));
    try std.testing.expect(!allowed(original, try remote.Origin.parseDav(a, "http://contacts.icloud.com/"), false));
}
