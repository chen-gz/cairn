//! Microsoft Graph mail synchronization. Folder identities and delta
//! checkpoints use the pinned Neverest storage conventions.
const std = @import("std");
const himalaya = @import("himalaya");
const transport = @import("graph_http.zig");
const local = @import("store.zig");
const reports = @import("imap.zig");
const queue = @import("queue.zig");
const submit = @import("submit.zig");
const graph_submit = @import("graph_submit.zig");
const placements = @import("placements.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Client = transport.Client;

pub const Options = transport.Options;
pub const Report = reports.Report;
pub const source = graph_submit.source;
pub const FullReport = reports.FullReport;
const PushReport = reports.PushReport;

const well_known = [_]struct { id: []const u8, role: []const u8 }{
    .{ .id = "inbox", .role = "inbox" },
    .{ .id = "sentitems", .role = "sent" },
    .{ .id = "drafts", .role = "drafts" },
    .{ .id = "deleteditems", .role = "trash" },
    .{ .id = "junkemail", .role = "junk" },
    .{ .id = "archive", .role = "archive" },
};

pub fn enabled(config: himalaya.config.Config, arena: Allocator, name: []const u8) bool {
    return config.tableEnabled(arena, name, "msgraph.mail");
}

const Folder = struct {
    id: []const u8,
    collection: local.Collection,
    children: bool,
};

const FolderRow = struct {
    id: []const u8,
    displayName: []const u8,
    childFolderCount: ?usize = null,
};

const FolderPage = struct {
    value: []const FolderRow,
    @"@odata.nextLink": ?[]const u8 = null,
};

fn folderSegment(arena: Allocator, display: []const u8) ![]const u8 {
    if (display.len == 0 or mem.findScalar(u8, display, 0) != null) return error.InvalidGraphFolder;
    var output: std.ArrayList(u8) = .empty;
    for (display) |byte| switch (byte) {
        '%' => try output.appendSlice(arena, "%25"),
        '/' => try output.appendSlice(arena, "%2F"),
        else => try output.append(arena, byte),
    };
    return output.toOwnedSlice(arena);
}

fn createFolder(arena: Allocator, row: FolderRow, parent: ?Folder) !Folder {
    if (row.id.len == 0 or mem.findScalar(u8, row.id, 0) != null) return error.InvalidGraphFolder;
    const segment = try folderSegment(arena, row.displayName);
    const path = if (parent) |folder| try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder.collection.remote_id, segment }) else segment;
    const name = if (parent) |folder| try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder.collection.name, row.displayName }) else try arena.dupe(u8, row.displayName);
    return .{
        .id = try arena.dupe(u8, row.id),
        .children = (row.childFolderCount orelse 0) > 0,
        .collection = .{ .source = source, .remote_id = path, .name = name },
    };
}

fn knownFolder(client: *Client, arena: Allocator, id: []const u8) !?Folder {
    const url = try client.url(arena, "/mailFolders/{s}", .{try transport.segment(arena, id)});
    const response = try client.get(arena, url);
    if (response.status == 404) return null;
    try response.expect(200);
    return try createFolder(arena, try response.json(FolderRow, arena), null);
}

fn listPages(client: *Client, gpa: Allocator, arena: Allocator, folders: *std.ArrayList(Folder), ids: *std.StringHashMapUnmanaged(void), paths: *std.StringHashMapUnmanaged(void), parent: ?Folder) !void {
    const first = if (parent) |folder|
        try client.url(arena, "/mailFolders/{s}/childFolders?$top=100", .{try transport.segment(arena, folder.id)})
    else
        try client.url(arena, "/mailFolders?$top=100", .{});
    var url = first;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        const seen = try followed.getOrPut(arena, url);
        if (seen.found_existing) return error.GraphPagingLoop;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const page_arena = scratch.allocator();
        const response = try client.get(page_arena, url);
        try response.expect(200);
        const page = try response.json(FolderPage, page_arena);
        for (page.value) |row| {
            const folder = try createFolder(arena, row, parent);
            const id = try ids.getOrPut(arena, folder.id);
            const path = try paths.getOrPut(arena, folder.collection.remote_id);
            if (id.found_existing or path.found_existing) return error.GraphFolderIdentityCollision;
            try folders.append(arena, folder);
        }
        const next = page.@"@odata.nextLink" orelse break;
        try transport.sameResource(page_arena, first, next);
        url = try arena.dupe(u8, next);
    }
}

fn listFolders(client: *Client, gpa: Allocator, arena: Allocator) ![]Folder {
    var folders: std.ArrayList(Folder) = .empty;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var paths: std.StringHashMapUnmanaged(void) = .empty;
    try listPages(client, gpa, arena, &folders, &ids, &paths, null);
    var index: usize = 0;
    while (index < folders.items.len) : (index += 1) {
        const folder = folders.items[index];
        if (folder.children) try listPages(client, gpa, arena, &folders, &ids, &paths, folder);
    }
    for (well_known) |known| {
        const found = (try knownFolder(client, arena, known.id)) orelse continue;
        for (folders.items) |*folder| {
            if (!mem.eql(u8, folder.id, found.id)) continue;
            if (folder.collection.role != null) return error.GraphFolderRoleCollision;
            folder.collection.role = known.role;
            break;
        }
    }
    return folders.toOwnedSlice(arena);
}

fn declareFolders(owner: local.Owner, arena: Allocator, folders: []const Folder) !void {
    const collections = try arena.alloc(local.Collection, folders.len);
    for (folders, collections) |folder, *collection| collection.* = folder.collection;
    try owner.declare(arena, collections);
}

pub fn probe(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options, owner: ?local.Owner) !usize {
    var client = try Client.init(gpa, arena, io, config, name, options);
    defer client.deinit();
    const policy = try local.source_policy.Policy.parse(config, arena, name);
    const folders = try policy.filter(arena, try listFolders(&client, gpa, arena));
    if (owner) |held| {
        try declareFolders(held, arena, folders);
        try graph_submit.declareCapabilities(held, arena);
    }
    return folders.len;
}

pub fn pullInbox(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !Report {
    return pull(gpa, arena, io, config, name, options, true);
}

pub fn pullAll(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !Report {
    return pull(gpa, arena, io, config, name, options, false);
}

fn pull(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options, inbox_only: bool) !Report {
    if (!enabled(config, arena, name)) return error.GraphMailNotConfigured;
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return pullOwned(gpa, arena, owner, config, name, options, inbox_only);
}

pub fn pullOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: Options, inbox_only: bool) !Report {
    if (!enabled(config, arena, name)) return error.GraphMailNotConfigured;
    var client = try Client.init(gpa, arena, owner.store.io, config, name, options);
    defer client.deinit();
    if (inbox_only) {
        var folder = (try knownFolder(&client, arena, "inbox")) orelse return error.GraphInboxNotFound;
        folder.collection.role = "inbox";
        if (!owner.store.permits(folder.collection, .read)) return .{};
        try declareFolders(owner, arena, &.{folder});
        return pullFolder(gpa, arena, owner, &client, folder);
    }
    const folders = try owner.store.policy.filter(arena, try listFolders(&client, gpa, arena));
    try declareFolders(owner, arena, folders);
    return pullFolders(gpa, owner, &client, folders);
}

pub fn sync(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !FullReport {
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return syncOwned(gpa, arena, owner, config, name, options);
}

pub fn syncOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: Options) !FullReport {
    if (!enabled(config, arena, name)) return error.GraphMailNotConfigured;
    const io = owner.store.io;
    var client = try Client.init(gpa, arena, io, config, name, options);
    defer client.deinit();
    const folders = try owner.store.policy.filter(arena, try listFolders(&client, gpa, arena));
    try declareFolders(owner, arena, folders);
    try graph_submit.declareCapabilities(owner, arena);
    const sent = try graph_submit.drain(gpa, arena, owner, &client);
    const applied = try queue.drain(gpa, arena, owner);
    const pulled = try pullFolders(gpa, owner, &client, folders);
    const pushed = try pushFolders(gpa, owner, &client, folders);
    return .{ .queue = applied, .send = sent, .pull = pulled, .push = pushed };
}

pub fn drainIntents(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !submit.Report {
    if (!enabled(config, arena, name)) return error.GraphMailNotConfigured;
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return drainIntentsOwned(gpa, arena, owner, config, name, options);
}

pub fn drainIntentsOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: Options) !submit.Report {
    if (!enabled(config, arena, name)) return error.GraphMailNotConfigured;
    var client = try Client.init(gpa, arena, owner.store.io, config, name, options);
    defer client.deinit();
    try graph_submit.declareCapabilities(owner, arena);
    return graph_submit.drain(gpa, arena, owner, &client);
}

fn pullFolders(gpa: Allocator, owner: local.Owner, client: *Client, folders: []const Folder) !Report {
    var report: Report = .{};
    for (folders) |folder| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.merge(try pullFolder(gpa, scratch.allocator(), owner, client, folder));
    }
    return report;
}

const MessageRow = struct {
    id: []const u8,
    isRead: ?bool = null,
    isDraft: ?bool = null,
    flag: ?struct { flagStatus: ?[]const u8 = null } = null,
    @"@removed": ?std.json.Value = null,
};

const MessagePage = struct {
    value: []const MessageRow,
    @"@odata.nextLink": ?[]const u8 = null,
    @"@odata.deltaLink": ?[]const u8 = null,
};

const Change = struct {
    removed: bool,
    seen: ?bool,
    draft: ?bool,
    flagged: ?bool,

    fn fromRow(row: MessageRow) Change {
        return .{
            .removed = row.@"@removed" != null,
            .seen = row.isRead,
            .draft = row.isDraft,
            .flagged = if (row.flag) |flag| if (flag.flagStatus) |status| mem.eql(u8, status, "flagged") else null else null,
        };
    }

    fn flags(self: Change, arena: Allocator) ![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        if (self.seen orelse false) try result.append(arena, "\\Seen");
        if (self.draft orelse false) try result.append(arena, "\\Draft");
        if (self.flagged orelse false) try result.append(arena, "\\Flagged");
        return result.toOwnedSlice(arena);
    }
};

const DeltaRound = struct {
    changes: std.StringArrayHashMapUnmanaged(Change) = .empty,
    checkpoint: []const u8,
    full: bool,
};

const Cursor = struct { url: []const u8, tag: enum { summary, ids } };

fn storedLink(arena: Allocator, first: []const u8, checkpoint: ?[]const u8) !?Cursor {
    const stored = checkpoint orelse return null;
    const tag: @FieldType(Cursor, "tag") = if (mem.startsWith(u8, stored, "ids ")) .ids else .summary;
    const link = if (mem.startsWith(u8, stored, "summary "))
        stored["summary ".len..]
    else if (mem.startsWith(u8, stored, "ids "))
        stored["ids ".len..]
    else
        stored;
    transport.sameResource(arena, first, link) catch |err| switch (err) {
        error.InvalidGraphLink => return null,
        else => return err,
    };
    return .{ .url = link, .tag = tag };
}

fn followDelta(gpa: Allocator, arena: Allocator, client: *Client, first: []const u8, resume_cursor: ?Cursor) !DeltaRound {
    var result: DeltaRound = .{ .checkpoint = "", .full = resume_cursor == null };
    var url = if (resume_cursor) |cursor| cursor.url else first;
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        try Io.checkCancel(client.transport.http_client.io);
        const seen = try followed.getOrPut(arena, url);
        if (seen.found_existing) return error.GraphPagingLoop;

        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const page_arena = scratch.allocator();
        const response = try client.get(page_arena, url);
        try response.expect(200);
        const page = try response.json(MessagePage, page_arena);
        for (page.value) |row| {
            if (row.id.len == 0 or mem.findScalar(u8, row.id, 0) != null or row.id[0] == 1) return error.InvalidGraphMessage;
            const entry = try result.changes.getOrPut(arena, row.id);
            if (!entry.found_existing) entry.key_ptr.* = try arena.dupe(u8, row.id);
            entry.value_ptr.* = Change.fromRow(row);
        }
        if (page.@"@odata.nextLink") |next| {
            if (page.@"@odata.deltaLink" != null) return error.InvalidGraphDelta;
            try transport.sameResource(page_arena, first, next);
            url = try arena.dupe(u8, next);
        } else {
            const delta = page.@"@odata.deltaLink" orelse return error.InvalidGraphDelta;
            try transport.sameResource(page_arena, first, delta);
            // Keep the selection's upstream tag. A fresh native round
            // requests only ids, dates and flags; upstream can rehydrate
            // the missing summaries if it later resumes this cursor.
            const tag = if (resume_cursor) |cursor| cursor.tag else .ids;
            result.checkpoint = try std.fmt.allocPrint(arena, "{s} {s}", .{ @tagName(tag), delta });
            return result;
        }
    }
}

fn pullFolder(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, folder: Folder) !Report {
    const first = try client.url(arena, "/mailFolders/{s}/messages/delta?$select=id,sentDateTime,isRead,isDraft,flag", .{try transport.segment(arena, folder.id)});
    const cursor = try storedLink(arena, first, try owner.sourceCheckpoint(arena, folder.collection));
    const delta = followDelta(gpa, arena, client, first, cursor) catch |err| switch (err) {
        error.GraphCursorExpired => if (cursor != null) try followDelta(gpa, arena, client, first, null) else return err,
        else => return err,
    };

    var report: Report = .{};
    var handles: std.ArrayList([]const u8) = .empty;
    var explicit: std.ArrayList([]const u8) = .empty;
    const full = delta.full and !owner.store.policy.rules(folder.collection.source).capped;
    for (delta.changes.keys(), delta.changes.values()) |id, change| {
        if (change.removed) {
            if (full) try explicit.append(arena, id) else try handles.append(arena, id);
            continue;
        }
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const imported = try importChange(a, owner, client, folder, id, change, owner.store.scope);
        switch (imported) {
            .received => report.received += 1,
            .updated => report.updated += 1,
            .skipped => {},
            .vanished => report.vanished += 1,
        }
        // The full delta enumerates the whole folder. Keep a live handle
        // even when its Date excluded hydration, so absence is meaningful.
        if ((imported != .vanished) == full) try handles.append(arena, id);
        if (full and imported == .vanished) try explicit.append(arena, id);
    }
    report.removed = if (full) try owner.completeFullDelta(arena, folder.collection, handles.items, explicit.items, delta.checkpoint) else try owner.completeDelta(arena, folder.collection, handles.items, false, delta.checkpoint);
    return report;
}

fn readMessage(client: *Client, arena: Allocator, id: []const u8) !?MessageRow {
    const url = try client.url(arena, "/messages/{s}?$select=id,isRead,isDraft,flag", .{try transport.segment(arena, id)});
    const response = try client.get(arena, url);
    if (response.status == 404) return null;
    try response.expect(200);
    return try response.json(MessageRow, arena);
}

fn readMime(client: *Client, arena: Allocator, id: []const u8) !?[]const u8 {
    const url = try client.url(arena, "/messages/{s}/$value", .{try transport.segment(arena, id)});
    const response = try client.request(arena, .GET, url, null, himalaya.mail.max_message_bytes);
    if (response.status == 404) return null;
    try response.expect(200);
    return response.body;
}

const ImportResult = enum { received, updated, skipped, vanished };
const DateProbe = union(enum) { missing, unavailable, header: []const u8 };

fn readDateHeader(client: *Client, arena: Allocator, id: []const u8) !DateProbe {
    const url = try client.url(arena, "/messages/{s}?$select=id,internetMessageHeaders", .{try transport.segment(arena, id)});
    const response = try client.get(arena, url);
    if (response.status == 404 or response.status == 410) return .missing;
    // Some Graph deployments omit or reject the optional header property.
    // MIME remains the authoritative fallback for the mail's Date.
    if (response.status == 400 or response.status == 403 or response.status == 501) return .unavailable;
    try response.expect(200);
    const value = try response.json(struct {
        id: []const u8,
        internetMessageHeaders: ?[]const struct { name: []const u8, value: []const u8 } = null,
    }, arena);
    if (!mem.eql(u8, id, value.id)) return error.InvalidGraphMessage;
    const headers = value.internetMessageHeaders orelse return .unavailable;
    for (headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "Date")) return .{ .header = header.value };
    return .{ .header = "" };
}

fn importChange(arena: Allocator, owner: local.Owner, client: *Client, folder: Folder, id: []const u8, change: Change, scope: local.mail_scope.Scope) !ImportResult {
    var observed = change;
    // An older scoped cursor or partial delta can omit selected fields.
    if (change.seen == null or change.draft == null or change.flagged == null) {
        const message = (try readMessage(client, arena, id)) orelse return .vanished;
        if (!mem.eql(u8, message.id, id)) return error.InvalidGraphMessage;
        observed = Change.fromRow(message);
    }
    const draft = observed.draft orelse false;
    const known = if (scope.since == null) try owner.hasBody(arena, folder.collection, id) else blk: {
        const held = try owner.mailState(arena, folder.collection, id);
        if (held.hydrated and !draft) {
            if (!scope.contains(held.date)) return .skipped;
        } else switch (try readDateHeader(client, arena, id)) {
            .missing => return .vanished,
            .unavailable => {},
            .header => |date| if (!try scope.containsHeader(arena, date)) return .skipped,
        }
        break :blk held.hydrated;
    };
    const body = if (known and !draft) null else (try readMime(client, arena, id)) orelse return .vanished;
    if (body) |raw| if (!try scope.containsBody(arena, raw)) return .skipped;
    const added = try owner.importMail(arena, folder.collection, .{
        .handle = id,
        .flags = try observed.flags(arena),
        .body = body,
        .mutable_body = draft,
    });
    return if (added) .received else .updated;
}

fn pushFolders(gpa: Allocator, owner: local.Owner, client: *Client, folders: []const Folder) !PushReport {
    var report: PushReport = .{};
    for (folders) |folder| {
        if (!owner.store.permits(folder.collection, .create)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        try placements.stageLacking(owner, scratch.allocator(), folder.collection);
    }
    for (folders) |folder| {
        if (!owner.store.permits(folder.collection, .create)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        for (try placements.pending(owner, scratch.allocator(), folder.collection)) |item| {
            if (item.deleted or item.conflicted or item.base_present or item.refusal != null) continue;
            try Io.checkCancel(owner.store.io);
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try createRemote(operation.allocator(), owner, client, folder, item)) report.created += 1;
        }
    }
    for (folders) |folder| {
        if (!owner.store.permits(folder.collection, .flags)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        for (try placements.pending(owner, scratch.allocator(), folder.collection)) |item| {
            if (item.deleted or item.conflicted or !item.base_present or item.refusal != null or !item.known) continue;
            if (item.base_known and item.flags.marks == item.base_flags.marks and mem.eql(u8, item.flags.keywords, item.base_flags.keywords)) continue;
            try Io.checkCancel(owner.store.io);
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try pushFlags(operation.allocator(), owner, client, folder, item)) report.flags += 1;
        }
    }
    for (folders) |folder| {
        if (!owner.store.permits(folder.collection, .delete)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        for (try placements.pending(owner, scratch.allocator(), folder.collection)) |item| {
            if (!item.deleted or item.conflicted or !item.base_present or item.refusal != null) continue;
            if (try placements.hasPendingDestination(owner, scratch.allocator(), folder.collection, item)) continue;
            try Io.checkCancel(owner.store.io);
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try deleteRemote(operation.allocator(), owner, client, folder, item)) report.removed += 1;
        }
    }
    for (folders) |folder| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.pending += (try placements.pending(owner, scratch.allocator(), folder.collection)).len;
    }
    return report;
}

const Creation = struct {
    url: []const u8,
    payload: transport.Payload,
    moved: ?placements.Origin = null,
};

const CreateHold = struct {
    owner: local.Owner,
    arena: Allocator,
    collection: local.Collection,
    item: placements.Pending,

    fn begin(context: *anyopaque) !void {
        const self: *CreateHold = @ptrCast(@alignCast(context));
        try placements.beginDelivery(self.owner, self.arena, self.collection, self.item);
    }
};

fn createRemote(arena: Allocator, owner: local.Owner, client: *Client, folder: Folder, item: placements.Pending) !bool {
    const origin = try placements.graphOrigin(owner, arena, folder.collection, item);
    const creation: Creation = if (origin) |previous| blk: {
        // Use copy for any additionally requested placements. A final
        // relocation uses Graph's move operation, returning its new id.
        const db = try owner.store.open(arena, false);
        defer db.close();
        if (!try owner.store.permitsStored(arena, db, previous.collection, .read)) return false;
        // An old locally applied move may predate the current permissions.
        // Copying remains possible, but never remove its protected origin.
        const moved = previous.deleted and try owner.store.permitsStored(arena, db, previous.collection, .delete) and !try placements.hasOtherDestination(owner, arena, folder.collection, item, previous);
        const url = try client.url(arena, "/messages/{s}/{s}", .{ try transport.segment(arena, previous.handle), if (moved) "move" else "copy" });
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .destinationId = folder.id }, .{});
        break :blk .{ .url = url, .payload = .{ .bytes = payload, .content_type = "application/json" }, .moved = if (moved) previous else null };
    } else blk: {
        if (!owner.store.scope.contains(item.date)) return false;
        const role = folder.collection.role orelse "";
        if (!mem.eql(u8, role, "drafts")) {
            try placements.refuse(owner, arena, folder.collection, item, "Graph can create MIME messages only in Drafts");
            return false;
        }
        const hash = item.hash orelse {
            try placements.refuse(owner, arena, folder.collection, item, "Draft body is unavailable");
            return false;
        };
        const producer: himalaya.Client = .{ .io = owner.store.io, .root = owner.store.root, .account = owner.store.account };
        const raw = producer.readObject(arena, hash) catch |err| switch (err) {
            error.FileNotFound, error.CorruptObject, error.InvalidObjectHash => {
                try placements.refuse(owner, arena, folder.collection, item, "Draft body is missing or corrupt");
                return false;
            },
            else => return err,
        };
        break :blk .{ .url = try client.url(arena, "/messages", .{}), .payload = try transport.mimePayload(arena, raw) };
    };

    var hold: CreateHold = .{ .owner = owner, .arena = arena, .collection = folder.collection, .item = item };
    var handover: transport.Handover = .{ .context = &hold, .mark = CreateHold.begin };
    const response = client.requestMarked(arena, .POST, creation.url, creation.payload, transport.max_json_bytes, &handover) catch |err| {
        if (handover.mark_error) |failure| return failure;
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        // If the body went out, the durable hold survives a missing answer.
        return false;
    };
    if (response.status == 201) {
        const message = response.json(MessageRow, arena) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        if (message.id.len == 0 or mem.findScalar(u8, message.id, 0) != null or message.id[0] == 1) return false;
        const observed = Change.fromRow(message);
        const flags = if (observed.seen != null and observed.draft != null and observed.flagged != null)
            try local.Flags.encode(arena, try observed.flags(arena))
        else
            null;
        try placements.landGraph(owner, arena, folder.collection, item, message.id, flags, creation.moved);
        return true;
    }
    if (response.status == 401 or response.status == 408 or response.status == 429) {
        try placements.rejectDelivery(owner, arena, folder.collection, item);
    } else if (response.status >= 400 and response.status < 500) {
        try placements.refuse(owner, arena, folder.collection, item, try std.fmt.allocPrint(arena, "Graph creation rejected ({d})", .{response.status}));
    }
    return false;
}

const FlagPatch = struct {
    isRead: ?bool = null,
    flag: ?struct { flagStatus: []const u8 } = null,
};

fn pushFlags(arena: Allocator, owner: local.Owner, client: *Client, folder: Folder, item: placements.Pending) !bool {
    const seen = item.flags.marks & 1 != 0;
    const flagged = item.flags.marks & 4 != 0;
    const patch: FlagPatch = .{
        .isRead = if (!item.base_known or seen != (item.base_flags.marks & 1 != 0)) seen else null,
        .flag = if (!item.base_known or flagged != (item.base_flags.marks & 4 != 0))
            .{ .flagStatus = if (flagged) "flagged" else "notFlagged" }
        else
            null,
    };
    if (patch.isRead == null and patch.flag == null) {
        try placements.refuse(owner, arena, folder.collection, item, "Graph changes only read and follow-up flags");
        return false;
    }
    const json = try std.json.Stringify.valueAlloc(arena, patch, .{ .emit_null_optional_fields = false });
    const url = try client.url(arena, "/messages/{s}", .{try transport.segment(arena, item.handle)});
    const response = client.request(arena, .PATCH, url, .{ .bytes = json, .content_type = "application/json" }, transport.max_json_bytes) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return false,
    };
    if (response.status == 404) {
        try placements.removed(owner, arena, folder.collection, item);
        return false;
    }
    if (response.status == 200) {
        const message = try response.json(MessageRow, arena);
        if (!mem.eql(u8, message.id, item.handle)) return error.InvalidGraphMessage;
        if (try importChange(arena, owner, client, folder, item.handle, Change.fromRow(message), .{}) == .vanished) {
            try placements.removed(owner, arena, folder.collection, item);
        }
        return true;
    }
    if (permanent(response.status)) try placements.refuse(owner, arena, folder.collection, item, try std.fmt.allocPrint(arena, "Graph flags rejected ({d})", .{response.status}));
    return false;
}

fn deleteRemote(arena: Allocator, owner: local.Owner, client: *Client, folder: Folder, item: placements.Pending) !bool {
    const url = try client.url(arena, "/messages/{s}", .{try transport.segment(arena, item.handle)});
    const response = client.request(arena, .DELETE, url, null, transport.max_json_bytes) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return false,
    };
    if (response.status == 204 or response.status == 404) {
        try placements.removed(owner, arena, folder.collection, item);
        return true;
    }
    if (permanent(response.status)) try placements.refuse(owner, arena, folder.collection, item, try std.fmt.allocPrint(arena, "Graph removal rejected ({d})", .{response.status}));
    return false;
}

fn permanent(status: u16) bool {
    return status >= 400 and status < 500 and status != 401 and status != 408 and status != 429;
}

test "Graph folder paths preserve upstream percent and slash escapes" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const parent = try createFolder(arena, .{ .id = "top", .displayName = "A/B%20", .childFolderCount = 1 }, null);
    const child = try createFolder(arena, .{ .id = "nested", .displayName = "项目/2026" }, parent);
    try std.testing.expectEqualStrings("A%2FB%2520/项目%2F2026", child.collection.remote_id);
    try std.testing.expectEqualStrings("A/B%20/项目/2026", child.collection.name);
    try std.testing.expectEqualStrings("msgraph-mail", child.collection.source);
}
