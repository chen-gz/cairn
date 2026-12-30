//! Stateful Graph API data behind the isolated HTTPS fixture. Every folder
//! and message id belongs solely to this in-memory synthetic mailbox.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const mail_date = @import("mail_date.zig");
const graph = "https://graph.microsoft.com/v1.0/me";
const root = "/v1.0/me";

pub const Reply = struct {
    body: []const u8,
    content_type: []const u8 = "application/json",
    status: u16 = 200,
    headers: []const std.http.Header = &.{},
};

pub const Folder = enum {
    inbox,
    sent,
    drafts,
    trash,
    archive,
    projects,
    nested,

    fn id(self: Folder) []const u8 {
        return switch (self) {
            .inbox => "id-inbox",
            .sent => "id-sent",
            .drafts => "id-drafts",
            .trash => "id-trash",
            .archive => "id-archive",
            .projects => "id-projects",
            .nested => "id-nested",
        };
    }

    fn name(self: Folder) []const u8 {
        return switch (self) {
            .inbox => "收件箱",
            .sent => "已发送邮件",
            .drafts => "草稿",
            .trash => "已删除邮件",
            .archive => "归档",
            .projects => "A/B%",
            .nested => "子文件夹",
        };
    }

    fn row(self: Folder) FolderRow {
        return .{ .id = self.id(), .displayName = self.name(), .childFolderCount = if (self == .projects) 1 else 0 };
    }

    fn resolve(value: []const u8) ?Folder {
        for (std.meta.tags(Folder)) |folder| if (mem.eql(u8, value, folder.id())) return folder;
        if (mem.eql(u8, value, "inbox")) return .inbox;
        if (mem.eql(u8, value, "sentitems")) return .sent;
        if (mem.eql(u8, value, "drafts")) return .drafts;
        if (mem.eql(u8, value, "deleteditems")) return .trash;
        if (mem.eql(u8, value, "archive")) return .archive;
        return null;
    }
};

const FolderRow = struct { id: []const u8, displayName: []const u8, childFolderCount: usize };

const Message = struct {
    id: u32 = 0,
    folder: Folder = .inbox,
    alive: bool = false,
    seen: bool = false,
    flagged: bool = false,
    length: usize = 0,
    body: [8192]u8 = undefined,

    fn event(self: *const Message, version: u32, removed: bool) Event {
        return .{ .id = self.id, .folder = self.folder, .version = version, .removed = removed, .seen = self.seen, .flagged = self.flagged };
    }
};

const Event = struct {
    id: u32,
    folder: Folder,
    version: u32,
    removed: bool,
    seen: bool,
    flagged: bool,

    fn row(self: Event, arena: Allocator) !MessageRow {
        return .{
            .id = try std.fmt.allocPrint(arena, "m{d}", .{self.id}),
            .isRead = self.seen,
            .isDraft = self.folder == .drafts,
            .flag = .{ .flagStatus = if (self.flagged) "flagged" else "notFlagged" },
            .@"@removed" = if (self.removed) .{ .reason = "deleted" } else null,
        };
    }
};

const MessageRow = struct {
    id: []const u8,
    isRead: bool,
    isDraft: bool,
    flag: struct { flagStatus: []const u8 },
    @"@removed": ?struct { reason: []const u8 } = null,
};

pub const State = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    version: u32 = 0,
    next_id: u32 = 1,
    messages: [32]Message = @splat(.{}),
    events: [256]Event = undefined,
    event_count: usize = 0,
    delta_initial: std.atomic.Value(u32) = .init(0),
    delta_resume: std.atomic.Value(u32) = .init(0),
    delta_pages: std.atomic.Value(u32) = .init(0),
    mime_reads: std.atomic.Value(u32) = .init(0),
    date_reads: std.atomic.Value(u32) = .init(0),
    writes: std.atomic.Value(u32) = .init(0),
    sends: std.atomic.Value(u32) = .init(0),
    copies: std.atomic.Value(u32) = .init(0),
    moves: std.atomic.Value(u32) = .init(0),
    deletes: std.atomic.Value(u32) = .init(0),
    patches: std.atomic.Value(u32) = .init(0),
    drafts: std.atomic.Value(u32) = .init(0),
    expire_next: std.atomic.Value(bool) = .init(false),
    full_tombstone: std.atomic.Value(u32) = .init(0),
    fail_next_page: std.atomic.Value(bool) = .init(false),
    hostile_next: std.atomic.Value(bool) = .init(false),
    send_status: std.atomic.Value(u16) = .init(202),
    lose_send_reply: std.atomic.Value(bool) = .init(false),
    lose_create_reply: std.atomic.Value(bool) = .init(false),

    pub fn init(io: Io) !State {
        var result: State = .{ .io = io };
        _ = try result.add(.inbox, fixtureBody(1), false, false);
        _ = try result.add(.inbox, fixtureBody(2), false, false);
        _ = try result.add(.nested, fixtureBody(3), true, false);
        return result;
    }

    pub fn deliver(self: *State, body: []const u8) !u32 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return (try self.add(.inbox, body, false, false)).id;
    }

    pub fn externalSeen(self: *State, id: u32, seen: bool) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const message = self.find(id) orelse return error.UnknownFixtureMessage;
        message.seen = seen;
        try self.record(message, false);
    }

    pub fn externalDelete(self: *State, id: u32) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const message = self.find(id) orelse return error.UnknownFixtureMessage;
        try self.record(message, true);
        message.alive = false;
    }

    pub fn externalEditDraft(self: *State, body: []const u8) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.messages) |*message| {
            if (!message.alive or message.folder != .drafts) continue;
            if (body.len > message.body.len) return error.FixtureMessageTooLarge;
            @memcpy(message.body[0..body.len], body);
            message.length = body.len;
            return self.record(message, false);
        }
        return error.UnknownFixtureMessage;
    }

    pub fn count(self: *State, folder: Folder) !usize {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var result: usize = 0;
        for (&self.messages) |*message| if (message.alive and message.folder == folder) {
            result += 1;
        };
        return result;
    }

    fn add(self: *State, folder: Folder, body: []const u8, seen: bool, flagged: bool) !*Message {
        if (body.len > 8192) return error.FixtureMessageTooLarge;
        for (&self.messages) |*message| {
            if (message.alive) continue;
            message.* = .{ .id = self.next_id, .folder = folder, .seen = seen, .flagged = flagged, .alive = true, .length = body.len };
            self.next_id += 1;
            @memcpy(message.body[0..body.len], body);
            try self.record(message, false);
            return message;
        }
        return error.FixtureMailboxFull;
    }

    fn record(self: *State, message: *const Message, removed: bool) !void {
        if (self.event_count == self.events.len) return error.FixtureEventsFull;
        self.version += 1;
        self.events[self.event_count] = message.event(self.version, removed);
        self.event_count += 1;
    }

    fn find(self: *State, id: u32) ?*Message {
        for (&self.messages) |*message| if (message.id == id and message.alive) return message;
        return null;
    }

    /// The shared HTTPS transport already validated the bearer token.
    pub fn respond(self: *State, arena: Allocator, method: []const u8, url: []const u8, body: []const u8) !Reply {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const query_start = mem.findScalar(u8, url, '?') orelse url.len;
        const path = url[0..query_start];
        const query = if (query_start < url.len) url[query_start + 1 ..] else "";
        if (!mem.startsWith(u8, path, root ++ "/")) return error.UnknownGraphPath;
        const resource = path[root.len + 1 ..];
        if (mem.eql(u8, method, "GET")) {
            return self.get(arena, resource, query);
        }
        _ = self.writes.fetchAdd(1, .release);
        if (mem.eql(u8, method, "POST") and mem.eql(u8, resource, "sendMail")) {
            const status = self.send_status.load(.acquire);
            if (status == 202) {
                const raw = try decodeMime(arena, body);
                _ = try self.add(.sent, raw, true, false);
                _ = self.sends.fetchAdd(1, .release);
                if (self.lose_send_reply.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
            }
            return .{ .status = status, .body = "" };
        }
        if (mem.eql(u8, method, "POST") and mem.eql(u8, resource, "messages")) {
            const raw = try decodeMime(arena, body);
            const added = try self.add(.drafts, raw, false, false);
            _ = self.drafts.fetchAdd(1, .release);
            if (self.lose_create_reply.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
            return json(arena, 201, try added.event(self.version, false).row(arena));
        }
        const prefix = "messages/";
        if (mem.startsWith(u8, resource, prefix)) {
            const suffix = resource[prefix.len..];
            const end = mem.findScalar(u8, suffix, '/') orelse suffix.len;
            const id = try parseId(suffix[0..end]);
            const message = self.find(id) orelse return .{ .status = 404, .body = "" };
            if (mem.eql(u8, method, "POST") and (mem.eql(u8, suffix[end..], "/copy") or mem.eql(u8, suffix[end..], "/move"))) {
                const payload = try std.json.parseFromSliceLeaky(struct { destinationId: []const u8 }, arena, body, .{});
                const destination = Folder.resolve(payload.destinationId) orelse return .{ .status = 404, .body = "" };
                const copied = try self.add(destination, message.body[0..message.length], message.seen, message.flagged);
                if (mem.eql(u8, suffix[end..], "/move")) {
                    try self.record(message, true);
                    message.alive = false;
                    _ = self.moves.fetchAdd(1, .release);
                } else {
                    _ = self.copies.fetchAdd(1, .release);
                }
                if (self.lose_create_reply.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
                return json(arena, 201, try copied.event(self.version, false).row(arena));
            }
            if (end != suffix.len) return error.UnknownGraphPath;
            if (mem.eql(u8, method, "PATCH")) {
                const patch = try std.json.parseFromSliceLeaky(struct {
                    isRead: ?bool = null,
                    flag: ?struct { flagStatus: []const u8 } = null,
                }, arena, body, .{});
                if (patch.isRead) |seen| message.seen = seen;
                if (patch.flag) |flag| message.flagged = mem.eql(u8, flag.flagStatus, "flagged");
                try self.record(message, false);
                _ = self.patches.fetchAdd(1, .release);
                return json(arena, 200, try message.event(self.version, false).row(arena));
            }
            if (mem.eql(u8, method, "DELETE")) {
                try self.record(message, true);
                message.alive = false;
                _ = self.deletes.fetchAdd(1, .release);
                return .{ .status = 204, .body = "" };
            }
        }
        return error.UnknownGraphWrite;
    }

    fn get(self: *State, arena: Allocator, resource: []const u8, query: []const u8) !Reply {
        if (mem.eql(u8, resource, "mailFolders")) {
            const folders = [_]FolderRow{ Folder.inbox.row(), Folder.sent.row(), Folder.drafts.row(), Folder.trash.row(), Folder.archive.row(), Folder.projects.row() };
            if (mem.eql(u8, query, "$skiptoken=folders2")) return json(arena, 200, .{ .value = folders[2..] });
            return json(arena, 200, .{ .value = folders[0..2], .@"@odata.nextLink" = graph ++ "/mailFolders?$skiptoken=folders2" });
        }
        const folder_prefix = "mailFolders/";
        if (mem.startsWith(u8, resource, folder_prefix)) {
            const suffix = resource[folder_prefix.len..];
            const end = mem.findScalar(u8, suffix, '/') orelse suffix.len;
            const folder = Folder.resolve(suffix[0..end]) orelse return .{ .status = 404, .body = "" };
            const operation = suffix[end..];
            if (operation.len == 0) return json(arena, 200, folder.row());
            if (mem.eql(u8, operation, "/childFolders")) {
                if (folder == .projects) return json(arena, 200, .{ .value = .{Folder.nested.row()} });
                return json(arena, 200, .{ .value = .{} });
            }
            if (mem.eql(u8, operation, "/messages/delta")) return self.delta(arena, folder, query);
        }
        const message_prefix = "messages/";
        if (mem.startsWith(u8, resource, message_prefix)) {
            const suffix = resource[message_prefix.len..];
            const end = mem.findScalar(u8, suffix, '/') orelse suffix.len;
            const id = try parseId(suffix[0..end]);
            const message = self.find(id) orelse return .{ .status = 404, .body = "" };
            if (end == suffix.len) {
                if (mem.find(u8, query, "internetMessageHeaders") != null) {
                    _ = self.date_reads.fetchAdd(1, .monotonic);
                    const Header = struct { name: []const u8, value: []const u8 };
                    const date = try mail_date.header(arena, message.body[0..message.length]);
                    const headers: []const Header = if (date) |value| &.{.{ .name = "Date", .value = value }} else &.{};
                    return json(arena, 200, .{ .id = try std.fmt.allocPrint(arena, "m{d}", .{id}), .internetMessageHeaders = headers });
                }
                return json(arena, 200, try message.event(self.version, false).row(arena));
            }
            if (mem.eql(u8, suffix[end..], "/$value") or mem.eql(u8, suffix[end..], "/%24value")) {
                _ = self.mime_reads.fetchAdd(1, .release);
                return .{ .content_type = "message/rfc822", .body = try arena.dupe(u8, message.body[0..message.length]) };
            }
        }
        return error.UnknownGraphPath;
    }

    fn delta(self: *State, arena: Allocator, folder: Folder, query: []const u8) !Reply {
        var since: u32 = 0;
        var through = self.version;
        var offset: usize = 0;
        if (mem.startsWith(u8, query, "$deltatoken=d")) {
            _ = self.delta_resume.fetchAdd(1, .release);
            if (self.expire_next.swap(false, .acq_rel)) return .{ .status = 410, .body = "" };
            since = try std.fmt.parseInt(u32, query["$deltatoken=d".len..], 10);
        } else if (mem.startsWith(u8, query, "$skiptoken=n")) {
            _ = self.delta_pages.fetchAdd(1, .release);
            if (self.fail_next_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
            var words = mem.splitScalar(u8, query["$skiptoken=n".len..], '-');
            since = try std.fmt.parseInt(u32, words.next() orelse return error.InvalidFixtureCursor, 10);
            through = try std.fmt.parseInt(u32, words.next() orelse return error.InvalidFixtureCursor, 10);
            offset = try std.fmt.parseInt(usize, words.next() orelse return error.InvalidFixtureCursor, 10);
        } else {
            _ = self.delta_initial.fetchAdd(1, .release);
        }
        if (through > self.version or since > through) return error.InvalidFixtureCursor;
        var rows: std.ArrayList(MessageRow) = .empty;
        if (since == 0) {
            // Reconstruct membership at the selected revision including the
            // last event for any id, so paging is stable across arrivals.
            var live: std.AutoArrayHashMapUnmanaged(u32, Event) = .empty;
            for (self.events[0..self.event_count]) |event| {
                if (event.version > through or event.folder != folder) continue;
                if (event.removed) {
                    if (self.full_tombstone.load(.acquire) == event.id) try live.put(arena, event.id, event) else _ = live.orderedRemove(event.id);
                } else try live.put(arena, event.id, event);
            }
            for (live.values()) |event| try rows.append(arena, try event.row(arena));
        } else {
            for (self.events[0..self.event_count]) |event| {
                if (event.version <= since or event.version > through or event.folder != folder) continue;
                try rows.append(arena, try event.row(arena));
            }
        }
        if (offset > rows.items.len) return error.InvalidFixtureCursor;
        const end = @min(offset + 1, rows.items.len);
        const page = rows.items[offset..end];
        if (self.hostile_next.swap(false, .acq_rel)) {
            return json(arena, 200, .{ .value = page, .@"@odata.nextLink" = "https://example.invalid/v1.0/steal?token=bad" });
        }
        if (end < rows.items.len) {
            const next = try std.fmt.allocPrint(arena, graph ++ "/mailFolders/{s}/messages/delta?$skiptoken=n{d}-{d}-{d}", .{ folder.id(), since, through, end });
            return json(arena, 200, .{ .value = page, .@"@odata.nextLink" = next });
        }
        const cursor = try std.fmt.allocPrint(arena, graph ++ "/mailFolders/{s}/messages/delta?$deltatoken=d{d}", .{ folder.id(), through });
        return json(arena, 200, .{ .value = page, .@"@odata.deltaLink" = cursor });
    }
};

fn parseId(raw: []const u8) !u32 {
    if (!mem.startsWith(u8, raw, "m")) return error.InvalidFixtureMessage;
    return std.fmt.parseInt(u32, raw[1..], 10);
}

fn decodeMime(arena: Allocator, encoded: []const u8) ![]const u8 {
    const decoder = std.base64.standard.Decoder;
    const raw = try arena.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(raw, encoded);
    return raw;
}

fn json(arena: Allocator, status: u16, value: anytype) !Reply {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(arena, value, .{ .emit_null_optional_fields = false }) };
}

pub fn fixtureBody(comptime number: comptime_int) []const u8 {
    const digit = std.fmt.comptimePrint("{d}", .{number});
    return "From: sender@example.invalid\r\nTo: fixture@example.invalid\r\n" ++
        "Message-ID: <native-graph-" ++ digit ++ "@example.invalid>\r\nSubject: Native Graph " ++ digit ++
        "\r\nDate: Tue, 29 Dec 2026 10:00:00 +0000\r\n\r\nNative Graph body " ++ digit ++ "\r\n";
}
