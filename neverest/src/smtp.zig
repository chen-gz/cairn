//! SMTP submission for IMAP-backed accounts, using the same TLS transport
//! and platform credential commands as the watcher.
const std = @import("std");
const himalaya = @import("himalaya");
const carillon = @import("carillon");
const local = @import("store.zig");
const submit = @import("submit.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Db = himalaya.db.Db;
const Connection = carillon.imap.Connection;
const Endpoint = carillon.imap.Endpoint;
const Settings = carillon.config.Smtp;

pub fn endpoint(arena: Allocator, server: []const u8, starttls: ?bool) !Endpoint {
    const url = if (mem.find(u8, server, "://") != null)
        server
    else
        try std.fmt.allocPrint(arena, "{s}://{s}", .{ if (starttls orelse false) "smtp" else "smtps", server });
    const uri = try std.Uri.parse(url);
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidSmtpServer;
    const path = try uri.path.toRawMaybeAlloc(arena);
    if (path.len != 0 and !mem.eql(u8, path, "/")) return error.InvalidSmtpServer;
    const host = try (uri.host orelse return error.InvalidSmtpServer).toRawMaybeAlloc(arena);
    if (host.len == 0) return error.InvalidSmtpServer;
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "smtps");
    if (!secure and !std.ascii.eqlIgnoreCase(uri.scheme, "smtp")) return error.InvalidSmtpServer;
    const transport: carillon.imap.Transport = if (secure) .tls else if (starttls orelse true) .starttls else .local_plain;
    if (transport == .local_plain and !carillon.imap.isLoopback(host)) return error.InsecureSmtpServer;
    return .{ .host = host, .port = uri.port orelse if (secure) @as(u16, 465) else 587, .transport = transport };
}

const Capabilities = struct {
    starttls: bool = false,
    plain: bool = false,
    login: bool = false,
    xoauth2: bool = false,
    eight_bit: bool = false,
    smtp_utf8: bool = false,

    fn update(self: *Capabilities, line: []const u8) void {
        var words = mem.tokenizeAny(u8, line, " =\t");
        const first = words.next() orelse return;
        if (std.ascii.eqlIgnoreCase(first, "STARTTLS")) self.starttls = true;
        if (std.ascii.eqlIgnoreCase(first, "8BITMIME")) self.eight_bit = true;
        if (std.ascii.eqlIgnoreCase(first, "SMTPUTF8")) self.smtp_utf8 = true;
        if (!std.ascii.eqlIgnoreCase(first, "AUTH")) return;
        while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "PLAIN")) self.plain = true;
            if (std.ascii.eqlIgnoreCase(word, "LOGIN")) self.login = true;
            if (std.ascii.eqlIgnoreCase(word, "XOAUTH2")) self.xoauth2 = true;
        }
    }
};

const Reply = struct {
    code: u16,
    limited: bool = false,

    fn permanent(self: Reply) bool {
        return self.code >= 500 and self.code < 600 and !self.limited;
    }

    fn refusal(self: Reply) bool {
        return self.code >= 400 and self.code < 600;
    }
};

fn namesSendingLimit(message: []const u8) bool {
    var words = mem.tokenizeAny(u8, message, " \t");
    const code = words.next() orelse return false;
    for ([_][]const u8{ "5.4.5", "5.1.90", "5.7.232", "5.7.233", "5.7.236" }) |known| {
        if (mem.eql(u8, code, known)) return true;
    }
    for ([_][]const u8{ "submissionquotaexceeded", "submission quota", "sending limit exceeded", "rate limited", "daily limit for message recipients" }) |phrase| {
        if (std.ascii.findIgnoreCase(message, phrase) != null) return true;
    }
    return false;
}

const Session = struct {
    connection: *Connection,
    caps: Capabilities = .{},

    fn open(arena: Allocator, io: Io, server: Endpoint, auth: ?Settings.Auth) !Session {
        const connection = try Connection.open(arena, io, server);
        errdefer connection.close();
        if (server.transport == .tls) try connection.startTls(server.host, null);
        var self: Session = .{ .connection = connection };
        if ((try self.reply(null)).code != 220) return error.SmtpGreetingRejected;
        try self.ehlo();
        if (server.transport == .starttls) {
            if (!self.caps.starttls) return error.SmtpStartTlsUnavailable;
            if ((try self.command("STARTTLS\r\n")).code != 220) return error.SmtpStartTlsRejected;
            try connection.startTls(server.host, null);
            try self.ehlo();
        }
        if (auth) |value| try self.authenticate(arena, io, value);
        return self;
    }

    fn close(self: *Session) void {
        self.connection.close();
    }

    fn reply(self: *Session, caps: ?*Capabilities) !Reply {
        var result: ?Reply = null;
        for (0..128) |_| {
            const line = try self.connection.readTimed();
            if (line.len < 3) return error.InvalidSmtpReply;
            for (line[0..3]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidSmtpReply;
            const code = try std.fmt.parseInt(u16, line[0..3], 10);
            if (code < 200 or code >= 600) return error.InvalidSmtpReply;
            if (result) |current| {
                if (current.code != code) return error.InvalidSmtpReply;
            } else result = .{ .code = code };
            if (line.len == 3) return result.?;
            const text = line[4..];
            if (caps) |extensions| extensions.update(text);
            if (namesSendingLimit(text)) result.?.limited = true;
            switch (line[3]) {
                ' ' => return result.?,
                '-' => {},
                else => return error.InvalidSmtpReply,
            }
        }
        return error.InvalidSmtpReply;
    }

    fn command(self: *Session, bytes: []const u8) !Reply {
        try self.connection.sendTimed(bytes);
        return self.reply(null);
    }

    fn ehlo(self: *Session) !void {
        self.caps = .{};
        // A desktop may not have a public DNS name. Use the RFC 5321
        // address-literal form of EHLO rather than an unqualified hostname.
        try self.connection.sendTimed("EHLO [127.0.0.1]\r\n");
        if ((try self.reply(&self.caps)).code != 250) return error.SmtpEhloRejected;
    }

    fn authenticate(self: *Session, arena: Allocator, io: Io, auth: Settings.Auth) !void {
        if (auth.username.len == 0 or auth.username.len > 1024) return error.InvalidCredential;
        for (auth.username) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidCredential;
        const credential = try auth.credential.resolve(arena, io);
        if (auth.mechanism == .plain and !self.caps.plain and self.caps.login) {
            if ((try self.command("AUTH LOGIN\r\n")).code != 334) return error.SmtpAuthenticationFailed;
            if ((try self.authLine(arena, "", auth.username)).code != 334) return error.SmtpAuthenticationFailed;
            if ((try self.authLine(arena, "", credential)).code != 235) return error.SmtpAuthenticationFailed;
            return;
        }
        const raw = switch (auth.mechanism) {
            .plain => if (self.caps.plain)
                try std.fmt.allocPrint(arena, "\x00{s}\x00{s}", .{ auth.username, credential })
            else
                return error.SmtpAuthenticationUnavailable,
            .xoauth2 => if (self.caps.xoauth2)
                try std.fmt.allocPrint(arena, "user={s}\x01auth=Bearer {s}\x01\x01", .{ auth.username, credential })
            else
                return error.SmtpAuthenticationUnavailable,
        };
        defer std.crypto.secureZero(u8, raw);
        var response = try self.authLine(arena, if (auth.mechanism == .plain) "AUTH PLAIN " else "AUTH XOAUTH2 ", raw);
        if (response.code == 334) {
            response = if (auth.mechanism == .plain)
                try self.authLine(arena, "", raw)
            else
                try self.command("\r\n");
        }
        if (response.code != 235) return error.SmtpAuthenticationFailed;
    }

    fn authLine(self: *Session, arena: Allocator, prefix: []const u8, secret: []const u8) !Reply {
        const encoder = std.base64.standard.Encoder;
        const line = try arena.alloc(u8, prefix.len + encoder.calcSize(secret.len) + 2);
        defer std.crypto.secureZero(u8, line);
        @memcpy(line[0..prefix.len], prefix);
        _ = encoder.encode(line[prefix.len .. line.len - 2], secret);
        @memcpy(line[line.len - 2 ..], "\r\n");
        return self.command(line);
    }

    /// Require every recipient to be accepted before transmitting the body.
    /// Closing a rejected envelope leaves the whole message retryable without
    /// delivering to a subset and later duplicating those recipients.
    fn beginData(self: *Session, arena: Allocator, envelope: submit.Envelope, data: Data) !Reply {
        var utf8 = data.utf8_header or nonAscii(envelope.from);
        for (envelope.rcpts) |recipient| utf8 = utf8 or nonAscii(recipient);
        if (utf8 and !self.caps.smtp_utf8) return error.SmtpUtf8Unavailable;
        if (data.eight_bit and !self.caps.eight_bit) return error.SmtpEightBitUnavailable;
        const mail = try std.fmt.allocPrint(arena, "MAIL FROM:<{s}>{s}{s}\r\n", .{
            envelope.from,
            if (utf8) " SMTPUTF8" else "",
            if (data.eight_bit) " BODY=8BITMIME" else "",
        });
        const sender = try self.command(mail);
        if (sender.code != 250) return if (sender.refusal()) sender else error.InvalidSmtpReply;
        for (envelope.rcpts) |recipient| {
            const response = try self.command(try std.fmt.allocPrint(arena, "RCPT TO:<{s}>\r\n", .{recipient}));
            if (response.code != 250 and response.code != 251 and response.code != 252) {
                return if (response.refusal()) response else error.InvalidSmtpReply;
            }
        }
        const response = try self.command("DATA\r\n");
        return if (response.code == 354 or response.refusal()) response else error.InvalidSmtpReply;
    }
};

fn nonAscii(bytes: []const u8) bool {
    for (bytes) |byte| if (byte >= 128) return true;
    return false;
}

fn validPath(address: []const u8, allow_empty: bool) bool {
    if (address.len == 0) return allow_empty;
    if (address.len > 320 or mem.findScalar(u8, address, '@') == null) return false;
    // Prevent an embedded path delimiter or control byte from injecting an
    // SMTP command or parameters into the envelope.
    for (address) |byte| if (byte < 0x20 or byte == 0x7f or byte == '<' or byte == '>') return false;
    return true;
}

const Data = struct {
    bytes: []const u8,
    utf8_header: bool,
    eight_bit: bool,
};

/// Canonicalize lines, remove Bcc headers (including continuations), and
/// dot-stuff the body. The final DATA terminator is sent separately after the
/// durable handover mark, so a failed body write cannot deliver a message.
fn prepareData(arena: Allocator, raw: []const u8) !Data {
    if (raw.len == 0 or mem.findScalar(u8, raw, 0) != null) return error.InvalidSmtpMessage;
    var output: std.ArrayList(u8) = .empty;
    var headers = true;
    var dropping = false;
    var utf8_header = false;
    var eight_bit = false;
    var start: usize = 0;
    while (start < raw.len) {
        const end = mem.findScalarPos(u8, raw, start, '\n') orelse raw.len;
        const line = if (end < raw.len and end > start and raw[end - 1] == '\r') raw[start .. end - 1] else raw[start..end];
        start = if (end < raw.len) end + 1 else end;
        if (mem.findScalar(u8, line, '\r') != null) return error.InvalidSmtpMessage;
        if (headers) {
            if (line.len == 0) {
                dropping = false;
                headers = false;
            } else if (line[0] != ' ' and line[0] != '\t') {
                const colon = mem.findScalar(u8, line, ':') orelse return error.InvalidSmtpMessage;
                const field = mem.trim(u8, line[0..colon], " \t");
                dropping = std.ascii.eqlIgnoreCase(field, "bcc") or std.ascii.eqlIgnoreCase(field, "resent-bcc");
            }
            if (dropping) continue;
            utf8_header = utf8_header or nonAscii(line);
        } else {
            eight_bit = eight_bit or nonAscii(line);
        }
        if (line.len > 0 and line[0] == '.') try output.append(arena, '.');
        try output.appendSlice(arena, line);
        try output.appendSlice(arena, "\r\n");
    }
    if (headers) try output.appendSlice(arena, "\r\n");
    return .{ .bytes = try output.toOwnedSlice(arena), .utf8_header = utf8_header, .eight_bit = eight_bit or utf8_header };
}

fn filesSent(arena: Allocator, config: carillon.config.Config, name: []const u8, smtp_endpoint: Endpoint) bool {
    const imap_server = config.string(arena, name, "imap.server") orelse return false;
    const inbox = carillon.imap.Endpoint.parse(arena, imap_server, null) catch return false;
    const gmail_imap = std.ascii.eqlIgnoreCase(inbox.host, "imap.gmail.com") or std.ascii.eqlIgnoreCase(inbox.host, "imap.googlemail.com");
    const gmail_smtp = std.ascii.eqlIgnoreCase(smtp_endpoint.host, "smtp.gmail.com") or std.ascii.eqlIgnoreCase(smtp_endpoint.host, "smtp.googlemail.com");
    return gmail_imap and gmail_smtp;
}

/// The historical Neverest source id for an account's SMTP channel is its
/// IMAP source. Declare its intent capabilities so the producer requests a
/// copy with the submit, and it is queued only after successful delivery.
fn declare(db: Db, arena: Allocator, store: local.Store) !void {
    const source = try store.sourceId(arena, "imap");
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    // pimdir treats a source with any capability row as declared. Seed
    // the IMAP capabilities of a new source together with its submit rows.
    // Existing server-specific and collection-specific restrictions survive.
    const capabilities = [_]struct { name: []const u8, support: []const u8 }{
        .{ .name = "mail.message.add", .support = "full" },
        .{ .name = "mail.message.copy", .support = "full" },
        .{ .name = "mail.message.move", .support = "partial" },
        .{ .name = "mail.message.remove", .support = "partial" },
        .{ .name = "mail.message.update", .support = "none" },
        .{ .name = "mail.flags.seen", .support = "full" },
        .{ .name = "mail.flags.flagged", .support = "full" },
        .{ .name = "mail.flags.answered", .support = "full" },
        .{ .name = "mail.flags.draft", .support = "full" },
        .{ .name = "mail.flags.keywords", .support = "partial" },
        .{ .name = "collection.create", .support = "none" },
        .{ .name = "collection.rename", .support = "none" },
        .{ .name = "collection.delete", .support = "none" },
    };
    for (capabilities) |capability| {
        try db.run(
            "INSERT INTO capabilities(account,source,collection,capability,support) VALUES(?1,?2,NULL,?3,?4) " ++
                "ON CONFLICT DO NOTHING",
            &.{ .{ .text = store.account }, .{ .text = source }, .{ .text = capability.name }, .{ .text = capability.support } },
        );
    }
    for ([_][]const u8{ "mail.submit", "mail.submit.copy" }) |capability| {
        try db.run(
            "INSERT INTO capabilities(account,source,collection,capability,support) VALUES(?1,?2,NULL,?3,'full') " ++
                "ON CONFLICT DO UPDATE SET account=excluded.account,support='full',detail=NULL " ++
                "WHERE capabilities.account IS NOT excluded.account OR capabilities.support<>'full' OR capabilities.detail IS NOT NULL",
            &.{ .{ .text = store.account }, .{ .text = source }, .{ .text = capability } },
        );
    }
    try db.exec("COMMIT;");
}

pub fn check(arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8) !void {
    const parsed: carillon.config.Config = .{ .documents = config.documents };
    const settings = (try parsed.smtp(arena, name)) orelse return;
    var session = try Session.open(arena, io, try endpoint(arena, settings.server, settings.starttls), settings.auth);
    defer session.close();
}

pub fn drainAccount(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8) !submit.Report {
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return drain(gpa, arena, owner, config, name);
}

pub fn drain(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8) !submit.Report {
    return drainForSource(gpa, arena, owner, config, name, "imap");
}

pub fn drainForSource(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, source_name: []const u8) !submit.Report {
    const parsed: carillon.config.Config = .{ .documents = config.documents };
    const settings = (try parsed.smtp(arena, name)) orelse return .{};
    const server = try endpoint(arena, settings.server, settings.starttls);
    const gmail_filing = if (std.mem.eql(u8, source_name, "gmail")) std.ascii.eqlIgnoreCase(server.host, "smtp.gmail.com") or std.ascii.eqlIgnoreCase(server.host, "smtp.googlemail.com") else filesSent(arena, parsed, name, server);
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    if (std.mem.eql(u8, source_name, "imap")) try declare(db, arena, store);
    const ids = try submit.pending(db, arena, store);
    var report: submit.Report = .{};
    for (ids) |id| {
        try Io.checkCancel(store.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const intent = (try submit.load(db, a, store, id)) orelse continue;
        const result = try sendIntent(db, a, store, source_name, server, settings.auth, gmail_filing, intent);
        report.note(result);
    }
    return report;
}

fn park(db: Db, intent: submit.Intent, reason: []const u8) !submit.Outcome {
    try submit.failBeforeHandover(db, intent.id, reason);
    return .parked;
}

fn transient(db: Db, intent: submit.Intent, failure: anyerror) !submit.Outcome {
    if (failure == error.Canceled or failure == error.OutOfMemory) return failure;
    try submit.failBeforeHandover(db, intent.id, null);
    std.log.debug("SMTP submit {d}: {s}", .{ intent.id, @errorName(failure) });
    return .retryable;
}

fn sendIntent(db: Db, arena: Allocator, store: local.Store, source_name: []const u8, server: Endpoint, auth: ?Settings.Auth, files_sent: bool, intent: submit.Intent) !submit.Outcome {
    const envelope = (intent.decode(arena) catch |err| switch (err) {
        error.InvalidSubmitPayload => return park(db, intent, "Malformed submit payload"),
        else => return err,
    }) orelse return .skipped;
    if (!mem.eql(u8, envelope.source, try store.sourceId(arena, source_name))) return .skipped;
    if (!validPath(envelope.from, true) or envelope.rcpts.len == 0) return park(db, intent, "Invalid SMTP envelope");
    for (envelope.rcpts) |recipient| {
        if (!validPath(recipient, false)) return park(db, intent, "Invalid SMTP recipient");
    }
    const copy = submit.copyTarget(db, store, envelope.copy, files_sent) catch |err| switch (err) {
        error.InvalidCopyCollection => return park(db, intent, "Requested sent copy collection is unavailable"),
        else => return err,
    };
    const hash = intent.hash orelse return park(db, intent, "Submit body is missing");
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    const raw = producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject, error.InvalidObjectHash => return park(db, intent, "Submit body is missing or corrupt"),
        else => return err,
    };
    const data = prepareData(arena, raw) catch |err| switch (err) {
        error.InvalidSmtpMessage => return park(db, intent, "Invalid SMTP message"),
        else => return err,
    };

    var session = Session.open(arena, store.io, server, auth) catch |err| return transient(db, intent, err);
    defer session.close();
    const begin = session.beginData(arena, envelope, data) catch |err| switch (err) {
        error.SmtpUtf8Unavailable, error.SmtpEightBitUnavailable => return park(db, intent, @errorName(err)),
        else => return transient(db, intent, err),
    };
    if (begin.code != 354) {
        const reason = if (begin.permanent()) try std.fmt.allocPrint(arena, "SMTP envelope rejected ({d})", .{begin.code}) else null;
        try submit.failBeforeHandover(db, intent.id, reason);
        return if (reason != null) .parked else .retryable;
    }
    session.connection.sendTimed(data.bytes) catch |err| return transient(db, intent, err);

    try submit.beginHandover(db, intent.id);
    const response = session.command(".\r\n") catch |err| switch (err) {
        error.Canceled => return err,
        else => return .unconfirmed,
    };
    if (response.code == 250) {
        try submit.acknowledge(db, arena, intent, copy);
        return .sent;
    }
    if (!response.refusal()) return .unconfirmed;
    const reason = if (response.permanent()) try std.fmt.allocPrint(arena, "SMTP message rejected ({d})", .{response.code}) else null;
    try submit.rejected(db, intent.id, reason);
    return if (reason != null) .parked else .retryable;
}

test "SMTP secure endpoints and message framing" {
    const arena = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(arena);
    defer state.deinit();
    const a = state.allocator();
    try std.testing.expectEqual(@as(u16, 465), (try endpoint(a, "smtp.gmail.com", null)).port);
    try std.testing.expectEqual(.starttls, (try endpoint(a, "smtp://smtp.mail.me.com", null)).transport);
    try std.testing.expectError(error.InsecureSmtpServer, endpoint(a, "smtp://example.invalid", false));
    try std.testing.expect(!validPath("victim@example.invalid>\r\nDATA", false));
    const data = try prepareData(a, "From: alice@example.invalid\nBcc: hidden@example.invalid\n continuation\nSubject: Test\n\n.\n..last");
    try std.testing.expectEqualStrings("From: alice@example.invalid\r\nSubject: Test\r\n\r\n..\r\n...last\r\n", data.bytes);
    try std.testing.expect(!data.eight_bit);
    try std.testing.expect(namesSendingLimit("5.7.232 rate exceeded"));
}
