//! Stateful loopback IMAP fixture for native synchronization. Deliberately
//! no network or real account credentials are used.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const mail_date = @import("mail_date.zig");

pub const Mailbox = enum { inbox, archive, trash, drafts, sent };

const Message = struct {
    uid: u32 = 0,
    flags: u8 = 0,
    modseq: u64 = 0,
    len: usize = 0,
    bytes: [4096]u8 = undefined,
};

const Box = struct {
    validity: u32 = 1,
    next_uid: u32 = 1,
    modseq: u64 = 1,
    messages: [16]Message = @splat(.{}),

    fn add(self: *Box, body: []const u8, flags: u8) !u32 {
        if (body.len > 4096) return error.FixtureBodyTooLarge;
        for (&self.messages) |*message| {
            if (message.uid != 0) continue;
            const uid = self.next_uid;
            self.next_uid += 1;
            self.modseq += 1;
            message.* = .{ .uid = uid, .flags = flags, .modseq = self.modseq, .len = body.len };
            @memcpy(message.bytes[0..body.len], body);
            return uid;
        }
        return error.FixtureMailboxFull;
    }

    fn count(self: *const Box) usize {
        var total: usize = 0;
        for (self.messages) |message| if (message.uid != 0) {
            total += 1;
        };
        return total;
    }

    fn find(self: *Box, uid: u32) ?*Message {
        if (uid == 0) return null;
        for (&self.messages) |*message| if (message.uid == uid) return message;
        return null;
    }
};

pub const Server = struct {
    io: Io,
    listener: Io.net.Server,
    mutex: Io.Mutex = .init,
    boxes: [5]Box = @splat(.{}),
    writes: std.atomic.Value(u32) = .init(0),
    copies: std.atomic.Value(u32) = .init(0),
    appends: std.atomic.Value(u32) = .init(0),
    expunges: std.atomic.Value(u32) = .init(0),
    body_reads: std.atomic.Value(u32) = .init(0),
    header_reads: std.atomic.Value(u32) = .init(0),
    flag_fetches: std.atomic.Value(u32) = .init(0),
    flag_messages: std.atomic.Value(u32) = .init(0),
    changed_fetches: std.atomic.Value(u32) = .init(0),
    empty_searches: std.atomic.Value(u32) = .init(0),
    uid_list_fetches: std.atomic.Value(u32) = .init(0),
    condstore: std.atomic.Value(bool) = .init(false),
    reject_changed_since: std.atomic.Value(bool) = .init(false),
    omit_empty_search: std.atomic.Value(bool) = .init(false),
    omit_all_search: std.atomic.Value(bool) = .init(false),
    omit_uid_list: std.atomic.Value(bool) = .init(false),
    esearch: std.atomic.Value(bool) = .init(false),
    scoped_searches: std.atomic.Value(u32) = .init(0),
    reject_date_search: std.atomic.Value(bool) = .init(false),
    /// Simulate a connection lost after accepting the next APPEND.
    lose_append_reply: std.atomic.Value(bool) = .init(false),
    fail_fetch_uid: std.atomic.Value(u32) = .init(0),

    pub fn init(io: Io) !Server {
        var server: Server = .{ .io = io, .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}) };
        errdefer server.listener.deinit(io);
        _ = try server.box(.inbox).add("From: first@example.invalid\r\nMessage-ID: <native-first@example.invalid>\r\nSubject: Native first\r\n\r\nFirst body\r\n", 0);
        _ = try server.box(.inbox).add("From: second@example.invalid\r\nMessage-ID: <native-second@example.invalid>\r\nSubject: Native second\r\n\r\nSecond body\r\n", 0);
        return server;
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
    }

    pub fn port(self: *const Server) u16 {
        return self.listener.socket.address.getPort();
    }

    fn box(self: *Server, mailbox: Mailbox) *Box {
        return &self.boxes[@backingInt(mailbox)];
    }

    pub fn count(self: *Server, mailbox: Mailbox) !usize {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.box(mailbox).count();
    }

    pub fn deliverExternal(self: *Server, mailbox: Mailbox, body: []const u8) !u32 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.box(mailbox).add(body, 0);
    }

    pub fn removeExternal(self: *Server, mailbox: Mailbox, uid: u32) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const folder = self.box(mailbox);
        const message = folder.find(uid) orelse return error.UnknownFixtureUid;
        message.uid = 0;
        folder.modseq += 1;
    }

    pub fn setFlagsExternal(self: *Server, mailbox: Mailbox, uid: u32, flags: u8) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const folder = self.box(mailbox);
        const message = folder.find(uid) orelse return error.UnknownFixtureUid;
        if (message.flags == flags) return;
        folder.modseq += 1;
        message.flags = flags;
        message.modseq = folder.modseq;
    }

    pub const EpochMember = struct { uid: u32, body: []const u8, flags: u8 = 0 };

    /// A server-side mailbox rebuild may reuse the previous UIDs for
    /// different messages and assign new UIDs to surviving content.
    pub fn replaceEpoch(self: *Server, mailbox: Mailbox, validity: u32, members: []const EpochMember) !void {
        var replacement: Box = .{ .validity = validity };
        if (validity == 0) return error.InvalidFixtureEpoch;
        if (members.len > replacement.messages.len) return error.FixtureMailboxFull;
        for (members, 0..) |member, index| {
            if (member.uid == 0 or member.uid == std.math.maxInt(u32) or replacement.find(member.uid) != null) return error.InvalidFixtureUid;
            if (member.body.len > 4096) return error.FixtureBodyTooLarge;
            replacement.modseq += 1;
            replacement.messages[index] = .{ .uid = member.uid, .flags = member.flags, .modseq = replacement.modseq, .len = member.body.len };
            @memcpy(replacement.messages[index].bytes[0..member.body.len], member.body);
            replacement.next_uid = @max(replacement.next_uid, member.uid + 1);
        }
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        self.box(mailbox).* = replacement;
    }

    pub fn messageFlags(self: *Server, mailbox: Mailbox, uid: u32) !u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return (self.box(mailbox).find(uid) orelse return error.UnknownFixtureUid).flags;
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
            error.EndOfStream, error.ReadFailed, error.WriteFailed => {},
            else => std.log.warn("native IMAP fixture: {s}", .{@errorName(err)}),
        };
    }

    fn session(self: *Server, stream: Io.net.Stream) !void {
        var input_buffer: [8192]u8 = undefined;
        var output_buffer: [8192]u8 = undefined;
        var input = stream.reader(self.io, &input_buffer);
        var output = stream.writer(self.io, &output_buffer);
        const r = &input.interface;
        const w = &output.interface;
        try w.writeAll("* PREAUTH [CAPABILITY IMAP4rev1 UIDPLUS] fixture\r\n");
        try w.flush();
        var selected: ?Mailbox = null;
        while (true) {
            const line = mem.trimEnd(u8, (try r.takeDelimiter('\n')) orelse return, "\r");
            const split = mem.findScalar(u8, line, ' ') orelse return error.InvalidCommand;
            var tag_buffer: [32]u8 = undefined;
            if (split == 0 or split > tag_buffer.len) return error.InvalidCommand;
            @memcpy(tag_buffer[0..split], line[0..split]);
            const tag = tag_buffer[0..split];
            const command = line[split + 1 ..];
            if (mem.eql(u8, command, "CAPABILITY")) {
                try w.print("* CAPABILITY IMAP4rev1 UIDPLUS{s}\r\n", .{if (self.condstore.load(.acquire)) " CONDSTORE" else ""});
            } else if (mem.startsWith(u8, command, "LIST ")) {
                try w.writeAll("* LIST () \"/\" INBOX\r\n* LIST (\\Archive) \"/\" Archive\r\n* LIST (\\Trash) \"/\" Trash\r\n* LIST (\\Drafts) \"/\" Drafts\r\n* LIST (\\Sent) \"/\" Sent\r\n* LIST (\\Noselect) \"/\" Hidden\r\n");
            } else if (mem.startsWith(u8, command, "EXAMINE ") or mem.startsWith(u8, command, "SELECT ")) {
                const readonly = mem.startsWith(u8, command, "EXAMINE ");
                const requested_modseq = mem.endsWith(u8, command, " (CONDSTORE)");
                const folder_end = if (requested_modseq) command.len - " (CONDSTORE)".len else command.len;
                selected = try mailboxName(command[(mem.findScalar(u8, command, ' ') orelse unreachable) + 1 .. folder_end]);
                const copy = try self.snapshot(selected.?);
                if (requested_modseq and self.condstore.load(.acquire)) try w.print("* OK [HIGHESTMODSEQ {d}] modseq\r\n", .{copy.modseq});
                try w.print("* FLAGS (\\Seen \\Answered \\Flagged \\Draft \\Deleted)\r\n* {d} EXISTS\r\n* OK [UIDVALIDITY {d}] generation\r\n* OK [UIDNEXT {d}] next\r\n{s} OK [{s}] selected\r\n", .{ copy.count(), copy.validity, copy.next_uid, tag, if (readonly) "READ-ONLY" else "READ-WRITE" });
                try w.flush();
                continue;
            } else if (mem.startsWith(u8, command, "UID SEARCH ")) {
                const copy = try self.snapshot(selected orelse return error.NotSelected);
                const criteria = command["UID SEARCH ".len..];
                const all = mem.eql(u8, criteria, "ALL");
                if (all and copy.count() == 0) _ = self.empty_searches.fetchAdd(1, .monotonic);
                if (!all) {
                    _ = self.scoped_searches.fetchAdd(1, .monotonic);
                    if (self.reject_date_search.load(.acquire)) {
                        try w.print("{s} NO scoped search unavailable\r\n", .{tag});
                        try w.flush();
                        continue;
                    }
                }
                var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer scratch.deinit();
                const a = scratch.allocator();
                const since = if (mem.startsWith(u8, criteria, "SENTSINCE ")) try searchDate(a, criteria["SENTSINCE ".len..]) else null;
                if (!all and since == null and !mem.eql(u8, criteria, "NOT HEADER Date \"\"")) return error.InvalidCommand;
                var matches: std.ArrayList(u32) = .empty;
                for (copy.messages) |message| if (message.uid != 0) {
                    if (since) |floor| {
                        const date = (try mail_date.instant(a, message.bytes[0..message.len])) orelse continue;
                        if (mem.order(u8, date[0..10], floor) == .lt) continue;
                    } else if (!all and try mail_date.header(a, message.bytes[0..message.len]) != null) continue;
                    try matches.append(a, message.uid);
                };
                if (!(all and self.omit_all_search.load(.acquire)) and !(matches.items.len == 0 and self.omit_empty_search.load(.acquire))) {
                    if (self.esearch.load(.acquire)) {
                        try w.print("* ESEARCH (TAG \"{s}\") UID COUNT {d}", .{ tag, matches.items.len });
                        if (matches.items.len != 0) {
                            try w.writeAll(" ALL ");
                            for (matches.items, 0..) |uid, index| {
                                if (index != 0) try w.writeByte(',');
                                try w.print("{d}", .{uid});
                            }
                        }
                    } else {
                        try w.writeAll("* SEARCH");
                        for (matches.items) |uid| try w.print(" {d}", .{uid});
                    }
                    try w.writeAll("\r\n");
                }
            } else if (mem.startsWith(u8, command, "UID FETCH ")) {
                const args = command["UID FETCH ".len..];
                const set = args[0 .. mem.findScalar(u8, args, ' ') orelse return error.InvalidCommand];
                const uid_only = mem.endsWith(u8, args, " (UID)");
                if (uid_only) _ = self.uid_list_fetches.fetchAdd(1, .monotonic);
                if (uid_only and self.omit_uid_list.load(.acquire)) {
                    try w.print("{s} OK fixture\r\n", .{tag});
                    try w.flush();
                    continue;
                }
                const failing = self.fail_fetch_uid.load(.acquire);
                if (failing != 0 and try inSet(set, failing)) {
                    self.fail_fetch_uid.store(0, .release);
                    return;
                }
                const body_requested = mem.find(u8, command, "BODY.PEEK[]") != null;
                const date_requested = mem.find(u8, command, "BODY.PEEK[HEADER.FIELDS (DATE)]") != null;
                const changed_since: ?u64 = if (mem.find(u8, command, "(CHANGEDSINCE ")) |start| blk: {
                    const raw = command[start + "(CHANGEDSINCE ".len ..];
                    const end = mem.findScalar(u8, raw, ')') orelse return error.InvalidCommand;
                    _ = self.changed_fetches.fetchAdd(1, .monotonic);
                    break :blk try std.fmt.parseInt(u64, raw[0..end], 10);
                } else null;
                if (changed_since != null and (!self.condstore.load(.acquire) or self.reject_changed_since.load(.acquire))) {
                    try w.print("{s} BAD CHANGEDSINCE unsupported\r\n", .{tag});
                    try w.flush();
                    continue;
                }
                if (!body_requested and !date_requested) _ = self.flag_fetches.fetchAdd(1, .monotonic);
                const copy = try self.snapshot(selected orelse return error.NotSelected);
                for (copy.messages, 1..) |message, sequence| {
                    if (message.uid == 0 or !try inSet(set, message.uid)) continue;
                    if (changed_since) |floor| if (message.modseq <= floor) continue;
                    if (!body_requested and !date_requested) _ = self.flag_messages.fetchAdd(1, .monotonic);
                    try w.print("* {d} FETCH (UID {d} FLAGS (", .{ sequence, message.uid });
                    try writeFlags(w, message.flags);
                    try w.writeAll(")");
                    if (changed_since != null) try w.print(" MODSEQ ({d})", .{message.modseq});
                    if (body_requested) {
                        _ = self.body_reads.fetchAdd(1, .monotonic);
                        try w.print(" BODY[] {{{d}}}\r\n", .{message.len});
                        try w.writeAll(message.bytes[0..message.len]);
                    } else if (date_requested) {
                        _ = self.header_reads.fetchAdd(1, .monotonic);
                        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                        defer scratch.deinit();
                        const a = scratch.allocator();
                        const header = if (try mail_date.header(a, message.bytes[0..message.len])) |date| try std.fmt.allocPrint(a, "Date: {s}\r\n\r\n", .{date}) else "\r\n";
                        try w.print(" BODY[HEADER.FIELDS (DATE)] {{{d}}}\r\n", .{header.len});
                        try w.writeAll(header);
                    }
                    try w.writeAll(")\r\n");
                }
            } else if (mem.startsWith(u8, command, "UID STORE ")) {
                const args = command["UID STORE ".len..];
                const uid = try uidBeforeSpace(args);
                const modifier = args[(mem.findScalar(u8, args, ' ') orelse return error.InvalidCommand) + 1 ..];
                const adding = mem.startsWith(u8, modifier, "+FLAGS.SILENT ");
                if (!adding and !mem.startsWith(u8, modifier, "-FLAGS.SILENT ")) return error.InvalidCommand;
                const flags = try parseFlags(modifier);
                try self.mutex.lock(self.io);
                const folder = self.box(selected orelse {
                    self.mutex.unlock(self.io);
                    return error.NotSelected;
                });
                if (folder.find(uid)) |message| {
                    const before = message.flags;
                    if (adding) message.flags |= flags else message.flags &= ~flags;
                    if (message.flags != before) {
                        folder.modseq += 1;
                        message.modseq = folder.modseq;
                    }
                }
                self.mutex.unlock(self.io);
                _ = self.writes.fetchAdd(1, .monotonic);
            } else if (mem.startsWith(u8, command, "UID COPY ")) {
                const args = command["UID COPY ".len..];
                const uid = try uidBeforeSpace(args);
                const target = try mailboxName(args[(mem.findScalar(u8, args, ' ') orelse return error.InvalidCommand) + 1 ..]);
                var copy = try self.snapshot(selected orelse return error.NotSelected);
                const message = copy.find(uid) orelse return error.UnknownFixtureUid;
                const new_uid = try self.add(target, message.bytes[0..message.len], message.flags);
                _ = self.writes.fetchAdd(1, .monotonic);
                _ = self.copies.fetchAdd(1, .monotonic);
                try w.print("{s} OK [COPYUID {d} {d} {d}] copied\r\n", .{ tag, (try self.snapshot(target)).validity, uid, new_uid });
                try w.flush();
                continue;
            } else if (mem.startsWith(u8, command, "APPEND ")) {
                const args = command["APPEND ".len..];
                const end = if (args.len > 0 and args[0] == '"') (mem.findScalarPos(u8, args, 1, '"') orelse return error.InvalidCommand) + 1 else mem.findScalar(u8, args, ' ') orelse return error.InvalidCommand;
                const target = try mailboxName(args[0..end]);
                const flags = try parseFlags(args[end..]);
                const start = mem.findScalarLast(u8, args, '{') orelse return error.InvalidCommand;
                if (args[args.len - 1] != '}') return error.InvalidCommand;
                const len = try std.fmt.parseInt(usize, args[start + 1 .. args.len - 1], 10);
                var body: [4096]u8 = undefined;
                if (len > body.len) return error.FixtureBodyTooLarge;
                try w.writeAll("+ ready\r\n");
                try w.flush();
                try r.readSliceAll(body[0..len]);
                var crlf: [2]u8 = undefined;
                try r.readSliceAll(&crlf);
                if (!mem.eql(u8, &crlf, "\r\n")) return error.InvalidCommand;
                const uid = try self.add(target, body[0..len], flags);
                _ = self.writes.fetchAdd(1, .monotonic);
                _ = self.appends.fetchAdd(1, .monotonic);
                if (self.lose_append_reply.swap(false, .acq_rel)) return;
                try w.print("{s} OK [APPENDUID {d} {d}] appended\r\n", .{ tag, (try self.snapshot(target)).validity, uid });
                try w.flush();
                continue;
            } else if (mem.startsWith(u8, command, "UID EXPUNGE ")) {
                const uid = try std.fmt.parseInt(u32, command["UID EXPUNGE ".len..], 10);
                const mailbox = selected orelse return error.NotSelected;
                try self.mutex.lock(self.io);
                if (self.box(mailbox).find(uid)) |message| {
                    if ((message.flags & 16) != 0) {
                        message.uid = 0;
                        self.box(mailbox).modseq += 1;
                    }
                }
                self.mutex.unlock(self.io);
                _ = self.writes.fetchAdd(1, .monotonic);
                _ = self.expunges.fetchAdd(1, .monotonic);
            } else {
                try w.print("{s} BAD unsupported\r\n", .{tag});
                try w.flush();
                continue;
            }
            try w.print("{s} OK fixture\r\n", .{tag});
            try w.flush();
        }
    }

    fn snapshot(self: *Server, mailbox: Mailbox) !Box {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.box(mailbox).*;
    }

    fn add(self: *Server, mailbox: Mailbox, body: []const u8, flags: u8) !u32 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.box(mailbox).add(body, flags);
    }
};

fn searchDate(arena: std.mem.Allocator, input: []const u8) ![]const u8 {
    var parts = mem.splitScalar(u8, input, '-');
    const day = try std.fmt.parseInt(u8, parts.next() orelse return error.InvalidCommand, 10);
    const month = parts.next() orelse return error.InvalidCommand;
    const year = try std.fmt.parseInt(u16, parts.next() orelse return error.InvalidCommand, 10);
    if (parts.next() != null) return error.InvalidCommand;
    for ([_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }, 1..) |name, index| {
        if (std.ascii.eqlIgnoreCase(month, name)) return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, index, day });
    }
    return error.InvalidCommand;
}

fn mailboxName(raw: []const u8) !Mailbox {
    const name = mem.trim(u8, raw, " \"");
    inline for (std.meta.tags(Mailbox)) |mailbox| {
        if (std.ascii.eqlIgnoreCase(name, @tagName(mailbox))) return mailbox;
    }
    return error.UnknownFixtureMailbox;
}

fn uidBeforeSpace(raw: []const u8) !u32 {
    return std.fmt.parseInt(u32, raw[0 .. mem.findScalar(u8, raw, ' ') orelse raw.len], 10);
}

fn inSet(set: []const u8, uid: u32) !bool {
    var parts = mem.splitScalar(u8, set, ',');
    while (parts.next()) |part| {
        if (mem.findScalar(u8, part, ':')) |colon| {
            const first = try std.fmt.parseInt(u32, part[0..colon], 10);
            const last = if (mem.eql(u8, part[colon + 1 ..], "*")) std.math.maxInt(u32) else try std.fmt.parseInt(u32, part[colon + 1 ..], 10);
            if (uid >= @min(first, last) and uid <= @max(first, last)) return true;
        } else if (try std.fmt.parseInt(u32, part, 10) == uid) return true;
    }
    return false;
}

const flag_names = [_][]const u8{ "\\Seen", "\\Answered", "\\Flagged", "\\Draft", "\\Deleted" };

fn parseFlags(raw: []const u8) !u8 {
    const first = mem.findScalar(u8, raw, '(') orelse return error.InvalidCommand;
    const end = mem.findScalarPos(u8, raw, first + 1, ')') orelse return error.InvalidCommand;
    var words = mem.tokenizeScalar(u8, raw[first + 1 .. end], ' ');
    var flags: u8 = 0;
    while (words.next()) |word| {
        for (flag_names, 0..) |flag, bit| {
            if (std.ascii.eqlIgnoreCase(word, flag)) {
                flags |= @as(u8, 1) << @intCast(bit);
                break;
            }
        } else return error.InvalidFixtureFlag;
    }
    return flags;
}

fn writeFlags(writer: *Io.Writer, flags: u8) !void {
    var first = true;
    for (flag_names, 0..) |flag, bit| if ((flags & (@as(u8, 1) << @intCast(bit))) != 0) {
        if (!first) try writer.writeByte(' ');
        first = false;
        try writer.writeAll(flag);
    };
}
