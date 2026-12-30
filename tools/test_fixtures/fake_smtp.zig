//! Loopback-only SMTP fixture. It can reject a transaction or accept it
//! and close before the final reply, independently of the IMAP fixture.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;

pub const Mode = enum(u8) { accept, defer_body, reject_body, reject_recipient, lose_reply };

pub const Server = struct {
    io: Io,
    listener: Io.net.Server,
    mode: std.atomic.Value(u8) = .init(@backingInt(Mode.accept)),
    plain_auth: std.atomic.Value(u32) = .init(0),
    oauth_auth: std.atomic.Value(u32) = .init(0),
    handovers: std.atomic.Value(u32) = .init(0),
    accepted: std.atomic.Value(u32) = .init(0),
    errors: std.atomic.Value(u32) = .init(0),

    pub fn init(io: Io) !Server {
        return .{ .io = io, .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}) };
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
    }

    pub fn port(self: *const Server) u16 {
        return self.listener.socket.address.getPort();
    }

    pub fn setMode(self: *Server, mode: Mode) void {
        self.mode.store(@backingInt(mode), .release);
    }

    pub fn serve(self: *Server) Io.Cancelable!void {
        var group: Io.Group = .init;
        defer group.cancel(self.io);
        while (true) {
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            group.concurrent(self.io, connection, .{ self, stream }) catch {
                stream.close(self.io);
                return;
            };
        }
    }

    fn connection(self: *Server, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        self.session(stream) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                _ = self.errors.fetchAdd(1, .release);
                std.log.warn("fake SMTP session: {s}", .{@errorName(err)});
            },
        };
    }

    fn session(self: *Server, stream: Io.net.Stream) !void {
        try Io.checkCancel(self.io);
        var input_buffer: [8192]u8 = undefined;
        var output_buffer: [4096]u8 = undefined;
        var input = stream.reader(self.io, &input_buffer);
        var output = stream.writer(self.io, &output_buffer);
        const r = &input.interface;
        const w = &output.interface;
        const mode: Mode = @fromBackingInt(@intCast(self.mode.load(.acquire)));
        try send(w, "220 fixture.local ESMTP\r\n");
        if (!mem.eql(u8, try line(r), "EHLO [127.0.0.1]")) return error.InvalidEhlo;
        try send(w, "250-fixture.local\r\n250-AUTH PLAIN XOAUTH2\r\n250-8BITMIME\r\n250 SMTPUTF8\r\n");

        const auth = try line(r);
        if (mem.startsWith(u8, auth, "AUTH PLAIN ")) {
            var decoded: [512]u8 = undefined;
            const bytes = try decode(auth["AUTH PLAIN ".len..], &decoded);
            if (!mem.eql(u8, bytes, "\x00fixture@example.invalid\x00fake-password")) return error.InvalidAuthentication;
            _ = self.plain_auth.fetchAdd(1, .release);
        } else if (mem.startsWith(u8, auth, "AUTH XOAUTH2 ")) {
            var decoded: [512]u8 = undefined;
            const bytes = try decode(auth["AUTH XOAUTH2 ".len..], &decoded);
            if (!mem.eql(u8, bytes, "user=fixture@example.invalid\x01auth=Bearer fixture-oauth-token\x01\x01")) return error.InvalidAuthentication;
            _ = self.oauth_auth.fetchAdd(1, .release);
        } else return error.InvalidAuthentication;
        try send(w, "235 2.7.0 Authentication successful\r\n");

        if (!mem.eql(u8, try line(r), "MAIL FROM:<custom-sender@example.invalid>")) return error.InvalidEnvelopeSender;
        try send(w, "250 2.1.0 Sender accepted\r\n");
        if (!mem.eql(u8, try line(r), "RCPT TO:<recipient@example.invalid>")) return error.InvalidRecipient;
        try send(w, "250 2.1.5 Recipient accepted\r\n");
        if (!mem.eql(u8, try line(r), "RCPT TO:<hidden@example.invalid>")) return error.MissingBccRecipient;
        if (mode == .reject_recipient) {
            try send(w, "550 5.1.1 Recipient unavailable\r\n");
            // No DATA is allowed for a subset of the recipients.
            if (try r.takeDelimiter('\n') != null) return error.PartialDelivery;
            return;
        }
        try send(w, "250 2.1.5 Recipient accepted\r\n");
        if (!mem.eql(u8, try line(r), "DATA")) return error.InvalidDataCommand;
        try send(w, "354 End data with <CRLF>.<CRLF>\r\n");

        var headers = true;
        var dots = false;
        var other_dots = false;
        var has_from = false;
        while (true) {
            const value = try line(r);
            if (mem.eql(u8, value, ".")) break;
            if (headers) {
                if (std.ascii.startsWithIgnoreCase(value, "bcc:") or mem.find(u8, value, "hidden@example.invalid") != null) return error.BccExposed;
                if (mem.eql(u8, value, "From: custom-sender@example.invalid")) has_from = true;
                if (value.len == 0) headers = false;
            } else {
                if (mem.eql(u8, value, "..")) dots = true;
                if (mem.eql(u8, value, "...last")) other_dots = true;
            }
        }
        if (!has_from or !dots or !other_dots or headers) return error.InvalidMessageFraming;
        _ = self.handovers.fetchAdd(1, .release);
        switch (mode) {
            .defer_body => try send(w, "451 4.3.0 Try again later\r\n"),
            .reject_body => try send(w, "554 5.7.1 Message rejected\r\n"),
            .accept, .lose_reply => {
                _ = self.accepted.fetchAdd(1, .release);
                if (mode == .accept) try send(w, "250 2.0.0 Queued\r\n");
            },
            .reject_recipient => unreachable,
        }
    }
};

fn decode(encoded: []const u8, buffer: []u8) ![]const u8 {
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(encoded);
    if (size > buffer.len) return error.AuthenticationTooLarge;
    try decoder.decode(buffer[0..size], encoded);
    return buffer[0..size];
}

fn line(r: *Io.Reader) ![]const u8 {
    const value = (try r.takeDelimiter('\n')) orelse return error.EndOfStream;
    if (value.len == 0 or value[value.len - 1] != '\r') return error.InvalidLineEnding;
    return value[0 .. value.len - 1];
}

fn send(w: *Io.Writer, data: []const u8) !void {
    try w.writeAll(data);
    try w.flush();
}
