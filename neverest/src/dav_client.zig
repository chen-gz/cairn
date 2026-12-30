//! CardDAV/CalDAV service discovery and authenticated DAV HTTP requests.
const std = @import("std");
const carillon = @import("carillon");
const himalaya = @import("himalaya");
const remote = @import("remote_http.zig");
const urls = @import("dav_url.zig");
const xml = @import("dav_xml.zig");
const local = @import("store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

pub const Kind = enum {
    card,
    cal,

    pub fn source(self: Kind) []const u8 {
        return switch (self) {
            .card => "carddav",
            .cal => "caldav",
        };
    }
    pub fn media(self: Kind) local.Kind {
        return switch (self) {
            .card => .contact,
            .cal => .calendar,
        };
    }
    pub fn namespace(self: Kind) []const u8 {
        return switch (self) {
            .card => xml.card,
            .cal => xml.cal,
        };
    }
    pub fn resourceType(self: Kind) []const u8 {
        return switch (self) {
            .card => "addressbook",
            .cal => "calendar",
        };
    }
    pub fn homeProperty(self: Kind) []const u8 {
        return switch (self) {
            .card => "addressbook-home-set",
            .cal => "calendar-home-set",
        };
    }
    pub fn dataProperty(self: Kind) []const u8 {
        return switch (self) {
            .card => "address-data",
            .cal => "calendar-data",
        };
    }
    pub fn multiget(self: Kind) []const u8 {
        return switch (self) {
            .card => "addressbook-multiget",
            .cal => "calendar-multiget",
        };
    }
};

pub const Options = remote.Options;
pub const xml_limit = 64 * 1024 * 1024;
const xml_content_type = "application/xml; charset=utf-8";
pub const declaration = "<?xml version=\"1.0\" encoding=\"utf-8\"?>";
pub const namespaces = "xmlns:D=\"DAV:\" xmlns:A=\"urn:ietf:params:xml:ns:carddav\" xmlns:C=\"urn:ietf:params:xml:ns:caldav\"";

pub fn configured(config: himalaya.config.Config, arena: Allocator, name: []const u8, comptime kind: Kind) bool {
    const prefix = comptime kind.source();
    return config.raw(arena, name, prefix ++ ".server") != null or config.raw(arena, name, prefix ++ ".home") != null;
}

fn authorization(arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, comptime kind: Kind) ![]const u8 {
    const prefix = comptime kind.source();
    const parsed: carillon.config.Config = .{ .documents = config.documents };
    const username = config.string(arena, name, prefix ++ ".auth.basic.username");
    const password = config.raw(arena, name, prefix ++ ".auth.basic.password.command") != null or config.raw(arena, name, prefix ++ ".auth.basic.password.raw") != null;
    const bearer = config.raw(arena, name, prefix ++ ".auth.bearer.token.command") != null or config.raw(arena, name, prefix ++ ".auth.bearer.token.raw") != null;
    if (username != null or password) {
        if (bearer or username == null or !password or username.?.len == 0 or mem.findAny(u8, username.?, ":\r\n\x00") != null) return error.InvalidDavCredential;
        const credential = try parsed.credential(arena, name, prefix ++ ".auth.basic.password");
        const secret = try credential.resolve(arena, io);
        const plain = try std.fmt.allocPrint(arena, "{s}:{s}", .{ username.?, secret });
        const encoder = std.base64.standard.Encoder;
        const result = try arena.alloc(u8, "Basic ".len + encoder.calcSize(plain.len));
        @memcpy(result[0.."Basic ".len], "Basic ");
        _ = encoder.encode(result["Basic ".len..], plain);
        return result;
    }
    if (bearer) {
        const credential = try parsed.credential(arena, name, prefix ++ ".auth.bearer.token");
        return std.fmt.allocPrint(arena, "Bearer {s}", .{try credential.resolve(arena, io)});
    }
    if (config.raw(arena, name, prefix ++ ".auth")) |raw| {
        if (!mem.eql(u8, raw, "\"none\"") and !mem.eql(u8, raw, "'none'")) return error.InvalidDavCredential;
    }
    return "";
}

pub const Reply = struct { response: remote.Response, url: []const u8 };

pub const Client = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    options: Options,
    kind: Kind,
    origin: remote.Origin,
    auth: []const u8,
    transport: remote.Client,
    entrypoint: []const u8,
    explicit_home: bool,

    pub fn init(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, comptime kind: Kind, options: Options) !Client {
        const prefix = comptime kind.source();
        const home = config.string(arena, name, prefix ++ ".home");
        const server = config.string(arena, name, prefix ++ ".server");
        const entrypoint = try urls.normalize(arena, home orelse server orelse return error.DavNotConfigured);
        const origin = try remote.Origin.parseDav(arena, entrypoint);
        const auth = try authorization(arena, io, config, name, kind);
        const configured_options = try remote.configuredOptions(arena, config, name, prefix, options);
        const transport = try remote.Client.init(gpa, arena, io, origin, auth, configured_options);
        return .{ .gpa = gpa, .arena = arena, .io = io, .options = configured_options, .kind = kind, .origin = origin, .auth = auth, .transport = transport, .entrypoint = entrypoint, .explicit_home = home != null };
    }

    pub fn deinit(self: *Client) void {
        self.transport.deinit();
    }

    pub fn permits(self: Client, arena: Allocator, url: []const u8) !void {
        const target = try remote.Origin.parseDav(arena, url);
        if (!urls.allowed(self.origin, target, self.auth.len == 0) or (self.transport.origin.secure and !target.secure)) return error.UntrustedDavOrigin;
    }

    fn selectOrigin(self: *Client, arena: Allocator, url: []const u8) !void {
        try self.permits(arena, url);
        var target = try remote.Origin.parseDav(arena, url);
        if (self.transport.origin.eql(target)) return;
        target.host = try self.arena.dupe(u8, target.host);
        const replacement = try remote.Client.init(self.gpa, self.arena, self.io, target, self.auth, self.options);
        self.transport.deinit();
        self.transport = replacement;
    }

    pub fn request(self: *Client, arena: Allocator, method: []const u8, url_value: []const u8, payload: ?remote.Payload, headers: []const std.http.Header, limit: usize, handover: ?*remote.Handover) !Reply {
        var url = url_value;
        var followed: std.StringHashMapUnmanaged(void) = .empty;
        while (true) {
            try Io.checkCancel(self.io);
            try self.selectOrigin(arena, url);
            if (followed.count() == 8 or (try followed.getOrPut(arena, url)).found_existing) return error.DavRedirectLoop;
            const response = try self.transport.requestRaw(arena, method, url, payload, headers, limit, handover == null, handover);
            switch (response.status) {
                301, 302, 303, 307, 308 => {
                    // Only read requests automatically follow a redirect.
                    // A mutation may already have marked its handover.
                    if (handover != null or !(mem.eql(u8, method, "PROPFIND") or mem.eql(u8, method, "REPORT") or mem.eql(u8, method, "GET") or mem.eql(u8, method, "HEAD") or mem.eql(u8, method, "OPTIONS"))) return .{ .response = response, .url = url };
                    url = try urls.resolve(arena, url, response.header("Location") orelse return error.InvalidDavRedirect);
                },
                else => return .{ .response = response, .url = url },
            }
        }
    }

    pub fn props(self: *Client, arena: Allocator, url: []const u8, depth: []const u8, properties: []const u8) !Reply {
        const body = try std.fmt.allocPrint(arena, declaration ++ "<D:propfind " ++ namespaces ++ "><D:prop>{s}</D:prop></D:propfind>", .{properties});
        return self.request(arena, "PROPFIND", url, .{ .bytes = body, .content_type = xml_content_type }, &.{.{ .name = "Depth", .value = depth }}, xml_limit, null);
    }

    pub fn report(self: *Client, arena: Allocator, url: []const u8, body: []const u8) !Reply {
        return self.request(arena, "REPORT", url, .{ .bytes = body, .content_type = xml_content_type }, &.{.{ .name = "Depth", .value = "0" }}, xml_limit, null);
    }

    pub fn get(self: *Client, arena: Allocator, url: []const u8) !Reply {
        return self.request(arena, "GET", url, null, &.{}, himalaya.mail.max_message_bytes, null);
    }

    fn discoveryProperty(self: *Client, arena: Allocator, url: []const u8, requested: []const u8, ns: []const u8, property: []const u8) !?[]const u8 {
        const reply = try self.props(arena, url, "0", requested);
        if (reply.response.status == 404 or reply.response.status == 405 or reply.response.status == 501) return null;
        try reply.response.expect(207);
        const doc = try multistatus(arena, reply.response.body);
        var child = doc.nodes[0].first;
        while (child) |index| : (child = doc.nodes[index].next) {
            if (!doc.nodes[index].is(xml.dav, "response")) continue;
            const result = (try doc.property(index, ns, property)) orelse continue;
            const raw = doc.childText(result, xml.dav, "href") orelse continue;
            if (raw.len == 0) continue;
            const resolved = try urls.resolve(arena, reply.url, raw);
            try self.permits(arena, resolved);
            return resolved;
        }
        return null;
    }

    pub fn discover(self: *Client) ![]const u8 {
        const arena = self.arena;
        if (self.explicit_home) return urls.asDirectory(arena, self.entrypoint);
        const principal_property = "<D:current-user-principal/>";
        const principal = (try self.discoveryProperty(arena, self.entrypoint, principal_property, xml.dav, "current-user-principal")) orelse blk: {
            const uri = std.Uri.parse(self.entrypoint) catch return error.InvalidDavHref;
            var well_known = uri;
            well_known.path = .{ .raw = if (self.kind == .card) "/.well-known/carddav" else "/.well-known/caldav" };
            well_known.query = null;
            const url = try std.fmt.allocPrint(arena, "{f}", .{well_known});
            if (mem.eql(u8, url, self.entrypoint)) return error.DavPrincipalNotFound;
            break :blk (try self.discoveryProperty(arena, url, principal_property, xml.dav, "current-user-principal")) orelse return error.DavPrincipalNotFound;
        };
        const requested = if (self.kind == .card) "<A:addressbook-home-set/>" else "<C:calendar-home-set/>";
        const home = (try self.discoveryProperty(arena, principal, requested, self.kind.namespace(), self.kind.homeProperty())) orelse return error.DavHomeNotFound;
        return urls.asDirectory(arena, home);
    }
};

pub fn multistatus(arena: Allocator, body: []const u8) !xml.Document {
    const doc = try xml.parse(arena, body);
    if (!doc.nodes[0].is(xml.dav, "multistatus")) return error.InvalidDavMultistatus;
    return doc;
}
