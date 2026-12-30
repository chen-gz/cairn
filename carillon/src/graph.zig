//! Microsoft Graph inbox arrival monitoring using the messages delta API.
const std = @import("std");
const config = @import("config.zig");
const events = @import("event.zig");
const timeout = @import("timeout.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;
const mem = std.mem;

const max_response_bytes: usize = 4 * 1024 * 1024;
const max_pages: usize = 10000;
const max_link_bytes: usize = 32 * 1024;

const Origin = struct {
    scheme: []const u8,
    host: []const u8,
    port: u16,
    path: []const u8,

    fn parse(arena: Allocator, raw: []const u8) !Origin {
        if (raw.len == 0 or raw.len > max_link_bytes) return error.InvalidGraphUrl;
        for (raw) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidGraphUrl;
        const uri = try std.Uri.parse(raw);
        if (uri.user != null or uri.password != null or uri.fragment != null) return error.InvalidGraphUrl;
        const host = try (uri.host orelse return error.InvalidGraphUrl).toRawMaybeAlloc(arena);
        const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        if (!secure and !(std.ascii.eqlIgnoreCase(uri.scheme, "http") and loopback(host))) return error.InsecureGraphUrl;
        return .{
            .scheme = if (secure) "https" else "http",
            .host = host,
            .port = uri.port orelse if (secure) @as(u16, 443) else 80,
            .path = try uri.path.toRawMaybeAlloc(arena),
        };
    }

    fn validateLink(self: Origin, arena: Allocator, link: []const u8) !void {
        const next = try parse(arena, link);
        if (!mem.eql(u8, self.scheme, next.scheme) or !std.ascii.eqlIgnoreCase(self.host, next.host) or self.port != next.port) return error.ForeignGraphLink;
        const prefix = mem.trimEnd(u8, self.path, "/");
        if (!mem.startsWith(u8, next.path, prefix) or
            (next.path.len > prefix.len and next.path[prefix.len] != '/')) return error.ForeignGraphLink;
    }
};

fn loopback(host: []const u8) bool {
    const address = Io.net.IpAddress.parse(host, 0) catch return std.ascii.eqlIgnoreCase(host, "localhost");
    return switch (address) {
        .ip4 => |ip| ip.bytes[0] == 127,
        .ip6 => |ip| mem.eql(u8, &ip.bytes, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

fn initialLink(arena: Allocator, settings: config.Graph) ![]const u8 {
    const uri = try std.Uri.parse(settings.endpoint);
    if (uri.query != null) return error.InvalidGraphUrl;
    const endpoint = mem.trimEnd(u8, settings.endpoint, "/");
    const mailbox = try std.fmt.allocPrint(arena, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = settings.mailbox }, .formatEscaped)});
    const user = if (mem.eql(u8, settings.user_id, "me")) "me" else try std.fmt.allocPrint(arena, "users/{f}", .{
        std.fmt.alt(std.Uri.Component{ .raw = settings.user_id }, .formatEscaped),
    });
    // Keep created-message events only after the initial delta snapshot.
    return std.fmt.allocPrint(arena, "{s}/{s}/mailFolders/{s}/messages/delta?changeType=created&$select=id", .{ endpoint, user, mailbox });
}

const Change = struct { id: ?[]const u8 = null, @"@removed": ?std.json.Value = null };
const Page = struct {
    value: []const Change,
    @"@odata.nextLink": ?[]const u8 = null,
    @"@odata.deltaLink": ?[]const u8 = null,
};
const PageResult = union(enum) {
    page: Page,
    throttled: u32,
    expired,
};
pub const Round = union(enum) {
    complete: struct { cursor: []const u8, arrived: bool },
    throttled: u32,
    expired,
};

fn requestPage(arena: Allocator, client: *http.Client, url: []const u8, bearer: []const u8) !PageResult {
    var req = try client.request(.GET, try std.Uri.parse(url), .{
        .redirect_behavior = .unhandled,
        .keep_alive = true,
        .headers = .{
            .authorization = .{ .override = bearer },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &.{.{ .name = "prefer", .value = "odata.maxpagesize=200" }},
    });
    defer req.deinit();
    try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    switch (response.head.status) {
        .gone => return .expired,
        .too_many_requests, .service_unavailable => {
            var headers = response.head.iterateHeaders();
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
                    const delay = std.fmt.parseInt(u32, header.value, 10) catch 60;
                    return .{ .throttled = std.math.clamp(delay, 1, 86_400) };
                }
            }
            return .{ .throttled = 60 };
        },
        .ok => {},
        else => return error.GraphRequestFailed,
    }
    var buffer: [4096]u8 = undefined;
    const body = try response.reader(&buffer).allocRemaining(arena, .limited(max_response_bytes));
    return .{ .page = try std.json.parseFromSliceLeaky(Page, arena, body, .{ .ignore_unknown_fields = true }) };
}

/// Read all pages of one delta round. The caller commits the cursor only
/// when the round completes and its event has been accepted.
pub fn pollRound(arena: Allocator, gpa: Allocator, io: Io, settings: config.Graph, previous: ?[]const u8) !Round {
    const origin = try Origin.parse(arena, settings.endpoint);
    var url = try gpa.dupe(u8, previous orelse try initialLink(arena, settings));
    defer gpa.free(url);
    try origin.validateLink(arena, url);
    const token = try settings.credential.resolve(arena, io);
    const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{token});
    defer std.crypto.secureZero(u8, bearer);
    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var arrived = false;
    for (0..max_pages) |_| {
        var page_state = std.heap.ArenaAllocator.init(gpa);
        defer page_state.deinit();
        const page_arena = page_state.allocator();
        const reply = try timeout.run(PageResult, io, 30, requestPage, .{ page_arena, &client, url, bearer });
        const page = switch (reply) {
            .page => |page| page,
            .throttled => |delay| return .{ .throttled = delay },
            .expired => return .expired,
        };
        if (previous != null) {
            for (page.value) |change| {
                if (change.id != null and change.@"@removed" == null) arrived = true;
            }
        }
        if (page.@"@odata.deltaLink") |cursor| {
            if (page.@"@odata.nextLink" != null) return error.InvalidGraphDelta;
            try origin.validateLink(page_arena, cursor);
            return .{ .complete = .{ .cursor = try arena.dupe(u8, cursor), .arrived = arrived } };
        }
        const next = page.@"@odata.nextLink" orelse return error.InvalidGraphDelta;
        try origin.validateLink(page_arena, next);
        if (mem.eql(u8, next, url)) return error.GraphPaginationLoop;
        const next_url = try gpa.dupe(u8, next);
        gpa.free(url);
        url = next_url;
    }
    return error.GraphPaginationLimit;
}

pub fn watch(gpa: Allocator, io: Io, name: []const u8, settings: config.Graph, listener: events.Listener) Io.Cancelable!void {
    var cursor: ?[]u8 = null;
    defer if (cursor) |value| gpa.free(value);
    var connected = false;
    var retry_seconds: u32 = 5;
    while (true) {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        const result = blk: {
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const round = pollRound(arena, gpa, io, settings, cursor) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                std.log.warn("Carillon Graph watcher for '{s}': {s}", .{ name, @errorName(err) });
                connected = false;
                break :blk retry_seconds;
            };
            switch (round) {
                .expired => {
                    if (cursor) |value| gpa.free(value);
                    cursor = null;
                    connected = false;
                    break :blk retry_seconds;
                },
                .throttled => |delay| {
                    connected = false;
                    break :blk delay;
                },
                .complete => |complete| {
                    const next = gpa.dupe(u8, complete.cursor) catch {
                        connected = false;
                        break :blk retry_seconds;
                    };
                    if (!connected or complete.arrived) {
                        listener.emit(.{
                            .account = name,
                            .backend = .msgraph,
                            .mailbox = settings.mailbox,
                            .kind = if (!connected) .session_opened else .mail_arrived,
                            .method = .poll,
                        }) catch |err| {
                            gpa.free(next);
                            if (err == error.Canceled) return error.Canceled;
                            connected = false;
                            break :blk retry_seconds;
                        };
                    }
                    if (cursor) |value| gpa.free(value);
                    cursor = next;
                    connected = true;
                    retry_seconds = 5;
                    break :blk settings.poll_seconds;
                },
            }
        };
        try Io.sleep(io, .fromSeconds(result), .awake);
        if (!connected) retry_seconds = @min(retry_seconds * 2, 60);
    }
}

test "Graph delta links remain on the configured origin" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const settings: config.Graph = .{ .credential = .{ .raw = "test-only" }, .user_id = "someone@example.invalid", .mailbox = "inbox" };
    const origin = try Origin.parse(arena, settings.endpoint);
    try std.testing.expectEqualStrings("https://graph.microsoft.com/v1.0/users/someone%40example.invalid/mailFolders/inbox/messages/delta?changeType=created&$select=id", try initialLink(arena, settings));
    try origin.validateLink(arena, "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?cursor=1");
    try std.testing.expectError(error.ForeignGraphLink, origin.validateLink(arena, "https://graph.microsoft.com.example.invalid/v1.0/me?cursor=1"));
    try std.testing.expectError(error.ForeignGraphLink, origin.validateLink(arena, "https://graph.microsoft.com:444/v1.0/me"));
    try std.testing.expectError(error.ForeignGraphLink, origin.validateLink(arena, "https://graph.microsoft.com/v1.0-other/me"));
    try std.testing.expectError(error.InsecureGraphUrl, Origin.parse(arena, "http://graph.microsoft.com/v1.0"));
}

fn fakeGraph(io: Io, listener: *Io.net.Server, origin: []const u8) !void {
    const allocator = std.testing.allocator;
    const paths = [_][]const u8{
        "/v1.0/me/mailFolders/inbox/messages/delta?changeType=created&$select=id",
        "/v1.0/me/mailFolders/inbox/messages/delta?skip=baseline",
        "/v1.0/me/mailFolders/inbox/messages/delta?delta=one",
        "/v1.0/me/mailFolders/inbox/messages/delta?skip=arrival",
        "/v1.0/me/mailFolders/inbox/messages/delta?delta=two",
        "/v1.0/me/mailFolders/inbox/messages/delta?delta=three",
        "/v1.0/me/mailFolders/inbox/messages/delta?delta=three",
    };
    for (paths, 0..) |expected, index| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &write_buffer);
        const line = (try reader.interface.takeDelimiter('\n')) orelse return error.UnexpectedEof;
        const expected_line = try std.fmt.allocPrint(allocator, "GET {s} HTTP/1.1\r", .{expected});
        defer allocator.free(expected_line);
        try std.testing.expectEqualStrings(expected_line, line);
        var authorized = false;
        while (true) {
            const header = (try reader.interface.takeDelimiter('\n')) orelse return error.UnexpectedEof;
            if (mem.eql(u8, header, "\r")) break;
            if (std.ascii.eqlIgnoreCase(header, "Authorization: Bearer fake-token\r")) authorized = true;
        }
        try std.testing.expect(authorized);
        const body = switch (index) {
            0 => try std.fmt.allocPrint(allocator, "{{\"value\":[{{\"id\":\"existing\"}}],\"@odata.nextLink\":\"{s}/v1.0/me/mailFolders/inbox/messages/delta?skip=baseline\"}}", .{origin}),
            1 => try std.fmt.allocPrint(allocator, "{{\"value\":[],\"@odata.deltaLink\":\"{s}/v1.0/me/mailFolders/inbox/messages/delta?delta=one\"}}", .{origin}),
            2 => try std.fmt.allocPrint(allocator, "{{\"value\":[{{\"id\":\"new-mail\"}}],\"@odata.nextLink\":\"{s}/v1.0/me/mailFolders/inbox/messages/delta?skip=arrival\"}}", .{origin}),
            3 => try std.fmt.allocPrint(allocator, "{{\"value\":[{{\"id\":\"removed\",\"@removed\":{{\"reason\":\"deleted\"}}}}],\"@odata.deltaLink\":\"{s}/v1.0/me/mailFolders/inbox/messages/delta?delta=two\"}}", .{origin}),
            4 => try std.fmt.allocPrint(allocator, "{{\"value\":[],\"@odata.deltaLink\":\"{s}/v1.0/me/mailFolders/inbox/messages/delta?delta=three\"}}", .{origin}),
            else => try allocator.dupe(u8, "{}"),
        };
        defer allocator.free(body);
        const status = switch (index) {
            5 => "429 Too Many Requests",
            6 => "410 Gone",
            else => "200 OK",
        };
        try writer.interface.print("HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ status, body.len });
        if (index == 5) try writer.interface.writeAll("Retry-After: 1\r\n");
        try writer.interface.print("\r\n{s}", .{body});
        try writer.interface.flush();
    }
}

test "native Graph polls paginated deltas, ignores baseline and removals, and detects an expired cursor" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    var server = try Io.concurrent(io, fakeGraph, .{ io, &listener, origin });
    defer server.cancel(io) catch {};
    const settings: config.Graph = .{
        .endpoint = try std.fmt.allocPrint(arena, "{s}/v1.0", .{origin}),
        .credential = .{ .raw = "fake-token" },
    };
    const first = (try pollRound(arena, std.testing.allocator, io, settings, null)).complete;
    try std.testing.expect(!first.arrived);
    const arrival = (try pollRound(arena, std.testing.allocator, io, settings, first.cursor)).complete;
    try std.testing.expect(arrival.arrived);
    const unchanged = (try pollRound(arena, std.testing.allocator, io, settings, arrival.cursor)).complete;
    try std.testing.expect(!unchanged.arrived);
    try std.testing.expectEqual(@as(u32, 1), (try pollRound(arena, std.testing.allocator, io, settings, unchanged.cursor)).throttled);
    try std.testing.expectEqual(.expired, try pollRound(arena, std.testing.allocator, io, settings, unchanged.cursor));
    try server.await(io);
}

const GraphEvents = struct {
    connected: std.atomic.Value(u32) = .init(0),
    arrivals: std.atomic.Value(u32) = .init(0),

    fn receive(context: *anyopaque, event: events.Event) !void {
        const self: *GraphEvents = @ptrCast(@alignCast(context));
        try std.testing.expectEqualStrings("fake-outlook", event.account);
        try std.testing.expectEqualStrings("inbox", event.mailbox);
        try std.testing.expectEqual(.msgraph, event.backend);
        try std.testing.expectEqual(.poll, event.method);
        switch (event.kind) {
            .session_opened => _ = self.connected.fetchAdd(1, .release),
            .mail_arrived => _ = self.arrivals.fetchAdd(1, .release),
        }
    }
};

test "Graph watcher emits one reconnect and one arrival across paginated polling rounds" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    var fake = try Io.concurrent(io, fakeGraph, .{ io, &listener, origin });
    defer fake.cancel(io) catch {};
    const settings: config.Graph = .{
        .endpoint = try std.fmt.allocPrint(arena, "{s}/v1.0", .{origin}),
        .credential = .{ .raw = "fake-token" },
        .poll_seconds = 1,
    };
    var events_record: GraphEvents = .{};
    var task = try Io.concurrent(io, watch, .{
        std.testing.allocator,                                                        io, "fake-outlook", settings,
        events.Listener{ .context = &events_record, .receive = GraphEvents.receive },
    });
    defer task.cancel(io) catch {};
    try fake.await(io);
    try std.testing.expectEqual(@as(u32, 1), events_record.connected.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), events_record.arrivals.load(.acquire));
}

fn rotatingGraph(io: Io, server: *Io.net.Server, origin: []const u8, dir: Io.Dir) anyerror!void {
    const initial = "/v1.0/me/mailFolders/inbox/messages/delta?changeType=created&$select=id";
    const address = "/v1.0/me/mailFolders/inbox/messages/delta?delta=";
    for (0..6) |round| {
        const stream = try server.accept(io);
        defer stream.close(io);
        var rb: [4096]u8 = undefined;
        var wb: [4096]u8 = undefined;
        var reader = stream.reader(io, &rb);
        var writer = stream.writer(io, &wb);
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const expected = switch (round) {
            0, 1, 5 => initial,
            2, 3 => address ++ "one",
            4 => address ++ "two",
            else => unreachable,
        };
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "GET {s} HTTP/1.1\r", .{expected}), (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream);
        const expected_token = if (round == 0) "expired-token" else "fresh-token";
        var authorized = false;
        while (true) {
            const header = (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
            if (mem.eql(u8, header, "\r")) break;
            if (std.ascii.eqlIgnoreCase(header, try std.fmt.allocPrint(arena, "Authorization: Bearer {s}\r", .{expected_token}))) authorized = true;
        }
        try std.testing.expect(authorized);
        if (round == 0) {
            // Simulate the credential command obtaining a refreshed token.
            try dir.writeFile(io, .{ .sub_path = "token", .data = "fresh-token\n", .flags = .{ .permissions = .fromMode(0o600) } });
            try writer.interface.writeAll("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else if (round == 2) {
            // Disconnect before the response. The last successful cursor
            // must be reused on the next connection.
            continue;
        } else if (round == 4) {
            try writer.interface.writeAll("HTTP/1.1 410 Gone\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else {
            const cursor = switch (round) {
                1 => "one",
                3 => "two",
                5 => "reset",
                else => unreachable,
            };
            const body = try std.json.Stringify.valueAlloc(arena, .{ .value = .{.{ .id = "message" }}, .@"@odata.deltaLink" = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ origin, address, cursor }) }, .{});
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        }
        try writer.interface.flush();
    }
}

test "Graph watcher refreshes expired credentials, preserves cursor after disconnect and restarts expired deltas" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "expired-token\n", .flags = .{ .permissions = .fromMode(0o600) } });
    const token_path = try tmp.dir.realPathFileAlloc(io, "token", arena);
    var server = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer server.deinit(io);
    const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    var fixture = try Io.concurrent(io, rotatingGraph, .{ io, &server, origin, tmp.dir });
    defer fixture.cancel(io) catch {};
    const settings: config.Graph = .{ .endpoint = try std.fmt.allocPrint(arena, "{s}/v1.0", .{origin}), .credential = .{ .command = &.{ "/bin/cat", token_path } }, .poll_seconds = 1 };
    var record: GraphEvents = .{};
    var task = try Io.concurrent(io, watch, .{ std.testing.allocator, io, "fake-outlook", settings, events.Listener{ .context = &record, .receive = GraphEvents.receive } });
    defer task.cancel(io) catch {};
    try timeout.run(void, io, 45, awaitRotatingGraph, .{ &fixture, io });
    for (0..100) |_| {
        if (record.connected.load(.acquire) >= 3) break;
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    // An accepted session_opened requests a complete inbox pull, including
    // messages missed during the disconnect or cursor reset.
    try std.testing.expectEqual(@as(u32, 3), record.connected.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), record.arrivals.load(.acquire));
}

fn awaitRotatingGraph(task: *Io.Future(anyerror!void), io: Io) !void {
    return task.await(io);
}
