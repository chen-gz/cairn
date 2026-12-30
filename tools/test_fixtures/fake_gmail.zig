//! Synthetic Gmail label mailbox served only through the isolated TLS proxy.
const std = @import("std");
const Reply = @import("fake_graph_native.zig").Reply;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const mail_date = @import("mail_date.zig");

const root = "/gmail/v1/users/me";
const Label = enum { INBOX, SENT, DRAFT, SPAM, TRASH, Label_1, Label_2, UNREAD, STARRED, IMPORTANT };
const Labels = std.EnumSet(Label);

const Message = struct {
    id: u32 = 0,
    alive: bool = false,
    labels: Labels = .empty,
    history: u64 = 0,
    length: usize = 0,
    raw: [8192]u8 = undefined,

    fn has(self: Message, label: Label) bool {
        return self.alive and self.labels.contains(label) and (label == .SPAM or label == .TRASH or !(self.labels.contains(.TRASH) or self.labels.contains(.SPAM)));
    }
};

pub const State = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    messages: [32]Message = @splat(.{}),
    revision: u64 = 100,
    next_id: u32 = 1,
    expired_before: u64 = 0,
    lists: std.atomic.Value(u32) = .init(0),
    history_reads: std.atomic.Value(u32) = .init(0),
    raw_reads: std.atomic.Value(u32) = .init(0),
    date_reads: std.atomic.Value(u32) = .init(0),
    writes: std.atomic.Value(u32) = .init(0),
    imports: std.atomic.Value(u32) = .init(0),
    sends: std.atomic.Value(u32) = .init(0),
    lost_import: std.atomic.Value(bool) = .init(false),
    lost_send: std.atomic.Value(bool) = .init(false),
    lost_modify: std.atomic.Value(bool) = .init(false),
    altered_import: std.atomic.Value(bool) = .init(false),
    disappear_on_read: std.atomic.Value(u32) = .init(0),

    pub fn init(io: Io) !State {
        var result: State = .{ .io = io };
        _ = try result.insert(.initMany(&.{ .INBOX, .Label_1, .UNREAD }), sample(1));
        _ = try result.insert(.initMany(&.{.INBOX}), sample(2));
        _ = try result.insert(.initMany(&.{ .TRASH, .Label_1 }), sample(3));
        _ = try result.insert(.initMany(&.{.Label_1}), sample(4));
        return result;
    }

    fn insert(self: *State, labels: Labels, raw: []const u8) !u32 {
        if (raw.len > 8192) return error.FixtureTooLarge;
        for (&self.messages) |*message| {
            if (message.id != 0) continue;
            const id = self.next_id;
            self.next_id += 1;
            self.revision += 1;
            message.* = .{ .id = id, .alive = true, .labels = labels, .history = self.revision, .length = raw.len };
            @memcpy(message.raw[0..raw.len], raw);
            return id;
        }
        return error.FixtureCapacity;
    }

    fn find(self: *State, id: u32) ?*Message {
        for (&self.messages) |*message| if (message.id == id and message.alive) return message;
        return null;
    }

    fn touch(self: *State, message: *Message) void {
        self.revision += 1;
        message.history = self.revision;
    }

    pub fn deliver(self: *State) !u32 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.insert(.initMany(&.{ .INBOX, .UNREAD }), sample(5));
    }

    pub fn deliverRaw(self: *State, raw: []const u8) !u32 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.insert(.initMany(&.{ .INBOX, .UNREAD }), raw);
    }

    pub fn duplicate(self: *State, id: u32, label: Label) !u32 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const original = (self.find(id) orelse return error.FixtureMissing).*;
        return self.insert(.initOne(label), original.raw[0..original.length]);
    }

    pub fn flagsExternally(self: *State, id: u32) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const message = self.find(id) orelse return error.FixtureMissing;
        message.labels.remove(.UNREAD);
        message.labels.insert(.STARRED);
        message.labels.insert(.IMPORTANT);
        self.touch(message);
    }

    pub fn removeExternally(self: *State, id: u32, label: ?Label) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const message = self.find(id) orelse return error.FixtureMissing;
        if (label) |value| message.labels.remove(value) else message.alive = false;
        self.touch(message);
    }

    pub fn expireHistory(self: *State) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        self.revision += 1;
        self.expired_before = self.revision;
    }

    pub fn hasLabel(self: *State, id: u32, label: Label) !bool {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.find(id)) |message| message.has(label) else false;
    }

    pub fn count(self: *State, label: Label) !usize {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var total: usize = 0;
        for (self.messages) |message| total += @intFromBool(message.has(label));
        return total;
    }

    pub fn respond(self: *State, arena: Allocator, method: []const u8, path: []const u8, body: []const u8) !Reply {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!mem.startsWith(u8, path, root ++ "/")) return error.InvalidGmailFixturePath;
        const resource = path[root.len..];
        if (mem.eql(u8, method, "GET")) {
            if (mem.eql(u8, resource, "/labels")) return .{ .body =
            \\{"labels":[{"id":"INBOX","name":"INBOX","type":"system"},{"id":"SENT","name":"SENT","type":"system"},{"id":"DRAFT","name":"DRAFT","type":"system"},{"id":"SPAM","name":"SPAM","type":"system"},{"id":"TRASH","name":"TRASH","type":"system"},{"id":"UNREAD","name":"UNREAD","type":"system"},{"id":"STARRED","name":"STARRED","type":"system"},{"id":"CATEGORY_SOCIAL","name":"CATEGORY_SOCIAL","type":"system"},{"id":"Label_1","name":"Projects/Quarter","type":"user"},{"id":"Label_2","name":"Second","type":"user"}]}
            };
            if (mem.eql(u8, resource, "/profile")) return json(arena, .{ .historyId = try number(arena, self.revision) });
            if (mem.startsWith(u8, resource, "/messages?")) return self.list(arena, resource);
            if (mem.startsWith(u8, resource, "/history?")) return self.history(arena, resource);
            if (mem.startsWith(u8, resource, "/messages/")) {
                const args = resource["/messages/".len..];
                const end = mem.findScalar(u8, args, '?') orelse return error.InvalidGmailFixturePath;
                const message = self.find(try parseId(args[0..end])) orelse return .{ .status = 404, .body = "{}" };
                if (self.disappear_on_read.load(.acquire) == message.id) {
                    self.disappear_on_read.store(0, .release);
                    message.alive = false;
                    self.touch(message);
                    return .{ .status = 404, .body = "{}" };
                }
                const mode = query(resource, "format") orelse return error.InvalidGmailFixturePath;
                if (mem.eql(u8, mode, "minimal")) return self.row(arena, message.*, false);
                if (mem.eql(u8, mode, "metadata")) {
                    if (!mem.eql(u8, query(resource, "metadataHeaders") orelse "", "Date")) return error.InvalidGmailFixturePath;
                    _ = self.date_reads.fetchAdd(1, .monotonic);
                    const Header = struct { name: []const u8, value: []const u8 };
                    const date = try mail_date.header(arena, message.raw[0..message.length]);
                    const headers: []const Header = if (date) |value| &.{.{ .name = "Date", .value = value }} else &.{};
                    var ids: std.ArrayList([]const u8) = .empty;
                    var iter = message.labels.iterator();
                    while (iter.next()) |label| try ids.append(arena, @tagName(label));
                    return json(arena, .{ .id = try messageId(arena, message.id), .labelIds = ids.items, .payload = .{ .headers = headers } });
                }
                if (mem.eql(u8, mode, "raw")) {
                    _ = self.raw_reads.fetchAdd(1, .monotonic);
                    return self.row(arena, message.*, true);
                }
            }
        }
        if (mem.eql(u8, method, "POST")) {
            if (mem.startsWith(u8, resource, "/messages/import?")) return self.importMessage(arena, body, false);
            if (mem.eql(u8, resource, "/messages/send")) return self.importMessage(arena, body, true);
            if (mem.startsWith(u8, resource, "/messages/") and mem.endsWith(u8, resource, "/modify")) {
                const id = try parseId(resource["/messages/".len .. resource.len - "/modify".len]);
                const message = self.find(id) orelse return .{ .status = 404, .body = "{}" };
                const patch = try std.json.parseFromSliceLeaky(struct { addLabelIds: []const []const u8 = &.{}, removeLabelIds: []const []const u8 = &.{} }, arena, body, .{});
                for (patch.addLabelIds) |label| message.labels.insert(std.meta.stringToEnum(Label, label) orelse return error.InvalidFixtureLabel);
                for (patch.removeLabelIds) |label| message.labels.remove(std.meta.stringToEnum(Label, label) orelse return error.InvalidFixtureLabel);
                self.touch(message);
                _ = self.writes.fetchAdd(1, .monotonic);
                if (self.lost_modify.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
                return self.row(arena, message.*, false);
            }
        }
        if (mem.eql(u8, method, "DELETE") and mem.startsWith(u8, resource, "/messages/")) {
            const message = self.find(try parseId(resource["/messages/".len..])) orelse return .{ .status = 404, .body = "{}" };
            message.alive = false;
            self.touch(message);
            _ = self.writes.fetchAdd(1, .monotonic);
            return .{ .status = if (message.id == 3) @as(u16, 200) else 204, .body = "" };
        }
        return error.UnexpectedGmailFixtureRequest;
    }

    fn list(self: *State, arena: Allocator, resource: []const u8) !Reply {
        _ = self.lists.fetchAdd(1, .monotonic);
        const label = std.meta.stringToEnum(Label, query(resource, "labelIds") orelse return error.InvalidGmailFixturePath) orelse return error.InvalidFixtureLabel;
        const spam = query(resource, "includeSpamTrash") orelse return error.InvalidGmailFixturePath;
        if (!mem.eql(u8, spam, if (label == .TRASH or label == .SPAM) "true" else "false")) return error.InvalidGmailFixturePath;
        var offset: usize = 0;
        if (query(resource, "pageToken")) |token| {
            if (!mem.startsWith(u8, token, "page%2B")) return error.InvalidGmailFixturePath;
            offset = try std.fmt.parseInt(usize, token["page%2B".len..], 10);
        }
        const Ref = struct { id: []const u8 };
        var entries: std.ArrayList(Ref) = .empty;
        for (self.messages) |message| if (message.has(label)) try entries.append(arena, .{ .id = try messageId(arena, message.id) });
        if (offset > entries.items.len) return error.InvalidGmailFixturePath;
        const end = @min(offset + 1, entries.items.len);
        return json(arena, .{ .messages = entries.items[offset..end], .nextPageToken = if (end < entries.items.len) try std.fmt.allocPrint(arena, "page+{d}", .{end}) else null });
    }

    fn history(self: *State, arena: Allocator, resource: []const u8) !Reply {
        _ = self.history_reads.fetchAdd(1, .monotonic);
        const start = try std.fmt.parseInt(u64, query(resource, "startHistoryId") orelse return error.InvalidGmailFixturePath, 10);
        if (start < self.expired_before) return .{ .status = 404, .body = "{}" };
        const Ref = struct { id: []const u8 };
        const Record = struct { messages: []const Ref };
        var records: std.ArrayList(Record) = .empty;
        for (self.messages) |message| {
            if (message.id == 0 or message.history <= start) continue;
            const changed = try arena.alloc(Ref, 1);
            changed[0] = .{ .id = try messageId(arena, message.id) };
            try records.append(arena, .{ .messages = changed });
        }
        var offset: usize = 0;
        if (query(resource, "pageToken")) |token| {
            if (!mem.startsWith(u8, token, "hist%2B")) return error.InvalidGmailFixturePath;
            offset = try std.fmt.parseInt(usize, token["hist%2B".len..], 10);
        }
        if (offset > records.items.len) return error.InvalidGmailFixturePath;
        const end = @min(offset + 1, records.items.len);
        return json(arena, .{ .history = records.items[offset..end], .historyId = try number(arena, self.revision), .nextPageToken = if (end < records.items.len) try std.fmt.allocPrint(arena, "hist+{d}", .{end}) else null });
    }

    fn row(self: *State, arena: Allocator, message: Message, raw: bool) !Reply {
        _ = self;
        var ids: std.ArrayList([]const u8) = .empty;
        var iter = message.labels.iterator();
        while (iter.next()) |label| try ids.append(arena, @tagName(label));
        const encoder = std.base64.url_safe_no_pad.Encoder;
        const encoded = if (raw) encoder.encode(try arena.alloc(u8, encoder.calcSize(message.length)), message.raw[0..message.length]) else null;
        return json(arena, .{ .id = try messageId(arena, message.id), .labelIds = ids.items, .raw = encoded });
    }

    fn importMessage(self: *State, arena: Allocator, body: []const u8, send: bool) !Reply {
        const request = try std.json.parseFromSliceLeaky(struct { raw: []const u8, labelIds: []const []const u8 = &.{} }, arena, body, .{});
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const raw = try arena.alloc(u8, try decoder.calcSizeForSlice(request.raw));
        try decoder.decode(raw, request.raw);
        var labels: Labels = .empty;
        if (send) labels.insert(.SENT) else for (request.labelIds) |label| labels.insert(std.meta.stringToEnum(Label, label) orelse return error.InvalidFixtureLabel);
        const stored = if (!send and self.altered_import.swap(false, .acq_rel)) try mem.concat(arena, u8, &.{ "X-Fixture-Provider: changed\r\n", raw }) else raw;
        const id = try self.insert(labels, stored);
        _ = self.writes.fetchAdd(1, .monotonic);
        if (send) {
            _ = self.sends.fetchAdd(1, .monotonic);
            if (self.lost_send.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        } else {
            _ = self.imports.fetchAdd(1, .monotonic);
            if (self.lost_import.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        }
        return self.row(arena, self.find(id).?.*, false);
    }
};

fn number(arena: Allocator, id: u64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{id});
}

fn messageId(arena: Allocator, id: u32) ![]const u8 {
    return std.fmt.allocPrint(arena, "g{d}", .{id});
}

fn parseId(value: []const u8) !u32 {
    if (!mem.startsWith(u8, value, "g")) return error.InvalidFixtureMessage;
    return std.fmt.parseInt(u32, value[1..], 10);
}

fn query(path: []const u8, key: []const u8) ?[]const u8 {
    const start = mem.findScalar(u8, path, '?') orelse return null;
    var parts = mem.splitScalar(u8, path[start + 1 ..], '&');
    while (parts.next()) |part| {
        if (part.len > key.len and part[key.len] == '=' and mem.startsWith(u8, part, key)) return part[key.len + 1 ..];
    }
    return null;
}

fn json(arena: Allocator, value: anytype) !Reply {
    return .{ .body = try std.json.Stringify.valueAlloc(arena, value, .{ .emit_null_optional_fields = false }) };
}

fn sample(comptime id: u32) []const u8 {
    return std.fmt.comptimePrint("From: Fixture <fixture@example.invalid>\r\nTo: receiver@example.invalid\r\nSubject: Gmail fixture {d}\r\nMessage-ID: <gmail-{d}@example.invalid>\r\nDate: Tue, 29 Dec 2026 10:00:00 +0000\r\n\r\nGmail fixture body {d}\r\n", .{ id, id, id });
}
