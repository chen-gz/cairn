//! One fake Graph mailbox served through two loopback transports. The native
//! watcher uses HTTP. Neverest, whose Graph hostname is fixed, uses an HTTP
//! CONNECT proxy terminating TLS with a private fixture CA.
const std = @import("std");
const tls = @import("test_tls");
pub const native = @import("fake_graph_native.zig");
pub const gmail = @import("fake_gmail.zig");
pub const pim = @import("fake_graph_pim.zig");
pub const google = @import("fake_google_pim.zig");
pub const dav = @import("fake_dav.zig");
pub const contacts = @import("fake_cloud_contacts.zig");
pub const calendar_write = @import("fake_google_calendar_write.zig");
pub const graph_calendar = @import("fake_graph_calendar_write.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const graph = "https://graph.microsoft.com/v1.0/me";
const inbox = "/v1.0/me/mailFolders/id-inbox";
const Target = enum { graph, gmail, people, calendar, dav_card_root, dav_card_shard, dav_cal_root, dav_cal_shard, dav_plain };

pub const Server = struct {
    io: Io,
    watcher: Io.net.Server,
    proxy: Io.net.Server,
    context: *const tls.Context,
    messages: std.atomic.Value(u32) = .init(1),
    watch_polls: std.atomic.Value(u32) = .init(0),
    sync_reads: std.atomic.Value(u32) = .init(0),
    writes: std.atomic.Value(u32) = .init(0),
    errors: std.atomic.Value(u32) = .init(0),
    native_state: ?*native.State = null,
    gmail_state: ?*gmail.State = null,
    pim_state: ?*pim.State = null,
    google_state: ?*google.State = null,
    graph_contacts: ?*contacts.State = null,
    google_contacts: ?*contacts.State = null,
    google_calendar_write: ?*calendar_write.State = null,
    graph_calendar_write: ?*graph_calendar.State = null,
    dav_state: ?*dav.State = null,
    dav_plain: bool = false,

    pub fn init(io: Io, context: *const tls.Context) !Server {
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var watcher = try address.listen(io, .{});
        errdefer watcher.deinit(io);
        return .{ .io = io, .watcher = watcher, .proxy = try address.listen(io, .{}), .context = context };
    }

    pub fn deinit(self: *Server) void {
        self.watcher.deinit(self.io);
        self.proxy.deinit(self.io);
    }

    pub fn deliver(self: *Server) void {
        _ = self.messages.fetchAdd(1, .release);
    }

    pub fn serve(self: *Server, secure: bool) Io.Cancelable!void {
        var group: Io.Group = .init;
        defer group.cancel(self.io);
        const listener = if (secure) &self.proxy else &self.watcher;
        while (true) {
            const stream = listener.accept(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    _ = self.errors.fetchAdd(1, .release);
                    return;
                },
            };
            group.concurrent(self.io, connection, .{ self, stream, secure }) catch {
                stream.close(self.io);
                _ = self.errors.fetchAdd(1, .release);
                return;
            };
        }
    }

    fn connection(self: *Server, stream: Io.net.Stream, secure: bool) Io.Cancelable!void {
        defer stream.close(self.io);
        self.handle(stream, secure) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.EndOfStream, error.FixtureTlsPeerClosed, error.ReadFailed, error.WriteFailed => {},
            else => {
                _ = self.errors.fetchAdd(1, .release);
                std.log.err("Fake Graph {s}: {s}", .{ if (secure) "proxy" else "watcher", @errorName(err) });
            },
        };
    }

    fn handle(self: *Server, stream: Io.net.Stream, secure: bool) !void {
        var rb: [8192]u8 = undefined;
        var wb: [8192]u8 = undefined;
        var reader = stream.reader(self.io, &rb);
        var writer = stream.writer(self.io, &wb);
        if (!secure) {
            var plain: Plain = .{ .reader = &reader.interface, .writer = &writer.interface };
            return self.requests(&plain, if (self.dav_plain) .dav_plain else null);
        }
        const connect = mem.trimEnd(u8, (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream, "\r");
        const target: Target = if (mem.startsWith(u8, connect, "CONNECT graph.microsoft.com:443 HTTP/"))
            .graph
        else if (self.gmail_state != null and mem.startsWith(u8, connect, "CONNECT gmail.googleapis.com:443 HTTP/"))
            .gmail
        else if ((self.google_state != null or self.google_contacts != null) and mem.startsWith(u8, connect, "CONNECT people.googleapis.com:443 HTTP/"))
            .people
        else if ((self.google_state != null or self.google_calendar_write != null) and mem.startsWith(u8, connect, "CONNECT www.googleapis.com:443 HTTP/"))
            .calendar
        else if (self.dav_state != null and mem.startsWith(u8, connect, "CONNECT contacts.icloud.com:443 HTTP/"))
            .dav_card_root
        else if (self.dav_state != null and mem.startsWith(u8, connect, "CONNECT p123-contacts.icloud.com:443 HTTP/"))
            .dav_card_shard
        else if (self.dav_state != null and mem.startsWith(u8, connect, "CONNECT caldav.icloud.com:443 HTTP/"))
            .dav_cal_root
        else if (self.dav_state != null and mem.startsWith(u8, connect, "CONNECT p123-caldav.icloud.com:443 HTTP/"))
            .dav_cal_shard
        else
            return error.UnexpectedProxyDestination;
        while (true) {
            const header = mem.trimEnd(u8, (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream, "\r");
            if (header.len == 0) break;
        }
        try writer.interface.writeAll("HTTP/1.1 200 Connection established\r\n\r\n");
        try writer.interface.flush();
        if (reader.interface.bufferedLen() != 0) return error.UnexpectedProxyData;
        var session = try self.context.accept(self.io, stream);
        defer session.deinit();
        return self.requests(&session, target);
    }

    fn requests(self: *Server, peer: anytype, target: ?Target) !void {
        while (true) {
            var state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer state.deinit();
            const arena = state.allocator();
            var line: [16384]u8 = undefined;
            const first = try peer.line(&line);
            var words = mem.tokenizeScalar(u8, first, ' ');
            const method = try arena.dupe(u8, words.next() orelse return error.InvalidRequest);
            const path = try arena.dupe(u8, words.next() orelse return error.InvalidRequest);
            var length: usize = 0;
            var authorized = false;
            var depth: ?[]const u8 = null;
            var match: ?[]const u8 = null;
            var none_match: ?[]const u8 = null;
            const credential = switch (target orelse .graph) {
                .graph => "Bearer fake-graph-token",
                .gmail => "Bearer fake-gmail-token",
                .people => "Bearer fake-google-people-token",
                .calendar => "Bearer fake-google-calendar-token",
                .dav_card_root, .dav_card_shard, .dav_cal_root, .dav_cal_shard => "Basic Zml4dHVyZUBleGFtcGxlLmludmFsaWQ6ZmFrZS1kYXYtcGFzc3dvcmQ=",
                .dav_plain => "Bearer fake-dav-token",
            };
            while (true) {
                const header = try peer.line(&line);
                if (header.len == 0) break;
                if (startsIgnoreCase(header, "authorization:")) authorized = mem.eql(u8, mem.trim(u8, header[14..], " \t"), credential);
                if (startsIgnoreCase(header, "content-length:")) length = try std.fmt.parseInt(usize, mem.trim(u8, header[15..], " \t"), 10);
                if (startsIgnoreCase(header, "depth:")) depth = try arena.dupe(u8, mem.trim(u8, header[6..], " \t"));
                if (startsIgnoreCase(header, "if-match:")) match = try arena.dupe(u8, mem.trim(u8, header[9..], " \t"));
                if (startsIgnoreCase(header, "if-none-match:")) none_match = try arena.dupe(u8, mem.trim(u8, header[14..], " \t"));
            }
            if (!authorized or length > 1024 * 1024) return error.InvalidGraphCredentialOrBody;
            const body = try arena.alloc(u8, length);
            try peer.readExact(body);
            const response = if (target) |which|
                switch (which) {
                    .graph => if (self.graph_contacts) |cloud| cloud.respond(arena, method, path, match, body) else if (self.graph_calendar_write) |cloud| cloud.respond(arena, method, path, match, body) else self.secureResponse(arena, method, path, body),
                    .gmail => self.gmail_state.?.respond(arena, method, path, body),
                    .people => if (self.google_contacts) |cloud| cloud.respond(arena, method, path, match, body) else self.google_state.?.people(arena, method, path, body),
                    .calendar => if (self.google_calendar_write) |cloud| cloud.respond(arena, method, path, match, body) else self.google_state.?.calendar(arena, method, path, body),
                    .dav_card_root => self.dav_state.?.respond(arena, .card_root, method, path, depth, body),
                    .dav_card_shard => self.dav_state.?.respond(arena, .card_shard, method, path, depth, body),
                    .dav_cal_root => self.dav_state.?.respond(arena, .cal_root, method, path, depth, body),
                    .dav_cal_shard => self.dav_state.?.respond(arena, .cal_shard, method, path, depth, body),
                    .dav_plain => if (mem.startsWith(u8, path, "/write-")) self.dav_state.?.writeFixture(arena, method, path, depth, match, none_match, body) else self.dav_state.?.respond(arena, .plain, method, path, depth, body),
                }
            else
                self.watchResponse(arena, method, path);
            const reply = response catch |err| {
                if (err == error.FixtureGraphReplyLost) return;
                std.log.err("Unexpected fake Graph request {s} {s}: {s}", .{ method, path, @errorName(err) });
                try peer.writeAll("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return err;
            };
            try peer.writeAll(try std.fmt.allocPrint(arena, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ reply.status, if (reply.status == 200) "OK" else "Fixture", reply.content_type, reply.body.len }));
            for (reply.headers) |header| try peer.writeAll(try std.fmt.allocPrint(arena, "{s}: {s}\r\n", .{ header.name, header.value }));
            try peer.writeAll("\r\n");
            try peer.writeAll(reply.body);
            return;
        }
    }

    fn secureResponse(self: *Server, arena: Allocator, method: []const u8, path: []const u8, body: []const u8) !Reply {
        if (self.pim_state) |state| if (pim.State.matches(path)) return state.respond(arena, method, path, body);
        if (self.native_state) |state| return state.respond(arena, method, path, body);
        return self.syncResponse(arena, method, path, body);
    }

    fn watchResponse(self: *Server, arena: Allocator, method: []const u8, path: []const u8) !Reply {
        if (!mem.eql(u8, method, "GET") or !mem.startsWith(u8, path, "/v1.0/me/mailFolders/inbox/messages/delta?")) return error.UnexpectedWatchRequest;
        const initial = mem.find(u8, path, "changeType=created") != null;
        const count = self.messages.load(.acquire);
        const after = if (initial) 0 else try cursor(path, "watch");
        const rows = try arena.alloc(struct { id: []const u8 }, count -| after);
        for (rows, 0..) |*row, i| row.* = .{ .id = try std.fmt.allocPrint(arena, "m{d}", .{after + i + 1}) };
        const link = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=watch{d}", .{ self.watcher.socket.address.getPort(), count });
        _ = self.watch_polls.fetchAdd(1, .release);
        return json(arena, .{ .value = rows, .@"@odata.deltaLink" = link });
    }

    fn syncResponse(self: *Server, arena: Allocator, method: []const u8, path: []const u8, body: []const u8) !Reply {
        _ = self.sync_reads.fetchAdd(1, .release);
        if (mem.eql(u8, method, "POST") and mem.startsWith(u8, path, "/v1.0/$batch")) {
            const Batch = struct { requests: []const struct { id: []const u8, method: []const u8, url: []const u8 } };
            const batch = try std.json.parseFromSliceLeaky(Batch, arena, body, .{ .ignore_unknown_fields = true });
            const Response = struct { id: []const u8, status: u16 = 200, body: std.json.Value };
            const responses = try arena.alloc(Response, batch.requests.len);
            for (batch.requests, responses) |request, *response| {
                if (!mem.eql(u8, request.method, "GET")) {
                    _ = self.writes.fetchAdd(1, .release);
                    return error.RemoteWrite;
                }
                const result = try self.syncResponse(arena, request.method, try std.fmt.allocPrint(arena, "/v1.0{s}", .{request.url}), "");
                const value = if (mem.eql(u8, result.content_type, "message/rfc822")) blk: {
                    const encoder = std.base64.standard.Encoder;
                    const encoded = try arena.alloc(u8, encoder.calcSize(result.body.len));
                    break :blk std.json.Value{ .string = encoder.encode(encoded, result.body) };
                } else try std.json.parseFromSliceLeaky(std.json.Value, arena, result.body, .{});
                response.* = .{ .id = request.id, .body = value };
            }
            return json(arena, .{ .responses = responses });
        }
        if (!mem.eql(u8, method, "GET")) {
            _ = self.writes.fetchAdd(1, .release);
            return error.RemoteWrite;
        }
        const base = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
        if (mem.eql(u8, base, "/v1.0/me/mailFolders")) return json(arena, .{ .value = .{folder} });
        if (mem.eql(u8, base, "/v1.0/me/mailFolders/inbox") or mem.eql(u8, base, inbox)) return json(arena, folder);
        if (mem.startsWith(u8, base, "/v1.0/me/mailFolders/")) {
            if (mem.endsWith(u8, base, "/childFolders")) return json(arena, .{ .value = .{} });
            if (!mem.startsWith(u8, base, inbox ++ "/messages")) {
                // Role discovery may request other well-known folders.
                const name = base["/v1.0/me/mailFolders/".len..];
                return json(arena, .{ .id = name, .displayName = name, .childFolderCount = 0 });
            }
            const count = self.messages.load(.acquire);
            const is_delta = mem.endsWith(u8, base, "/delta");
            const after = if (is_delta and mem.find(u8, path, "sync") != null) try cursor(path, "sync") else 0;
            const rows = try arena.alloc(Message, count -| after);
            for (rows, 0..) |*row, i| row.* = try message(arena, @intCast(after + i + 1));
            if (!is_delta) return json(arena, .{ .value = rows });
            return json(arena, .{ .value = rows, .@"@odata.deltaLink" = try std.fmt.allocPrint(arena, graph ++ "/mailFolders/id-inbox/messages/delta?$deltatoken=sync{d}", .{count}) });
        }
        const messages_path = "/v1.0/me/messages/m";
        if (mem.startsWith(u8, base, messages_path)) {
            const suffix = base[messages_path.len..];
            const end = mem.findScalar(u8, suffix, '/') orelse suffix.len;
            const number = try std.fmt.parseInt(u32, suffix[0..end], 10);
            if (number == 0 or number > self.messages.load(.acquire)) return error.InvalidMessage;
            if (mem.endsWith(u8, base, "/$value") or mem.endsWith(u8, base, "/%24value")) return .{ .content_type = "message/rfc822", .body = try mime(arena, number) };
            return json(arena, try message(arena, number));
        }
        return error.UnknownGraphPath;
    }
};

const folder = .{ .id = "id-inbox", .displayName = "收件箱", .childFolderCount = 0 };
const Message = struct {
    id: []const u8,
    subject: []const u8,
    sentDateTime: []const u8 = "2026-12-29T10:00:00Z",
    receivedDateTime: []const u8 = "2026-12-29T10:00:00Z",
    isRead: bool = false,
    isDraft: bool = false,
    flag: struct { flagStatus: []const u8 = "notFlagged" } = .{},
    hasAttachments: bool = false,
    internetMessageId: []const u8,
    parentFolderId: []const u8 = "id-inbox",
};
fn message(arena: Allocator, number: u32) !Message {
    return .{ .id = try std.fmt.allocPrint(arena, "m{d}", .{number}), .subject = try std.fmt.allocPrint(arena, "Graph message {d}", .{number}), .internetMessageId = try std.fmt.allocPrint(arena, "<graph-{d}@example.invalid>", .{number}) };
}
fn mime(arena: Allocator, number: u32) ![]const u8 {
    return std.fmt.allocPrint(arena, "From: Sender <sender@example.invalid>\r\nTo: fixture@example.invalid\r\nSubject: Graph message {d}\r\nMessage-ID: <graph-{d}@example.invalid>\r\nDate: Tue, 29 Dec 2026 10:00:00 +0000\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nFake Graph body {d}\r\n", .{ number, number, number });
}
fn cursor(path: []const u8, prefix: []const u8) !u32 {
    const index = mem.find(u8, path, prefix) orelse return error.InvalidCursor;
    return std.fmt.parseInt(u32, path[index + prefix.len ..], 10);
}
const Reply = native.Reply;
fn json(arena: Allocator, value: anytype) !Reply {
    return .{ .body = try std.json.Stringify.valueAlloc(arena, value, .{}) };
}
fn startsIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}
const Plain = struct {
    reader: *Io.Reader,
    writer: *Io.Writer,
    fn line(self: *Plain, buffer: []u8) ![]const u8 {
        const value = mem.trimEnd(u8, (try self.reader.takeDelimiter('\n')) orelse return error.EndOfStream, "\r");
        if (value.len > buffer.len) return error.LineTooLong;
        @memcpy(buffer[0..value.len], value);
        return buffer[0..value.len];
    }
    fn writeAll(self: *Plain, bytes: []const u8) !void {
        try self.writer.writeAll(bytes);
        try self.writer.flush();
    }
    fn readExact(self: *Plain, bytes: []u8) !void {
        try self.reader.readSliceAll(bytes);
    }
};
