//! Read-only IMAP mailbox monitoring, with TLS, SASL and IDLE.
const std = @import("std");
const config = @import("config.zig");
const events = @import("event.zig");
const timeout = @import("timeout.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Tls = std.crypto.tls.Client;

const io_timeout_seconds: u32 = 30;
const max_line_bytes: usize = 64 * 1024;

pub const Transport = enum { tls, starttls, local_plain };
pub const Endpoint = struct {
    host: []const u8,
    port: u16,
    transport: Transport,

    pub fn parse(arena: Allocator, server: []const u8, starttls: ?bool) !Endpoint {
        const url = if (mem.find(u8, server, "://") != null) server else try std.fmt.allocPrint(arena, "{s}://{s}", .{
            if (starttls orelse false) "imap" else "imaps", server,
        });
        const uri = try std.Uri.parse(url);
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidImapServer;
        if (uri.path.toRawMaybeAlloc(arena)) |path| {
            if (path.len != 0 and !mem.eql(u8, path, "/")) return error.InvalidImapServer;
        } else |err| return err;
        const host = try (uri.host orelse return error.InvalidImapServer).toRawMaybeAlloc(arena);
        if (host.len == 0) return error.InvalidImapServer;
        const secure = std.ascii.eqlIgnoreCase(uri.scheme, "imaps");
        if (!secure and !std.ascii.eqlIgnoreCase(uri.scheme, "imap")) return error.InvalidImapServer;
        const transport: Transport = if (secure) .tls else if (starttls orelse true) .starttls else .local_plain;
        if (transport == .local_plain and !isLoopback(host)) return error.InsecureImapServer;
        return .{ .host = host, .port = uri.port orelse if (secure) @as(u16, 993) else 143, .transport = transport };
    }
};

pub fn isLoopback(host: []const u8) bool {
    const address = Io.net.IpAddress.parse(host, 0) catch return std.ascii.eqlIgnoreCase(host, "localhost");
    return switch (address) {
        .ip4 => |ip| ip.bytes[0] == 127,
        .ip6 => |ip| mem.eql(u8, &ip.bytes, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

fn connectSocket(io: Io, endpoint: Endpoint) !Io.net.Stream {
    const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream, .protocol = .tcp };
    return if (Io.net.IpAddress.parse(endpoint.host, endpoint.port)) |address|
        address.connect(io, options)
    else |_|
        (try Io.net.HostName.init(endpoint.host)).connect(io, endpoint.port, options);
}

fn connectTimed(io: Io, endpoint: Endpoint) !Io.net.Stream {
    // Zig 0.17's threaded POSIX backend does not implement the timeout
    // parameter on connect. Race the cancelable connect against a timer,
    // closing any successful connection that loses that race.
    const Completion = union(enum) { stream: anyerror!Io.net.Stream, timer: Io.Cancelable!void };
    var buffer: [2]Completion = undefined;
    var select = Io.Select(Completion).init(io, &buffer);
    defer while (select.cancel()) |remaining| switch (remaining) {
        .stream => |result| if (result) |stream| stream.close(io) else |_| {},
        .timer => {},
    };
    try select.concurrent(.stream, connectSocket, .{ io, endpoint });
    try select.concurrent(.timer, Io.sleep, .{ io, .fromSeconds(io_timeout_seconds), .awake });
    return switch (try select.await()) {
        .stream => |result| result,
        .timer => |timer| blk: {
            try timer;
            break :blk error.NetworkTimeout;
        },
    };
}

/// Cancellable line-oriented TLS transport shared by IMAP and SMTP.
pub const Connection = struct {
    io: Io,
    arena: Allocator,
    stream: Io.net.Stream,
    stream_reader: Io.net.Stream.Reader,
    stream_writer: Io.net.Stream.Writer,
    ca: std.crypto.Certificate.Bundle = .empty,
    ca_lock: Io.RwLock = .init,
    tls: ?Tls = null,

    pub fn open(arena: Allocator, io: Io, endpoint: Endpoint) !*Connection {
        const stream = try connectTimed(io, endpoint);
        errdefer stream.close(io);
        const result = try arena.create(Connection);
        result.* = .{
            .arena = arena,
            .io = io,
            .stream = stream,
            .stream_reader = stream.reader(io, try arena.alloc(u8, max_line_bytes)),
            .stream_writer = stream.writer(io, try arena.alloc(u8, Tls.min_buffer_len)),
        };
        return result;
    }

    pub fn close(self: *Connection) void {
        self.stream.close(self.io);
        self.ca.deinit(self.arena);
    }

    fn transportError(self: *Connection, err: anyerror) anyerror {
        if (self.stream_reader.err) |read_err| if (read_err == error.Canceled) return error.Canceled;
        if (self.stream_writer.err) |write_err| if (write_err == error.Canceled) return error.Canceled;
        return err;
    }

    fn upgrade(self: *Connection, host: []const u8, extra_ca: ?[]const u8) !void {
        const now = Io.Clock.real.now(self.io);
        try self.ca.rescan(self.arena, self.io, now);
        if (extra_ca) |path| try self.ca.addCertsFromFilePathAbsolute(self.arena, self.io, now, path);
        try attachTls(self, host, .{ .gpa = self.arena, .lock = &self.ca_lock, .bundle = &self.ca }, now);
    }

    pub const CertificateBundle = struct {
        gpa: Allocator,
        lock: *Io.RwLock,
        bundle: *std.crypto.Certificate.Bundle,
    };

    fn attachTls(self: *Connection, host: []const u8, ca: CertificateBundle, now: Io.Timestamp) !void {
        // A plaintext server or CONNECT proxy must not smuggle bytes across
        // the boundary before the authenticated TLS handshake.
        if (self.tls != null or self.stream_reader.interface.bufferedLen() != 0) return error.UnexpectedStartTlsData;
        var entropy: [Tls.Options.entropy_len]u8 = undefined;
        try self.io.randomSecure(&entropy);
        self.tls = Tls.init(&self.stream_reader.interface, &self.stream_writer.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = ca.gpa, .io = self.io, .lock = ca.lock, .bundle = ca.bundle } },
            .read_buffer = try self.arena.alloc(u8, max_line_bytes + Tls.min_buffer_len),
            .write_buffer = try self.arena.alloc(u8, Tls.min_buffer_len),
            .entropy = &entropy,
            .realtime_now = now,
        }) catch |err| return self.transportError(err);
    }

    pub fn startTls(self: *Connection, host: []const u8, extra_ca: ?[]const u8) !void {
        try timeout.run(void, self.io, io_timeout_seconds, upgrade, .{ self, host, extra_ca });
    }

    pub fn startTlsWithBundle(self: *Connection, host: []const u8, ca: CertificateBundle) !void {
        try timeout.run(void, self.io, io_timeout_seconds, attachTls, .{ self, host, ca, Io.Clock.real.now(self.io) });
    }

    pub fn reader(self: *Connection) *Io.Reader {
        return if (self.tls) |*session| &session.reader else &self.stream_reader.interface;
    }

    fn writer(self: *Connection) *Io.Writer {
        return if (self.tls) |*session| &session.writer else &self.stream_writer.interface;
    }

    fn readLine(self: *Connection) ![]const u8 {
        const line = self.reader().takeDelimiter('\n') catch |err| return self.transportError(err);
        return mem.trimEnd(u8, line orelse return error.ImapDisconnected, "\r");
    }

    pub fn readTimed(self: *Connection) ![]const u8 {
        return timeout.run([]const u8, self.io, io_timeout_seconds, readLine, .{self});
    }

    pub fn send(self: *Connection, bytes: []const u8) !void {
        self.writer().writeAll(bytes) catch |err| return self.transportError(err);
        self.writer().flush() catch |err| return self.transportError(err);
        self.stream_writer.interface.flush() catch |err| return self.transportError(err);
    }

    pub fn sendTimed(self: *Connection, bytes: []const u8) !void {
        try timeout.run(void, self.io, io_timeout_seconds, send, .{ self, bytes });
    }

    /// Block on an IMAP line until the IDLE renewal deadline. If the timer
    /// wins, join the canceled reader before sending DONE on the connection.
    /// A line that completed concurrently with the timer is still delivered.
    fn readUntil(self: *Connection, deadline: Io.Clock.Timestamp) !?[]const u8 {
        const Completion = union(enum) { line: anyerror![]const u8, timer: Io.Cancelable!void };
        var buffer: [2]Completion = undefined;
        var select = Io.Select(Completion).init(self.io, &buffer);
        defer select.cancelDiscard();
        try select.concurrent(.line, readLine, .{self});
        try select.concurrent(.timer, Io.Clock.Timestamp.wait, .{ deadline, self.io });
        switch (try select.await()) {
            .line => |result| return try result,
            .timer => |timer| {
                try timer;
                if (select.cancel()) |remaining| switch (remaining) {
                    .line => |result| return result catch |err| switch (err) {
                        error.Canceled => {
                            // A canceled stream read leaves buffered bytes
                            // intact. Clear its diagnostic before continuing.
                            self.stream_reader.err = null;
                            try Io.checkCancel(self.io);
                            return null;
                        },
                        else => return err,
                    },
                    .timer => unreachable,
                };
                return null;
            },
        }
    }
};

const Capabilities = struct {
    idle: bool = false,
    plain: bool = false,
    xoauth2: bool = false,
    sasl_ir: bool = false,
    starttls: bool = false,
    login_disabled: bool = false,
    uidplus: bool = false,
    condstore: bool = false,

    fn update(self: *Capabilities, line: []const u8) void {
        if (!startsIgnoreCase(line, "* CAPABILITY ")) return;
        var words = mem.tokenizeScalar(u8, line["* CAPABILITY ".len..], ' ');
        while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "IDLE") or std.ascii.eqlIgnoreCase(word, "IMAP4rev2")) self.idle = true;
            if (std.ascii.eqlIgnoreCase(word, "AUTH=PLAIN")) self.plain = true;
            if (std.ascii.eqlIgnoreCase(word, "AUTH=XOAUTH2")) self.xoauth2 = true;
            if (std.ascii.eqlIgnoreCase(word, "SASL-IR")) self.sasl_ir = true;
            if (std.ascii.eqlIgnoreCase(word, "STARTTLS")) self.starttls = true;
            if (std.ascii.eqlIgnoreCase(word, "LOGINDISABLED")) self.login_disabled = true;
            if (std.ascii.eqlIgnoreCase(word, "UIDPLUS") or std.ascii.eqlIgnoreCase(word, "IMAP4rev2")) self.uidplus = true;
            if (std.ascii.eqlIgnoreCase(word, "CONDSTORE") or std.ascii.eqlIgnoreCase(word, "QRESYNC")) self.condstore = true;
        }
    }
};

fn startsIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

const Observed = struct {
    exists: ?u64 = null,
    uid_next: ?u64 = null,
    uid_validity: ?u64 = null,

    fn increase(previous: *?u64, next: u64) bool {
        const arrived = if (previous.*) |old| next > old else false;
        previous.* = next;
        return arrived;
    }

    fn numericResponse(line: []const u8, key: []const u8) ?u64 {
        var words = mem.tokenizeAny(u8, line, " []()\t");
        while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, key)) return std.fmt.parseInt(u64, words.next() orelse return null, 10) catch null;
        }
        return null;
    }

    // Only EXISTS growth, a UIDNEXT increase or a UIDVALIDITY reset can
    // represent new mail. FETCH/flag updates and removals do not.
    fn update(self: *Observed, line: []const u8) bool {
        var arrived = false;
        if (startsIgnoreCase(line, "* STATUS ")) {
            if (numericResponse(line, "MESSAGES")) |next| arrived = increase(&self.exists, next) or arrived;
            if (numericResponse(line, "UIDNEXT")) |next| arrived = increase(&self.uid_next, next) or arrived;
            if (numericResponse(line, "UIDVALIDITY")) |next| {
                if (self.uid_validity) |previous| if (next != previous) {
                    arrived = true;
                    self.uid_next = null;
                };
                self.uid_validity = next;
            }
            return arrived;
        }
        if (startsIgnoreCase(line, "* OK [")) {
            if (numericResponse(line, "UIDNEXT")) |next| arrived = increase(&self.uid_next, next) or arrived;
            if (numericResponse(line, "UIDVALIDITY")) |next| {
                if (self.uid_validity) |previous| if (next != previous) {
                    arrived = true;
                    self.uid_next = null;
                };
                self.uid_validity = next;
            }
            return arrived;
        }
        if (!mem.startsWith(u8, line, "* ")) return false;
        var words = mem.tokenizeScalar(u8, line[2..], ' ');
        const count = std.fmt.parseInt(u64, words.next() orelse return false, 10) catch return false;
        const kind = words.next() orelse return false;
        if (std.ascii.eqlIgnoreCase(kind, "EXISTS")) return increase(&self.exists, count);
        if (std.ascii.eqlIgnoreCase(kind, "EXPUNGE")) {
            if (self.exists) |previous| self.exists = previous -| 1;
        }
        return false;
    }
};

/// Authenticated IMAP transport shared with the synchronization owner.
pub const Session = struct {
    connection: *Connection,
    listener: ?events.Listener,
    account: []const u8,
    config: config.Imap,
    caps: Capabilities = .{},
    observed: Observed = .{},
    watching: bool = false,
    next_tag: u32 = 0,

    pub fn open(arena: Allocator, io: Io, name: []const u8, settings: config.Imap, listener: ?events.Listener, extra_ca: ?[]const u8) !Session {
        const endpoint = try Endpoint.parse(arena, settings.server, settings.starttls);
        const connection = try Connection.open(arena, io, endpoint);
        errdefer connection.close();
        if (endpoint.transport == .tls) try connection.startTls(endpoint.host, extra_ca);
        var session: Session = .{ .connection = connection, .listener = listener, .account = name, .config = settings };
        const greeting = try connection.readTimed();
        const preauthenticated = startsIgnoreCase(greeting, "* PREAUTH");
        if (!preauthenticated and !startsIgnoreCase(greeting, "* OK")) return error.ImapInvalidGreeting;
        try session.command("CAPABILITY");
        if (endpoint.transport == .starttls) {
            if (preauthenticated or !session.caps.starttls) return error.ImapStartTlsUnavailable;
            try session.command("STARTTLS");
            try connection.startTls(endpoint.host, extra_ca);
            session.caps = .{};
            try session.command("CAPABILITY");
        }
        if (!preauthenticated) {
            const credential = try settings.credential.resolve(arena, io);
            try session.authenticate(credential);
            session.caps = .{};
            try session.command("CAPABILITY");
        }
        return session;
    }

    pub fn close(self: *Session) void {
        self.connection.close();
    }

    pub fn beginCommand(self: *Session, buffer: []u8, value: []const u8) ![]const u8 {
        const command_tag = try self.tag(buffer);
        try self.writeCommand(command_tag, value);
        return command_tag;
    }

    pub fn supportsUidPlus(self: *const Session) bool {
        return self.caps.uidplus;
    }

    pub fn supportsCondstore(self: *const Session) bool {
        return self.caps.condstore;
    }

    pub fn observedMessageCount(self: *const Session) ?u64 {
        return self.observed.exists;
    }

    pub const Reply = union(enum) { data: []const u8, complete: []const u8 };

    /// Retain the tagged OK response for UIDPLUS response codes.
    pub fn readReply(self: *Session, command_tag: []const u8) !Reply {
        const line = try self.connection.readTimed();
        if (tagged(line, command_tag)) |ok| {
            if (!ok) return if (rejected(line, command_tag)) error.ImapCommandRejected else error.ImapInvalidResponse;
            return .{ .complete = line };
        }
        try self.observe(line);
        return .{ .data = line };
    }

    /// Returns an untagged response, or null on successful command completion.
    /// A caller encountering a literal marker consumes its exact octets first.
    pub fn readResponse(self: *Session, command_tag: []const u8) !?[]const u8 {
        return switch (try self.readReply(command_tag)) {
            .data => |line| line,
            .complete => null,
        };
    }

    /// Send the body of a synchronizing literal only after the server accepts
    /// its declared length. The caller owns the tagged completion response.
    pub fn writeLiteral(self: *Session, command_tag: []const u8, buffer: []const u8) !void {
        try self.continuation(command_tag);
        try self.connection.sendTimed(buffer);
        try self.connection.sendTimed("\r\n");
    }

    fn readExact(self: *Session, buffer: []u8) !void {
        self.connection.reader().readSliceAll(buffer) catch |err| return self.connection.transportError(err);
    }

    pub fn readLiteral(self: *Session, buffer: []u8) !void {
        try timeout.run(void, self.connection.io, io_timeout_seconds, readExact, .{ self, buffer });
    }

    fn emit(self: *Session, kind: events.Kind) !void {
        const listener = self.listener orelse return;
        try listener.emit(.{
            .account = self.account,
            .backend = .imap,
            .mailbox = self.config.mailbox,
            .kind = kind,
        });
    }

    fn tag(self: *Session, buffer: []u8) ![]const u8 {
        self.next_tag = std.math.add(u32, self.next_tag, 1) catch return error.ImapTagOverflow;
        return std.fmt.bufPrint(buffer, "C{d}", .{self.next_tag});
    }

    fn writeCommand(self: *Session, command_tag: []const u8, value: []const u8) !void {
        // Authentication material never leaves this temporary allocation
        // except on the already authenticated transport.
        const arena = self.connection.arena;
        const bytes = try std.fmt.allocPrint(arena, "{s} {s}\r\n", .{ command_tag, value });
        defer arena.free(bytes);
        defer std.crypto.secureZero(u8, bytes);
        try self.connection.sendTimed(bytes);
    }

    fn observe(self: *Session, line: []const u8) !void {
        if (startsIgnoreCase(line, "* BYE")) return error.ImapDisconnected;
        self.caps.update(line);
        if (self.observed.update(line) and self.watching) try self.emit(.mail_arrived);
    }

    fn tagged(line: []const u8, command_tag: []const u8) ?bool {
        if (line.len <= command_tag.len or !mem.startsWith(u8, line, command_tag) or line[command_tag.len] != ' ') return null;
        const status = line[command_tag.len + 1 ..];
        const token = status[0 .. mem.findScalar(u8, status, ' ') orelse status.len];
        return std.ascii.eqlIgnoreCase(token, "OK");
    }

    fn rejected(line: []const u8, command_tag: []const u8) bool {
        const status = line[command_tag.len + 1 ..];
        const token = status[0 .. mem.findScalar(u8, status, ' ') orelse status.len];
        return std.ascii.eqlIgnoreCase(token, "NO") or std.ascii.eqlIgnoreCase(token, "BAD");
    }

    fn waitTagged(self: *Session, command_tag: []const u8) !void {
        for (0..4096) |_| {
            const line = try self.connection.readTimed();
            if (tagged(line, command_tag)) |ok| {
                if (!ok) return error.ImapCommandRejected;
                return;
            }
            try self.observe(line);
        }
        return error.ImapResponseTooLong;
    }

    fn continuation(self: *Session, command_tag: []const u8) !void {
        for (0..4096) |_| {
            const line = try self.connection.readTimed();
            if (mem.startsWith(u8, line, "+")) return;
            if (tagged(line, command_tag) != null) return if (rejected(line, command_tag)) error.ImapCommandRejected else error.ImapInvalidResponse;
            try self.observe(line);
        }
        return error.ImapResponseTooLong;
    }

    pub fn command(self: *Session, value: []const u8) !void {
        var buffer: [24]u8 = undefined;
        const command_tag = try self.tag(&buffer);
        try self.writeCommand(command_tag, value);
        try self.waitTagged(command_tag);
    }

    fn authenticate(self: *Session, credential: []const u8) !void {
        const arena = self.connection.arena;
        const username = self.config.username;
        if (username.len == 0 or mem.findAny(u8, username, "\r\n\x00\x01") != null) return error.InvalidUsername;
        if (self.config.mechanism == .plain and !self.caps.plain) {
            if (self.caps.login_disabled) return error.ImapAuthenticationUnavailable;
            const user = try quote(arena, username);
            const password = try quote(arena, credential);
            defer std.crypto.secureZero(u8, password);
            const command_value = try std.fmt.allocPrint(arena, "LOGIN {s} {s}", .{ user, password });
            defer std.crypto.secureZero(u8, command_value);
            try self.command(command_value);
            return;
        }
        if (self.config.mechanism == .xoauth2 and !self.caps.xoauth2) return error.ImapAuthenticationUnavailable;
        const raw = switch (self.config.mechanism) {
            .plain => try std.fmt.allocPrint(arena, "\x00{s}\x00{s}", .{ username, credential }),
            .xoauth2 => try std.fmt.allocPrint(arena, "user={s}\x01auth=Bearer {s}\x01\x01", .{ username, credential }),
        };
        defer std.crypto.secureZero(u8, raw);
        const encoder = std.base64.standard.Encoder;
        const encoded = try arena.alloc(u8, encoder.calcSize(raw.len));
        defer std.crypto.secureZero(u8, encoded);
        _ = encoder.encode(encoded, raw);
        const mechanism = if (self.config.mechanism == .plain) "PLAIN" else "XOAUTH2";
        var tag_buffer: [24]u8 = undefined;
        const command_tag = try self.tag(&tag_buffer);
        if (self.config.sasl_ir orelse self.caps.sasl_ir) {
            const command_value = try std.fmt.allocPrint(arena, "AUTHENTICATE {s} {s}", .{ mechanism, encoded });
            defer std.crypto.secureZero(u8, command_value);
            try self.writeCommand(command_tag, command_value);
        } else {
            const command_value = try std.fmt.allocPrint(arena, "AUTHENTICATE {s}", .{mechanism});
            try self.writeCommand(command_tag, command_value);
            try self.continuation(command_tag);
            const response = try std.fmt.allocPrint(arena, "{s}\r\n", .{encoded});
            defer std.crypto.secureZero(u8, response);
            try self.connection.sendTimed(response);
        }
        for (0..4096) |_| {
            const line = try self.connection.readTimed();
            if (tagged(line, command_tag)) |ok| {
                if (!ok) return error.ImapAuthenticationFailed;
                return;
            }
            if (mem.startsWith(u8, line, "+")) {
                // XOAUTH2 servers may send an error challenge. Acknowledge
                // it without sending credential material a second time.
                try self.connection.sendTimed("\r\n");
                self.waitTagged(command_tag) catch |err| switch (err) {
                    error.ImapCommandRejected => return error.ImapAuthenticationFailed,
                    else => return err,
                };
                return error.ImapAuthenticationFailed;
            }
            try self.observe(line);
        }
        return error.ImapResponseTooLong;
    }

    fn idle(self: *Session) !void {
        var buffer: [24]u8 = undefined;
        const command_tag = try self.tag(&buffer);
        try self.writeCommand(command_tag, "IDLE");
        self.continuation(command_tag) catch |err| switch (err) {
            error.ImapCommandRejected => return error.ImapIdleUnavailable,
            else => return err,
        };
        if (!self.watching) {
            self.watching = true;
            try self.emit(.session_opened);
        }
        const io = self.connection.io;
        const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromSeconds(self.config.idle_seconds), .clock = .awake });
        while (Io.Clock.awake.now(io).nanoseconds < deadline.raw.nanoseconds) {
            const line = (try self.connection.readUntil(deadline)) orelse break;
            if (tagged(line, command_tag)) |ok| {
                if (!ok) return error.ImapIdleUnavailable;
                return;
            }
            try self.observe(line);
        }
        // Renew the IDLE command without disconnecting or authenticating again.
        try self.connection.sendTimed("DONE\r\n");
        try self.waitTagged(command_tag);
    }
};

pub fn quote(arena: Allocator, value: []const u8) ![]u8 {
    if (mem.findAny(u8, value, "\r\n\x00") != null) return error.InvalidImapArgument;
    var result: std.ArrayList(u8) = .empty;
    try result.append(arena, '"');
    for (value) |byte| {
        if (byte == '"' or byte == '\\') try result.append(arena, '\\');
        try result.append(arena, byte);
    }
    try result.append(arena, '"');
    return result.toOwnedSlice(arena);
}

/// One authenticated IMAP session. The caller reconnects after failures.
pub fn watchSession(arena: Allocator, io: Io, name: []const u8, settings: config.Imap, listener: events.Listener) !void {
    return watchSessionWithCa(arena, io, name, settings, listener, null);
}

fn watchSessionWithCa(arena: Allocator, io: Io, name: []const u8, settings: config.Imap, listener: events.Listener, extra_ca: ?[]const u8) !void {
    var session = try Session.open(arena, io, name, settings, listener, extra_ca);
    defer session.close();
    if (!session.caps.idle) return error.ImapIdleUnavailable;
    const mailbox = try quote(arena, settings.mailbox);
    // EXAMINE selects a read-only mailbox and never changes message flags.
    try session.command(try std.fmt.allocPrint(arena, "EXAMINE {s}", .{mailbox}));
    while (true) {
        try session.idle();
    }
}

test "arrival detection ignores flags and expunges and catches UIDNEXT changes" {
    var observed: Observed = .{};
    try std.testing.expect(!observed.update("* 4 EXISTS"));
    try std.testing.expect(!observed.update("* OK [UIDNEXT 12] next UID"));
    try std.testing.expect(!observed.update("* 4 FETCH (FLAGS (\\Seen))"));
    try std.testing.expect(!observed.update("* 1 EXPUNGE"));
    try std.testing.expect(observed.update("* 4 EXISTS"));
    try std.testing.expect(!observed.update("* 4 EXISTS"));
    try std.testing.expect(observed.update("* STATUS \"INBOX\" (MESSAGES 4 UIDNEXT 13 UIDVALIDITY 1)"));
    try std.testing.expect(!observed.update("* STATUS \"INBOX\" (MESSAGES 4 UIDNEXT 13 UIDVALIDITY 1)"));
    try std.testing.expect(observed.update("* OK [UIDVALIDITY 2] reset"));
}

test "IMAP transport requires encryption outside loopback" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expectEqual(.tls, (try Endpoint.parse(arena, "imaps://imap.gmail.com:993", null)).transport);
    try std.testing.expectEqual(.tls, (try Endpoint.parse(arena, "imap.gmail.com:993", null)).transport);
    try std.testing.expectEqual(.starttls, (try Endpoint.parse(arena, "imap://mail.example.invalid", null)).transport);
    try std.testing.expectError(error.InsecureImapServer, Endpoint.parse(arena, "imap://mail.example.invalid", false));
    try std.testing.expectEqual(.local_plain, (try Endpoint.parse(arena, "imap://127.0.0.1:1143", false)).transport);
}

const TestEvents = struct {
    kinds: [8]events.Kind = undefined,
    len: usize = 0,

    fn receive(context: *anyopaque, event: events.Event) !void {
        const self: *TestEvents = @ptrCast(@alignCast(context));
        try std.testing.expectEqualStrings("fake-imap", event.account);
        try std.testing.expectEqualStrings("INBOX", event.mailbox);
        try std.testing.expectEqual(.imap, event.backend);
        try std.testing.expect(self.len < self.kinds.len);
        self.kinds[self.len] = event.kind;
        self.len += 1;
    }
};

fn fakeLine(reader: *Io.Reader) ![]const u8 {
    return mem.trimEnd(u8, (try reader.takeDelimiter('\n')) orelse return error.UnexpectedEof, "\r");
}

fn fakeReply(writer: *Io.Writer, tag_value: []const u8, lines: []const u8) !void {
    try writer.writeAll(lines);
    try writer.print("{s} OK done\r\n", .{tag_value});
    try writer.flush();
}

fn fakeExpect(reader: *Io.Reader, expected: []const u8, tag_buffer: []u8) ![]const u8 {
    const line = try fakeLine(reader);
    const separator = mem.findScalar(u8, line, ' ') orelse return error.InvalidFakeCommand;
    try std.testing.expectEqualStrings(expected, line[separator + 1 ..]);
    @memcpy(tag_buffer[0..separator], line[0..separator]);
    return tag_buffer[0..separator];
}

fn fakeImap(io: Io, listener: *Io.net.Server, oauth: bool) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    const r = &reader.interface;
    const w = &writer.interface;
    try w.writeAll("* OK fake server\r\n");
    try w.flush();
    var tag_buffer: [32]u8 = undefined;
    const advertised = if (oauth)
        "* CAPABILITY IMAP4rev1 IDLE AUTH=XOAUTH2 SASL-IR\r\n"
    else
        "* CAPABILITY IMAP4rev1 IDLE AUTH=PLAIN\r\n";
    try fakeReply(w, try fakeExpect(r, "CAPABILITY", &tag_buffer), advertised);
    if (oauth) {
        const line = try fakeLine(r);
        const separator = mem.findScalar(u8, line, ' ') orelse return error.InvalidFakeCommand;
        const prefix = "AUTHENTICATE XOAUTH2 ";
        try std.testing.expect(mem.startsWith(u8, line[separator + 1 ..], prefix));
        const encoded = line[separator + 1 + prefix.len ..];
        var decoded: [256]u8 = undefined;
        const decoder = std.base64.standard.Decoder;
        const len = try decoder.calcSizeForSlice(encoded);
        try decoder.decode(decoded[0..len], encoded);
        try std.testing.expectEqualStrings("user=fixture@example.invalid\x01auth=Bearer fake-token\x01\x01", decoded[0..len]);
        try fakeReply(w, line[0..separator], "");
    } else {
        const auth_tag = try fakeExpect(r, "AUTHENTICATE PLAIN", &tag_buffer);
        try w.writeAll("+ go ahead\r\n");
        try w.flush();
        const encoded = try fakeLine(r);
        var decoded: [256]u8 = undefined;
        const decoder = std.base64.standard.Decoder;
        const len = try decoder.calcSizeForSlice(encoded);
        try decoder.decode(decoded[0..len], encoded);
        try std.testing.expectEqualStrings("\x00fixture@example.invalid\x00fake-password", decoded[0..len]);
        try fakeReply(w, auth_tag, "");
    }
    try fakeReply(w, try fakeExpect(r, "CAPABILITY", &tag_buffer), advertised);
    try fakeReply(w, try fakeExpect(r, "EXAMINE \"INBOX\"", &tag_buffer), "* 1 EXISTS\r\n* OK [UIDVALIDITY 1] fake\r\n* OK [UIDNEXT 2] fake\r\n");
    const idle_tag = try fakeExpect(r, "IDLE", &tag_buffer);
    try w.writeAll("+ idling\r\n* 1 FETCH (FLAGS (\\Seen))\r\n* 2 EXISTS\r\n* 2 EXISTS\r\n");
    try w.flush();
    // The watcher renews IDLE in-place after the configured interval.
    try std.testing.expectEqualStrings("DONE", try fakeLine(r));
    try fakeReply(w, idle_tag, "");
    _ = try fakeExpect(r, "IDLE", &tag_buffer);
    try w.writeAll("+ idling\r\n* 1 EXPUNGE\r\n* 2 EXISTS\r\n* BYE fixture done\r\n");
    try w.flush();
}

test "native IMAP connects, authenticates, watches new mail and renews IDLE" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |oauth| {
        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer listener.deinit(io);
        var server = try Io.concurrent(io, fakeImap, .{ io, &listener, oauth });
        defer server.cancel(io) catch {};
        var record: TestEvents = .{};
        const settings: config.Imap = .{
            .server = try std.fmt.allocPrint(arena, "imap://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
            .starttls = false,
            .username = "fixture@example.invalid",
            .mechanism = if (oauth) .xoauth2 else .plain,
            .credential = .{ .raw = if (oauth) "fake-token" else "fake-password" },
            .idle_seconds = 1,
        };
        const result = watchSession(arena, io, "fake-imap", settings, .{ .context = &record, .receive = TestEvents.receive });
        try server.await(io);
        try std.testing.expectError(error.ImapDisconnected, result);
        try std.testing.expectEqualSlices(events.Kind, &.{ .session_opened, .mail_arrived, .mail_arrived }, record.kinds[0..record.len]);
    }
}

fn fakeNoIdleImap(io: Io, listener: *Io.net.Server, reject_idle: bool) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    const r = &reader.interface;
    const w = &writer.interface;
    var tag_buffer: [32]u8 = undefined;
    try w.writeAll("* PREAUTH fixture\r\n");
    try w.flush();
    const caps = if (reject_idle) "* CAPABILITY IMAP4rev1 IDLE\r\n" else "* CAPABILITY IMAP4rev1\r\n";
    try fakeReply(w, try fakeExpect(r, "CAPABILITY", &tag_buffer), caps);
    if (reject_idle) {
        try fakeReply(w, try fakeExpect(r, "EXAMINE \"INBOX\"", &tag_buffer), "* 1 EXISTS\r\n* OK [UIDNEXT 2] fake\r\n* OK [UIDVALIDITY 1] fake\r\n");
        const idle_tag = try fakeExpect(r, "IDLE", &tag_buffer);
        try w.print("{s} NO IDLE disabled\r\n", .{idle_tag});
        try w.flush();
    }
    // The watcher must close instead of sending mailbox polling commands.
    try std.testing.expect((try r.takeDelimiter('\n')) == null);
}

test "IMAP without IDLE or with rejected IDLE closes without polling or emitting arrivals" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |reject_idle| {
        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer listener.deinit(io);
        var server = try Io.concurrent(io, fakeNoIdleImap, .{ io, &listener, reject_idle });
        defer server.cancel(io) catch {};
        var record: TestEvents = .{};
        const settings: config.Imap = .{
            .server = try std.fmt.allocPrint(arena, "imap://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
            .starttls = false,
            .username = "fixture@example.invalid",
            .mechanism = .plain,
            .credential = .{ .raw = "unused" },
        };
        const result = watchSession(arena, io, "fake-imap", settings, .{ .context = &record, .receive = TestEvents.receive });
        try server.await(io);
        try std.testing.expectError(error.ImapIdleUnavailable, result);
        try std.testing.expectEqual(@as(usize, 0), record.len);
    }
}

const fixture_tls = @import("test_tls");

fn tlsCommand(session: *fixture_tls.Session, expected: []const u8, response: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    const command = try session.line(&buffer);
    const tag_end = mem.findScalar(u8, command, ' ') orelse return error.InvalidFixtureCommand;
    try std.testing.expectEqualStrings(expected, command[tag_end + 1 ..]);
    try session.writeAll(response);
    try session.writeAll(command[0..tag_end]);
    try session.writeAll(" OK fixture\r\n");
}

const TlsCase = enum { implicit, starttls, unknown_ca, wrong_host, starttls_refused, starttls_injection };

fn tlsImap(io: Io, listener: *Io.net.Server, tls: *const fixture_tls.Context, mode: TlsCase) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    if (mode == .starttls or mode == .starttls_refused or mode == .starttls_injection) {
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &write_buffer);
        var tag_buffer: [32]u8 = undefined;
        try writer.interface.writeAll("* OK Fixture\r\n");
        try writer.interface.flush();
        const caps = if (mode == .starttls_refused) "* CAPABILITY IMAP4rev1 LOGINDISABLED\r\n" else "* CAPABILITY IMAP4rev1 STARTTLS LOGINDISABLED\r\n";
        try fakeReply(&writer.interface, try fakeExpect(&reader.interface, "CAPABILITY", &tag_buffer), caps);
        if (mode == .starttls_refused) {
            try std.testing.expect((try reader.interface.takeDelimiter('\n')) == null);
            return;
        }
        const tag = try fakeExpect(&reader.interface, "STARTTLS", &tag_buffer);
        if (mode == .starttls_injection) {
            // Send the tagged OK and a forged post-handshake response in one
            // plaintext record. No authentication may follow this reply.
            try writer.interface.print("{s} OK upgrade\r\n* PREAUTH attacker\r\n", .{tag});
            try writer.interface.flush();
            try std.testing.expect((try reader.interface.takeDelimiter('\n')) == null);
            return;
        }
        try fakeReply(&writer.interface, tag, "");
    }
    var session = tls.accept(io, stream) catch |err| {
        if (mode == .unknown_ca or mode == .wrong_host) {
            try std.testing.expectEqual(error.FixtureTlsPeerClosed, err);
            return;
        }
        return err;
    };
    defer session.deinit();
    try std.testing.expect(mode != .unknown_ca and mode != .wrong_host);
    if (mode == .implicit) try session.writeAll("* OK Fixture\r\n");
    try tlsCommand(&session, "CAPABILITY", "* CAPABILITY IMAP4rev1 IDLE AUTH=PLAIN SASL-IR\r\n");
    try tlsCommand(&session, "AUTHENTICATE PLAIN AGZpeHR1cmVAZXhhbXBsZS5pbnZhbGlkAGZha2UtcGFzc3dvcmQ=", "");
    try tlsCommand(&session, "CAPABILITY", "* CAPABILITY IMAP4rev1 IDLE\r\n");
    try tlsCommand(&session, "EXAMINE \"INBOX\"", "* 1 EXISTS\r\n* OK [UIDNEXT 2] fixture\r\n");
    var buffer: [4096]u8 = undefined;
    const command = try session.line(&buffer);
    try std.testing.expect(mem.endsWith(u8, command, " IDLE"));
    var idle_tag: [32]u8 = undefined;
    const tag_end = mem.findScalar(u8, command, ' ') orelse return error.InvalidFixtureCommand;
    @memcpy(idle_tag[0..tag_end], command[0..tag_end]);
    try session.writeAll("+ idling\r\n* 2 EXISTS\r\n");
    try std.testing.expectEqualStrings("DONE", try session.line(&buffer));
    try session.writeAll(idle_tag[0..tag_end]);
    try session.writeAll(" OK idle complete\r\n");
    try std.testing.expect(mem.endsWith(u8, try session.line(&buffer), " IDLE"));
    try session.writeAll("+ idling\r\n* BYE fixture done\r\n");
}

test "IMAP accepts trusted TLS and STARTTLS, refuses unknown roots, wrong hosts and downgrade attempts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tls = try fixture_tls.Context.init(arena, io, tmp.dir);
    defer tls.deinit();
    for (std.meta.tags(TlsCase)) |mode| {
        var server = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer server.deinit(io);
        var peer = try Io.concurrent(io, tlsImap, .{ io, &server, &tls, mode });
        defer peer.cancel(io) catch {};
        var record: TestEvents = .{};
        const starttls = mode == .starttls or mode == .starttls_refused or mode == .starttls_injection;
        const settings: config.Imap = .{
            .server = try std.fmt.allocPrint(arena, "{s}://{s}:{d}", .{ if (starttls) "imap" else "imaps", if (mode == .wrong_host) "127.0.0.1" else "localhost", server.socket.address.getPort() }),
            .starttls = starttls,
            .username = "fixture@example.invalid",
            .mechanism = .plain,
            .credential = .{ .raw = "fake-password" },
            .idle_seconds = 1,
        };
        const result = watchSessionWithCa(arena, io, "fake-imap", settings, .{ .context = &record, .receive = TestEvents.receive }, if (mode == .unknown_ca) null else tls.ca_path);
        try peer.await(io);
        switch (mode) {
            .implicit, .starttls => {
                try std.testing.expectError(error.ImapDisconnected, result);
                try std.testing.expectEqualSlices(events.Kind, &.{ .session_opened, .mail_arrived }, record.kinds[0..record.len]);
            },
            .starttls_refused => try std.testing.expectError(error.ImapStartTlsUnavailable, result),
            .starttls_injection => try std.testing.expectError(error.UnexpectedStartTlsData, result),
            .unknown_ca, .wrong_host => {
                if (result) |_| return error.UnexpectedTlsSuccess else |err| {
                    try std.testing.expect(err == error.CertificateIssuerNotFound or err == error.CertificateHostMismatch or err == error.TlsCertificateNotVerified);
                }
                try std.testing.expectEqual(@as(usize, 0), record.len);
            },
        }
    }
}

fn rejectedOAuthPeer(io: Io, server: *Io.net.Server, token: []const u8, reject: bool) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var rb: [4096]u8 = undefined;
    var wb: [4096]u8 = undefined;
    var reader = stream.reader(io, &rb);
    var writer = stream.writer(io, &wb);
    const r = &reader.interface;
    const w = &writer.interface;
    try w.writeAll("* OK fake OAuth IMAP\r\n");
    try w.flush();
    var tag_buffer: [32]u8 = undefined;
    const caps = "* CAPABILITY IMAP4rev1 IDLE AUTH=XOAUTH2 SASL-IR\r\n";
    try fakeReply(w, try fakeExpect(r, "CAPABILITY", &tag_buffer), caps);
    const auth = try fakeLine(r);
    const tag_end = mem.findScalar(u8, auth, ' ') orelse return error.InvalidFakeCommand;
    const prefix = "AUTHENTICATE XOAUTH2 ";
    try std.testing.expect(mem.startsWith(u8, auth[tag_end + 1 ..], prefix));
    @memcpy(tag_buffer[0..tag_end], auth[0..tag_end]);
    const tag = tag_buffer[0..tag_end];
    const encoded = auth[tag_end + 1 + prefix.len ..];
    var decoded: [256]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const len = try decoder.calcSizeForSlice(encoded);
    try decoder.decode(decoded[0..len], encoded);
    var expected: [256]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "user=fixture@example.invalid\x01auth=Bearer {s}\x01\x01", .{token}), decoded[0..len]);
    if (reject) {
        try w.writeAll("+ eyJzdGF0dXMiOiI0MDEifQ==\r\n");
        try w.flush();
        try std.testing.expectEqualStrings("", try fakeLine(r));
        try w.print("{s} NO [AUTHENTICATIONFAILED] expired token\r\n", .{tag});
        try w.flush();
        return;
    }
    try fakeReply(w, tag, "");
    try fakeReply(w, try fakeExpect(r, "CAPABILITY", &tag_buffer), caps);
    try fakeReply(w, try fakeExpect(r, "EXAMINE \"INBOX\"", &tag_buffer), "* 1 EXISTS\r\n");
    _ = try fakeExpect(r, "IDLE", &tag_buffer);
    try w.writeAll("+ idling\r\n* 2 EXISTS\r\n* BYE finished\r\n");
    try w.flush();
}

test "IMAP OAuth failure acknowledges challenge without retrying credentials and reloads refreshed token next session" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "expired-token\n", .flags = .{ .permissions = .fromMode(0o600) } });
    const token_path = try tmp.dir.realPathFileAlloc(io, "token", arena);
    for ([_]bool{ true, false }) |reject| {
        const token = if (reject) "expired-token" else "refreshed-token";
        try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = token, .flags = .{ .permissions = .fromMode(0o600) } });
        var server = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer server.deinit(io);
        var peer = try Io.concurrent(io, rejectedOAuthPeer, .{ io, &server, token, reject });
        defer peer.cancel(io) catch {};
        var record: TestEvents = .{};
        const settings: config.Imap = .{ .server = try std.fmt.allocPrint(arena, "imap://127.0.0.1:{d}", .{server.socket.address.getPort()}), .starttls = false, .username = "fixture@example.invalid", .mechanism = .xoauth2, .credential = .{ .command = &.{ "/bin/cat", token_path } } };
        const result = watchSession(arena, io, "fake-imap", settings, .{ .context = &record, .receive = TestEvents.receive });
        try peer.await(io);
        if (reject) {
            try std.testing.expectError(error.ImapAuthenticationFailed, result);
            try std.testing.expectEqual(@as(usize, 0), record.len);
        } else {
            try std.testing.expectError(error.ImapDisconnected, result);
            try std.testing.expectEqualSlices(events.Kind, &.{ .session_opened, .mail_arrived }, record.kinds[0..record.len]);
        }
    }
}
