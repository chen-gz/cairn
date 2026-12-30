//! An isolated loopback IMAP mailbox for the packaged backend E2E test.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;

pub const Server = struct {
    io: Io,
    listener: Io.net.Server,
    messages: std.atomic.Value(u32) = .init(1),
    connections: std.atomic.Value(u32) = .init(0),
    idling: std.atomic.Value(u32) = .init(0),
    idle_rounds: std.atomic.Value(u32) = .init(0),
    disconnect_generation: std.atomic.Value(u32) = .init(0),
    disconnected: std.atomic.Value(u32) = .init(0),
    writes: std.atomic.Value(u32) = .init(0),
    oauth_token: ?[]const u8 = null,
    authentications: std.atomic.Value(u32) = .init(0),
    polls: std.atomic.Value(u32) = .init(0),

    pub fn init(io: Io) !Server {
        return .{ .io = io, .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}) };
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
    }

    pub fn port(self: *const Server) u16 {
        return self.listener.socket.address.getPort();
    }

    pub fn deliver(self: *Server) void {
        _ = self.messages.fetchAdd(1, .release);
    }

    pub fn dropIdleConnections(self: *Server) void {
        _ = self.disconnect_generation.fetchAdd(1, .release);
    }

    pub fn serve(self: *Server) Io.Cancelable!void {
        var connections: Io.Group = .init;
        defer connections.cancel(self.io);
        while (true) {
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    std.log.err("Fake IMAP listener: {s}", .{@errorName(err)});
                    return;
                },
            };
            _ = self.connections.fetchAdd(1, .release);
            connections.concurrent(self.io, serveConnection, .{ self, stream }) catch {
                stream.close(self.io);
                return;
            };
        }
    }

    fn serveConnection(self: *Server, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        self.connection(stream) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.EndOfStream, error.ReadFailed, error.WriteFailed => {},
            else => std.log.warn("Fake IMAP session: {s}", .{@errorName(err)}),
        };
    }

    fn connection(self: *Server, stream: Io.net.Stream) !void {
        var read_buffer: [8192]u8 = undefined;
        var write_buffer: [8192]u8 = undefined;
        var input = stream.reader(self.io, &read_buffer);
        var output = stream.writer(self.io, &write_buffer);
        const r = &input.interface;
        const w = &output.interface;
        const capabilities = if (self.oauth_token != null) "IMAP4rev1 UIDPLUS MOVE IDLE AUTH=XOAUTH2 SASL-IR" else "IMAP4rev1 UIDPLUS MOVE IDLE";
        // The Outlook watcher must authenticate with its distinct IMAP token.
        // Other loopback-only fixtures use synthetic preauthenticated mailboxes.
        try w.print("* {s} [CAPABILITY {s}] fake\r\n", .{ if (self.oauth_token != null) "OK" else "PREAUTH", capabilities });
        try w.flush();
        var authenticated = self.oauth_token == null;
        while (true) {
            const line = mem.trimEnd(u8, (try r.takeDelimiter('\n')) orelse return, "\r");
            const separator = mem.findScalar(u8, line, ' ') orelse return error.InvalidFakeCommand;
            var tag_buffer: [128]u8 = undefined;
            if (separator == 0 or separator > tag_buffer.len) return error.InvalidFakeCommand;
            @memcpy(tag_buffer[0..separator], line[0..separator]);
            const tag = tag_buffer[0..separator];
            const command = line[separator + 1 ..];
            const count = self.messages.load(.acquire);
            if (starts(command, "CAPABILITY")) {
                try w.print("* CAPABILITY {s}\r\n", .{capabilities});
            } else if (starts(command, "AUTHENTICATE XOAUTH2 ")) {
                const token = self.oauth_token orelse return error.UnexpectedAuthentication;
                const encoded = command["AUTHENTICATE XOAUTH2 ".len..];
                const decoder = std.base64.standard.Decoder;
                var decoded: [512]u8 = undefined;
                const length = try decoder.calcSizeForSlice(encoded);
                if (length > decoded.len) return error.InvalidAuthentication;
                try decoder.decode(decoded[0..length], encoded);
                var expected: [512]u8 = undefined;
                if (!mem.eql(u8, decoded[0..length], try std.fmt.bufPrint(&expected, "user=fixture@example.invalid\x01auth=Bearer {s}\x01\x01", .{token}))) return error.InvalidAuthentication;
                authenticated = true;
                _ = self.authentications.fetchAdd(1, .release);
            } else if (!authenticated) {
                return error.AuthenticationRequired;
            } else if (starts(command, "LIST") or starts(command, "LSUB")) {
                try w.writeAll("* LIST () \"/\" INBOX\r\n");
            } else if (starts(command, "SELECT") or starts(command, "EXAMINE")) {
                try w.print("* FLAGS (\\Seen \\Answered \\Flagged \\Deleted \\Draft)\r\n* {d} EXISTS\r\n* 0 RECENT\r\n* OK [UIDVALIDITY 1] fake\r\n* OK [UIDNEXT {d}] fake\r\n", .{ count, count + 1 });
            } else if (starts(command, "STATUS")) {
                _ = self.polls.fetchAdd(1, .release);
                try w.print("* STATUS INBOX (MESSAGES {d} UIDNEXT {d} UIDVALIDITY 1 UNSEEN {d})\r\n", .{ count, count + 1, count });
            } else if (starts(command, "UID SEARCH")) {
                try w.writeAll("* SEARCH");
                for (1..@as(usize, count) + 1) |uid| try w.print(" {d}", .{uid});
                try w.writeAll("\r\n");
            } else if (starts(command, "UID FETCH")) {
                try fetch(w, command, count);
            } else if (starts(command, "IDLE")) {
                try self.idle(stream, r, w, count);
            } else if (starts(command, "NOOP")) {
                _ = self.polls.fetchAdd(1, .release);
                try w.print("* {d} EXISTS\r\n", .{count});
            } else if (starts(command, "LOGOUT")) {
                try w.print("* BYE fake\r\n{s} OK done\r\n", .{tag});
                try w.flush();
                return;
            } else if (starts(command, "CLOSE") or starts(command, "UNSELECT") or starts(command, "ID")) {
                // No selected message is deleted on this read-only server.
            } else {
                // Any command that might write to the remote mailbox is a
                // regression. Refuse it and leave the mailbox unchanged.
                if (starts(command, "UID STORE") or starts(command, "STORE") or
                    starts(command, "APPEND") or starts(command, "UID MOVE") or
                    starts(command, "UID COPY") or starts(command, "EXPUNGE") or
                    starts(command, "UID EXPUNGE") or starts(command, "DELETE") or
                    starts(command, "CREATE") or starts(command, "RENAME"))
                {
                    _ = self.writes.fetchAdd(1, .monotonic);
                }
                std.log.warn("Fake IMAP rejected command: {s}", .{command});
                try w.print("{s} BAD unsupported\r\n", .{tag});
                try w.flush();
                continue;
            }
            try w.print("{s} OK done\r\n", .{tag});
            try w.flush();
        }
    }

    fn idle(self: *Server, stream: Io.net.Stream, reader: *Io.Reader, writer: *Io.Writer, initial_count: u32) !void {
        const generation = self.disconnect_generation.load(.acquire);
        try writer.writeAll("+ idling\r\n");
        try writer.flush();
        _ = self.idling.fetchAdd(1, .release);
        _ = self.idle_rounds.fetchAdd(1, .monotonic);
        defer _ = self.idling.fetchSub(1, .release);
        var count = initial_count;
        while (true) {
            try Io.checkCancel(self.io);
            if (self.disconnect_generation.load(.acquire) != generation) {
                _ = self.disconnected.fetchAdd(1, .release);
                return error.EndOfStream;
            }
            const next = self.messages.load(.acquire);
            if (next != count) {
                try writer.print("* {d} EXISTS\r\n", .{next});
                try writer.flush();
                count = next;
            }
            if (reader.bufferedLen() == 0) {
                var descriptors = [_]std.posix.pollfd{.{
                    .fd = stream.socket.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = try std.posix.poll(&descriptors, 100);
                if (ready == 0) continue;
            }
            const line = mem.trimEnd(u8, (try reader.takeDelimiter('\n')) orelse return error.EndOfStream, "\r");
            if (!std.ascii.eqlIgnoreCase(line, "DONE")) return error.InvalidFakeCommand;
            return;
        }
    }
};

fn starts(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

fn inSet(set: []const u8, uid: usize) bool {
    var parts = mem.splitScalar(u8, set, ',');
    while (parts.next()) |part| {
        if (mem.findScalar(u8, part, ':')) |colon| {
            const first = std.fmt.parseInt(usize, part[0..colon], 10) catch continue;
            const last = if (mem.eql(u8, part[colon + 1 ..], "*")) std.math.maxInt(usize) else std.fmt.parseInt(usize, part[colon + 1 ..], 10) catch continue;
            if (uid >= @min(first, last) and uid <= @max(first, last)) return true;
        } else if ((std.fmt.parseInt(usize, part, 10) catch 0) == uid) return true;
    }
    return false;
}

fn fetch(writer: *Io.Writer, command: []const u8, count: u32) !void {
    var words = mem.tokenizeScalar(u8, command, ' ');
    _ = words.next();
    _ = words.next();
    const set = words.next() orelse return error.InvalidFakeCommand;
    const section: ?[]const u8 = if (mem.find(u8, command, "BODY.PEEK[")) |start| blk: {
        const rest = command[start + "BODY.PEEK[".len ..];
        break :blk rest[0 .. mem.findScalar(u8, rest, ']') orelse return error.InvalidFakeCommand];
    } else null;
    for (1..@as(usize, count) + 1) |uid| {
        if (!inSet(set, uid)) continue;
        var header_buffer: [1024]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buffer, "Message-ID: <watcher-{d}@example.invalid>\r\nDate: Tue, 29 Dec 2026 10:00:00 +0000\r\n" ++
            "From: Watcher Fixture <sender@example.invalid>\r\nTo: fixture@example.invalid\r\nSubject: Watcher message {d}\r\n" ++
            "Content-Type: text/plain; charset=utf-8\r\n\r\n", .{ uid, uid });
        var body_buffer: [1200]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buffer, "{s}Fake incoming body {d}\r\n", .{ header, uid });
        try writer.print("* {d} FETCH (UID {d} FLAGS () RFC822.SIZE {d}", .{ uid, uid, body.len });
        if (section) |name| {
            const data = if (name.len == 0) body else header;
            try writer.print(" BODY[{s}] {{{d}}}\r\n{s}", .{ name, data.len, data });
        }
        try writer.writeAll(")\r\n");
    }
}
