//! Gmail label collections and mailbox-wide history backed by storage-v1.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const google = @import("google_http.zig");
const remote = @import("remote_http.zig");
const transport = @import("gmail_http.zig");
const imap = @import("imap.zig");
const queue = @import("queue.zig");
const placements = @import("placements.zig");
const submit = @import("submit.zig");
const smtp = @import("smtp.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Client = transport.Client;
const Db = himalaya.db.Db;

pub const source = "gmail";
pub const Options = transport.Options;
pub const Report = imap.Report;
pub const enabled = transport.configured;

const Label = struct {
    id: []const u8,
    collection: local.Collection,
};

const LabelRow = struct { id: []const u8, name: []const u8, type: ?[]const u8 = null };
const MessageRef = struct { id: []const u8 };
const MessagePage = struct { messages: []const MessageRef = &.{}, nextPageToken: ?[]const u8 = null };
const Profile = struct { historyId: []const u8 };
const Message = struct {
    id: []const u8,
    labelIds: []const []const u8 = &.{},
    raw: ?[]const u8 = null,
    payload: ?struct { headers: []const struct { name: []const u8, value: []const u8 } = &.{} } = null,

    fn has(self: Message, id: []const u8) bool {
        return himalaya.mail.hasFlag(self.labelIds, id);
    }

    fn belongs(self: Message, label: []const u8) bool {
        return self.has(label) and (spamTrash(label) or !(self.has("SPAM") or self.has("TRASH")));
    }

    fn flags(self: Message, arena: Allocator) ![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        if (!self.has("UNREAD")) try result.append(arena, "\\Seen");
        if (self.has("STARRED")) try result.append(arena, "\\Flagged");
        if (self.has("IMPORTANT")) try result.append(arena, "$Important");
        return result.toOwnedSlice(arena);
    }

    fn dateHeader(self: Message) []const u8 {
        if (self.payload) |payload| for (payload.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Date")) return header.value;
        };
        return "";
    }
};

const HistoryChange = struct { message: MessageRef };
const HistoryRecord = struct {
    messages: []const MessageRef = &.{},
    messagesAdded: []const HistoryChange = &.{},
    messagesDeleted: []const HistoryChange = &.{},
    labelsAdded: []const HistoryChange = &.{},
    labelsRemoved: []const HistoryChange = &.{},
};
const HistoryPage = struct { history: []const HistoryRecord = &.{}, historyId: []const u8, nextPageToken: ?[]const u8 = null };
const History = struct { ids: []const []const u8, checkpoint: []const u8 };

fn spamTrash(label: []const u8) bool {
    return mem.eql(u8, label, "SPAM") or mem.eql(u8, label, "TRASH");
}

fn role(id: []const u8) ?[]const u8 {
    for ([_]struct { id: []const u8, name: []const u8 }{
        .{ .id = "INBOX", .name = "inbox" },
        .{ .id = "SENT", .name = "sent" },
        .{ .id = "DRAFT", .name = "drafts" },
        .{ .id = "SPAM", .name = "junk" },
        .{ .id = "TRASH", .name = "trash" },
    }) |entry| if (mem.eql(u8, id, entry.id)) return entry.name;
    return null;
}

fn validateId(id: []const u8) !void {
    if (id.len == 0 or id[0] == 1 or mem.findAny(u8, id, "\x00\r\n") != null) return error.InvalidGmailIdentifier;
}

fn validHistory(id: []const u8) bool {
    if (id.len == 0 or id.len > 20) return false;
    for (id) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn listLabels(client: *Client, arena: Allocator) ![]const Label {
    const response = try client.get(arena, try client.url(arena, "/labels", .{}), 1);
    try response.expect(200);
    const page = try response.json(struct { labels: []const LabelRow }, arena);
    var result: std.ArrayList(Label) = .empty;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (page.labels) |row| {
        const special = role(row.id);
        if (special == null and !mem.eql(u8, row.type orelse "", "user")) continue;
        try validateId(row.id);
        try validateId(row.name);
        // Neverest's collection ids are Gmail label names, while API calls
        // use their immutable label ids. Do not change existing store keys.
        if ((try ids.getOrPut(arena, row.id)).found_existing or (try names.getOrPut(arena, row.name)).found_existing) return error.GmailLabelIdentityCollision;
        try result.append(arena, .{ .id = row.id, .collection = .{ .source = source, .remote_id = row.name, .name = row.name, .role = special } });
    }
    return result.toOwnedSlice(arena);
}

fn declare(owner: local.Owner, arena: Allocator, labels: []const Label) !void {
    const collections = try arena.alloc(local.Collection, labels.len);
    for (labels, collections) |label, *collection| collection.* = label.collection;
    try owner.declare(arena, collections);
    try declareCapabilities(owner, arena);
}

fn declareCapabilities(owner: local.Owner, arena: Allocator) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    const source_id = try store.sourceId(arena, source);
    const rules = store.policy.rules(source);
    const capabilities = [_]struct { name: []const u8, support: []const u8 }{
        .{ .name = "mail.message.add", .support = if (rules.create) "full" else "none" },
        .{ .name = "mail.message.copy", .support = if (rules.create) "full" else "none" },
        .{ .name = "mail.message.move", .support = if (rules.create and rules.delete) "partial" else "none" },
        .{ .name = "mail.message.remove", .support = if (rules.delete) "partial" else "none" },
        .{ .name = "mail.message.update", .support = "none" },
        .{ .name = "mail.flags.seen", .support = if (rules.flags) "full" else "none" },
        .{ .name = "mail.flags.flagged", .support = if (rules.flags) "full" else "none" },
        .{ .name = "mail.flags.important", .support = if (rules.flags) "full" else "none" },
        .{ .name = "mail.flags.answered", .support = "none" },
        .{ .name = "mail.flags.draft", .support = "none" },
        .{ .name = "mail.flags.junk", .support = "none" },
        .{ .name = "mail.flags.keywords", .support = "none" },
        .{ .name = "mail.submit", .support = "full" },
        .{ .name = "mail.submit.copy", .support = "partial" },
        .{ .name = "collection.create", .support = "none" },
        .{ .name = "collection.rename", .support = "none" },
        .{ .name = "collection.delete", .support = "none" },
    };
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    for (capabilities) |capability| try db.run(
        "INSERT INTO capabilities(account,source,collection,capability,support) VALUES(?1,?2,NULL,?3,?4) ON CONFLICT DO UPDATE SET support=excluded.support,detail=NULL WHERE capabilities.support<>excluded.support",
        &.{ .{ .text = store.account }, .{ .text = source_id }, .{ .text = capability.name }, .{ .text = capability.support } },
    );
    try db.exec("COMMIT;");
}

pub fn probe(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options, owner: ?local.Owner) !usize {
    var client = try Client.init(gpa, arena, io, config, name, options);
    defer client.deinit();
    const policy = try local.source_policy.Policy.parse(config, arena, name);
    const labels = try policy.filter(arena, try listLabels(&client, arena));
    if (owner) |held| try declare(held, arena, labels);
    return labels.len;
}

fn profile(client: *Client, arena: Allocator) ![]const u8 {
    const response = try client.get(arena, try client.url(arena, "/profile", .{}), 1);
    try response.expect(200);
    const result = try response.json(Profile, arena);
    if (!validHistory(result.historyId)) return error.InvalidGmailHistory;
    return result.historyId;
}

fn rememberId(arena: Allocator, ids: *std.StringArrayHashMapUnmanaged(void), id: []const u8) !void {
    try validateId(id);
    const entry = try ids.getOrPut(arena, id);
    if (!entry.found_existing) entry.key_ptr.* = try arena.dupe(u8, id);
}

fn nextToken(arena: Allocator, tokens: *std.StringHashMapUnmanaged(void), token: []const u8) ![]const u8 {
    if (token.len == 0 or token.len > 32 * 1024) return error.InvalidGmailPageToken;
    const entry = try tokens.getOrPut(arena, token);
    if (entry.found_existing) return error.GmailPagingLoop;
    entry.key_ptr.* = try arena.dupe(u8, token);
    return entry.key_ptr.*;
}

fn listIds(gpa: Allocator, arena: Allocator, client: *Client, label: Label) ![]const []const u8 {
    var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    var tokens: std.StringHashMapUnmanaged(void) = .empty;
    var token: ?[]const u8 = null;
    while (true) {
        try Io.checkCancel(client.transport.http_client.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const initial = try client.url(a, "/messages?labelIds={s}&maxResults=500&includeSpamTrash={s}", .{ try google.value(a, label.id), if (spamTrash(label.id)) "true" else "false" });
        const address = if (token) |next| try std.fmt.allocPrint(a, "{s}&pageToken={s}", .{ initial, try google.value(a, next) }) else initial;
        const response = try client.get(a, address, 5);
        try response.expect(200);
        const page = try response.json(MessagePage, a);
        for (page.messages) |entry| try rememberId(arena, &ids, entry.id);
        token = if (page.nextPageToken) |next| try nextToken(arena, &tokens, next) else break;
    }
    return ids.keys();
}

/// The history belongs to the mailbox, so labels sharing a checkpoint can
/// use the same result. Resolve affected ids to their current memberships
/// instead of replaying stale label changes over a newer state.
fn history(gpa: Allocator, arena: Allocator, client: *Client, start: []const u8) !?History {
    if (!validHistory(start)) return null;
    var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    var tokens: std.StringHashMapUnmanaged(void) = .empty;
    var token: ?[]const u8 = null;
    while (true) {
        try Io.checkCancel(client.transport.http_client.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const initial = try client.url(a, "/history?startHistoryId={s}&maxResults=500", .{start});
        const address = if (token) |next| try std.fmt.allocPrint(a, "{s}&pageToken={s}", .{ initial, try google.value(a, next) }) else initial;
        const response = try client.get(a, address, 2);
        if (response.status == 404 or response.status == 410) return null;
        try response.expect(200);
        const page = try response.json(HistoryPage, a);
        if (!validHistory(page.historyId)) return error.InvalidGmailHistory;
        for (page.history) |record| {
            for (record.messages) |entry| try rememberId(arena, &ids, entry.id);
            for ([_][]const HistoryChange{ record.messagesAdded, record.messagesDeleted, record.labelsAdded, record.labelsRemoved }) |changes| {
                for (changes) |entry| try rememberId(arena, &ids, entry.message.id);
            }
        }
        token = if (page.nextPageToken) |next| try nextToken(arena, &tokens, next) else return .{ .ids = ids.keys(), .checkpoint = try arena.dupe(u8, page.historyId) };
    }
}

const MessageFormat = enum { minimal, metadata, raw };

fn readMessage(client: *Client, arena: Allocator, id: []const u8, raw: bool) !?Message {
    return readMessageFormat(client, arena, id, if (raw) .raw else .minimal);
}

fn readMessageFormat(client: *Client, arena: Allocator, id: []const u8, format: MessageFormat) !?Message {
    const address = try client.url(arena, "/messages/{s}?format={s}{s}", .{ try remote.segment(arena, id), @tagName(format), if (format == .metadata) "&metadataHeaders=Date" else "" });
    const response = try client.request(arena, .GET, address, null, if (format == .raw) transport.max_raw_json_bytes else remote.max_json_bytes, 5, null);
    if (response.status == 404 or response.status == 410) return null;
    try response.expect(200);
    const message = try response.json(Message, arena);
    if (!mem.eql(u8, id, message.id)) return error.InvalidGmailMessage;
    if (format == .raw and message.raw == null) return error.MissingGmailMessageBody;
    return message;
}

fn peerBody(owner: local.Owner, arena: Allocator, handle: []const u8) !?[]const u8 {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare("SELECT DISTINCT o.hash FROM bindings b JOIN objects o ON o.id=b.base_object WHERE b.source=?1 AND b.handle=?2 AND b.base_present=1 AND b.conflicted=0 LIMIT 2", &.{ .{ .text = try store.sourceId(arena, source) }, .{ .text = handle } });
    defer query.close();
    if (!try query.next()) return null;
    const hash = try query.text(arena, 0);
    if (try query.next()) return error.GmailMessageIdentityCollision;
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    return producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject => null,
        else => return err,
    };
}

/// Every Gmail label is a separate local placement of the same remote id.
/// Reconcile its global flags for all already-bound, included collections.
/// Pending edits remain relative to their individual known remote base.
fn refreshKnownFlags(owner: local.Owner, arena: Allocator, message: Message) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    const source_id = try store.sourceId(arena, source);
    const incoming = try local.Flags.encode(arena, try message.flags(arena));
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const query = try db.prepare("SELECT i.id,i.flags_known,i.marks,i.keywords,b.base_flags_known,b.base_marks,b.base_keywords,b.collection FROM items i JOIN bindings b ON b.item=i.id WHERE b.source=?1 AND b.handle=?2 AND b.base_present=1 AND i.deleted=0", &.{ .{ .text = source_id }, .{ .text = message.id } });
    defer query.close();
    while (try query.next()) {
        const id = query.int(0);
        if (!try store.permitsStored(arena, db, try query.text(arena, 7), .read)) continue;
        const held: local.Flags = .{ .marks = query.int(2), .keywords = try query.text(arena, 3) };
        const base_flags: local.Flags = .{ .marks = query.int(5), .keywords = try query.text(arena, 6) };
        const merged = if (query.int(1) == 0) incoming else if (query.int(4) == 0) held else try local.Flags.merge(arena, base_flags, held, incoming);
        try db.run("UPDATE items SET flags_known=1,marks=?1,keywords=?2 WHERE id=?3 AND (flags_known=0 OR marks<>?1 OR keywords<>?2)", &.{ .{ .integer = merged.marks }, .{ .text = merged.keywords }, .{ .integer = id } });
        try db.run("UPDATE bindings SET base_flags_known=1,base_marks=?1,base_keywords=?2 WHERE item=?3 AND source=?4 AND (base_flags_known=0 OR base_marks<>?1 OR base_keywords<>?2)", &.{ .{ .integer = incoming.marks }, .{ .text = incoming.keywords }, .{ .integer = id }, .{ .text = source_id } });
    }
    try db.exec("COMMIT;");
}

const Plan = struct {
    label: Label,
    checkpoint: []const u8,
    full: bool,
    handles: std.ArrayList([]const u8) = .empty,
    removed: std.ArrayList([]const u8) = .empty,
};

fn pullListed(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, labels: []const Label) !Report {
    try declare(owner, arena, labels);
    const plans = try arena.alloc(Plan, labels.len);
    const scope = owner.store.scope;
    var histories: std.StringHashMapUnmanaged(?History) = .empty;
    var touched: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    var starting_history: ?[]const u8 = null;
    for (labels, plans, 0..) |label, *plan, index| {
        const delta: ?History = if (try owner.sourceCheckpoint(arena, label.collection)) |cursor| blk: {
            const cached = try histories.getOrPut(arena, cursor);
            if (!cached.found_existing) cached.value_ptr.* = try history(gpa, arena, client, cursor);
            break :blk cached.value_ptr.*;
        } else null;
        const ids = if (delta) |changed| changed.ids else blk: {
            if (starting_history == null) starting_history = try profile(client, arena);
            break :blk try listIds(gpa, arena, client, label);
        };
        plan.* = .{ .label = label, .checkpoint = if (delta) |changed| changed.checkpoint else starting_history.?, .full = delta == null and !owner.store.policy.rules(source).capped };
        for (ids) |id| {
            const entry = try touched.getOrPut(arena, id);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(arena, index);
        }
    }

    // Fetch the current message once for all participating labels. All
    // histories have been read first, so an earlier observation cannot
    // hide a change behind a later label's checkpoint.
    var report: Report = .{};
    var iterator = touched.iterator();
    while (iterator.next()) |entry| {
        try Io.checkCancel(owner.store.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const id = entry.key_ptr.*;
        var in_scope = true;
        var date_known = scope.since == null;
        if (!date_known) for (entry.value_ptr.items) |index| {
            const state = try owner.mailState(a, plans[index].label.collection, id);
            if (state.hydrated) {
                date_known = true;
                in_scope = scope.contains(state.date);
                break;
            }
        };
        var message = try readMessageFormat(client, a, id, if (date_known) .minimal else .metadata);
        if (!date_known) if (message) |observed| {
            in_scope = try scope.containsHeader(a, observed.dateHeader());
        };
        var body: ?[]const u8 = null;
        if (in_scope) if (message) |observed| {
            for (entry.value_ptr.items) |index| {
                const label = plans[index].label;
                if (!observed.belongs(label.id) or try owner.hasBody(a, label.collection, id)) continue;
                body = try peerBody(owner, a, id);
                if (body == null) {
                    message = try readMessage(client, a, id, true);
                    if (message) |hydrated| body = try transport.decodeRaw(a, hydrated.raw.?);
                }
                if (body) |raw| in_scope = try scope.containsBody(a, raw);
                break;
            }
        };
        if (message == null) report.vanished += 1;
        for (entry.value_ptr.items) |index| {
            const plan = &plans[index];
            const present = if (message) |observed| observed.belongs(plan.label.id) else false;
            if (present and in_scope) {
                const known = try owner.hasBody(a, plan.label.collection, id);
                const added = try owner.importMail(a, plan.label.collection, .{ .handle = id, .flags = try message.?.flags(a), .body = if (known) null else body orelse return error.MissingGmailMessageBody });
                if (added) report.received += 1 else report.updated += 1;
            }
            if (present == plan.full) try plan.handles.append(arena, id);
            if (plan.full and !present) try plan.removed.append(arena, id);
        }
        if (in_scope) if (message) |observed| try refreshKnownFlags(owner, a, observed);
    }
    for (plans) |plan| report.removed += if (plan.full) try owner.completeFullDelta(arena, plan.label.collection, plan.handles.items, plan.removed.items, plan.checkpoint) else try owner.completeDelta(arena, plan.label.collection, plan.handles.items, false, plan.checkpoint);
    return report;
}

fn pull(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options, inbox_only: bool) !Report {
    if (!enabled(config, arena, name)) return error.GmailNotConfigured;
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return pullOwned(gpa, arena, owner, config, name, options, inbox_only);
}

pub fn pullOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: Options, inbox_only: bool) !Report {
    if (!enabled(config, arena, name)) return error.GmailNotConfigured;
    var client = try Client.init(gpa, arena, owner.store.io, config, name, options);
    defer client.deinit();
    const labels = try owner.store.policy.filter(arena, try listLabels(&client, arena));
    if (!inbox_only) return pullListed(gpa, arena, owner, &client, labels);
    for (labels) |label| if (mem.eql(u8, label.id, "INBOX")) return pullListed(gpa, arena, owner, &client, &.{label});
    return .{};
}

pub fn pullInbox(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !Report {
    return pull(gpa, arena, io, config, name, options, true);
}

pub fn pullAll(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !Report {
    return pull(gpa, arena, io, config, name, options, false);
}

const PushReport = imap.PushReport;

const LabelPatch = struct {
    addLabelIds: []const []const u8 = &.{},
    removeLabelIds: []const []const u8 = &.{},
};

fn jsonPayload(arena: Allocator, value: anytype) !remote.Payload {
    return .{ .bytes = try std.json.Stringify.valueAlloc(arena, value, .{}), .content_type = "application/json" };
}

fn modify(client: *Client, arena: Allocator, id: []const u8, patch: LabelPatch) !remote.Response {
    const address = try client.url(arena, "/messages/{s}/modify", .{try remote.segment(arena, id)});
    return client.request(arena, .POST, address, try jsonPayload(arena, patch), remote.max_json_bytes, 5, null);
}

fn fixed(label: []const u8) bool {
    return mem.eql(u8, label, "SENT") or mem.eql(u8, label, "DRAFT");
}

fn labelForCollection(store: local.Store, arena: Allocator, labels: []const Label, id: []const u8) !?Label {
    for (labels) |label| if (mem.eql(u8, id, try store.collectionId(arena, source, label.collection.remote_id))) return label;
    return null;
}

fn rateLimited(arena: Allocator, response: remote.Response) bool {
    if (response.status == 429) return true;
    if (response.status != 403) return false;
    const value = response.json(struct { @"error": struct { errors: []const struct { reason: []const u8 } = &.{}, status: ?[]const u8 = null } }, arena) catch return false;
    if (mem.eql(u8, value.@"error".status orelse "", "RESOURCE_EXHAUSTED")) return true;
    for (value.@"error".errors) |entry| if (himalaya.mail.hasFlag(&.{ "rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded", "dailyLimitExceeded" }, entry.reason)) return true;
    return false;
}

fn permanentRefusal(arena: Allocator, response: remote.Response) bool {
    return response.status >= 400 and response.status < 500 and response.status != 401 and response.status != 408 and !rateLimited(arena, response);
}

fn responseMessage(arena: Allocator, response: remote.Response, expected: ?[]const u8) !Message {
    try response.expect(200);
    const message = try response.json(Message, arena);
    try validateId(message.id);
    if (expected) |id| if (!mem.eql(u8, message.id, id)) return error.InvalidGmailMessage;
    return message;
}

fn refuseStatus(owner: local.Owner, arena: Allocator, label: Label, item: placements.Pending, response: remote.Response) !void {
    if (permanentRefusal(arena, response)) {
        try placements.refuse(owner, arena, label.collection, item, try std.fmt.allocPrint(arena, "Gmail operation rejected (HTTP {d})", .{response.status}));
    } else try response.expect(200);
}

fn flagPatch(arena: Allocator, from: []const []const u8, to: []const []const u8) !LabelPatch {
    var add: std.ArrayList([]const u8) = .empty;
    var remove: std.ArrayList([]const u8) = .empty;
    for ([_]struct { flag: []const u8, label: []const u8, inverted: bool = false }{
        .{ .flag = "\\Seen", .label = "UNREAD", .inverted = true },
        .{ .flag = "\\Flagged", .label = "STARRED" },
        .{ .flag = "$Important", .label = "IMPORTANT" },
    }) |entry| {
        const before = himalaya.mail.hasFlag(from, entry.flag);
        const after = himalaya.mail.hasFlag(to, entry.flag);
        if (before == after) continue;
        if (after != entry.inverted) try add.append(arena, entry.label) else try remove.append(arena, entry.label);
    }
    return .{ .addLabelIds = try add.toOwnedSlice(arena), .removeLabelIds = try remove.toOwnedSlice(arena) };
}

fn supportedFlags(flags: []const []const u8) bool {
    for (flags) |flag| if (!himalaya.mail.hasFlag(&.{ "\\Seen", "\\Flagged", "$Important" }, flag)) return false;
    return true;
}

fn importLabels(arena: Allocator, label: []const u8, flags: []const []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    try result.append(arena, label);
    if (!himalaya.mail.hasFlag(flags, "\\Seen")) try result.append(arena, "UNREAD");
    if (himalaya.mail.hasFlag(flags, "\\Flagged")) try result.append(arena, "STARRED");
    if (himalaya.mail.hasFlag(flags, "$Important")) try result.append(arena, "IMPORTANT");
    return result.toOwnedSlice(arena);
}

const CreateHold = struct {
    owner: local.Owner,
    arena: Allocator,
    label: Label,
    item: placements.Pending,

    fn begin(context: *anyopaque) !void {
        const self: *CreateHold = @ptrCast(@alignCast(context));
        try placements.beginDelivery(self.owner, self.arena, self.label.collection, self.item);
    }
};

fn confirmPlacement(owner: local.Owner, arena: Allocator, label: Label, item: placements.Pending, message: Message, body: ?[]const u8) !bool {
    if (!message.belongs(label.id)) return false;
    {
        const db = try owner.store.open(arena, false);
        defer db.close();
        const query = try db.prepare("SELECT 1 FROM bindings WHERE collection=?1 AND source=?2 AND handle=?3 AND item<>?4", &.{ .{ .text = try owner.store.collectionId(arena, source, label.collection.remote_id) }, .{ .text = try owner.store.sourceId(arena, source) }, .{ .text = message.id }, .{ .integer = item.item } });
        defer query.close();
        if (try query.next()) {
            try placements.refuse(owner, arena, label.collection, item, "Gmail already has this message under the requested label");
            return false;
        }
    }
    const flags = try local.Flags.encode(arena, try message.flags(arena));
    if (body) |actual| {
        try placements.landObserved(owner, arena, label.collection, item, message.id, flags, actual);
    } else try placements.land(owner, arena, label.collection, item, message.id, flags);
    try refreshKnownFlags(owner, arena, message);
    return true;
}

fn ambiguousOrigin(owner: local.Owner, arena: Allocator, label: Label, item: placements.Pending) !bool {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare(
        "SELECT DISTINCT b.handle FROM items i JOIN bindings b ON b.item=i.id " ++
            "WHERE (i.link_id=?1 OR 'dup:'||i.link_id||'#'||char(1)||i.link_id=?1) AND b.source=?2 AND b.collection<>?3 AND b.base_present=1 " ++
            "AND substr(b.handle,1,1)<>char(1) AND (?4 IS NULL OR b.base_object=(SELECT id FROM objects WHERE hash=?4)) LIMIT 2",
        &.{ .{ .text = item.link }, .{ .text = try store.sourceId(arena, source) }, .{ .text = try store.collectionId(arena, source, label.collection.remote_id) }, if (item.hash) |hash| .{ .text = hash } else .null_value },
    );
    defer query.close();
    return try query.next() and try query.next();
}

fn matchingDestination(owner: local.Owner, arena: Allocator, label: Label, item: placements.Pending) !bool {
    const hash = item.hash orelse return false;
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare(
        "SELECT 1 FROM items i JOIN bindings b ON b.item=i.id JOIN objects o ON o.id=b.base_object WHERE b.collection=?1 AND b.source=?2 AND b.base_present=1 AND o.hash=?3 AND " ++
            "'dup:'||i.link_id||'#'||char(1)||i.link_id=?4 AND i.id<>?5 LIMIT 1",
        &.{ .{ .text = try store.collectionId(arena, source, label.collection.remote_id) }, .{ .text = try store.sourceId(arena, source) }, .{ .text = hash }, .{ .text = item.link }, .{ .integer = item.item } },
    );
    defer query.close();
    return query.next();
}

fn createRemote(owner: local.Owner, arena: Allocator, client: *Client, labels: []const Label, label: Label, item: placements.Pending) !bool {
    const store = owner.store;
    const desired = if (item.known) try himalaya.mail.decodeFlags(arena, @intCast(item.flags.marks), item.flags.keywords) else &.{};
    if (!supportedFlags(desired)) {
        try placements.refuse(owner, arena, label.collection, item, "Gmail cannot represent the requested message flags");
        return false;
    }
    if (try placements.graphOrigin(owner, arena, label.collection, item)) |origin| {
        // Exact MIME bytes can still describe two different remote Gmail
        // ids. A label mutation must never choose one of those arbitrarily.
        if (!fixed(label.id) and try ambiguousOrigin(owner, arena, label, item)) {
            try placements.refuse(owner, arena, label.collection, item, "Multiple Gmail message identities match this requested placement");
            return false;
        }
        const from = (try labelForCollection(store, arena, labels, origin.collection)) orelse return false;
        if (origin.deleted and (fixed(label.id) or (fixed(from.id) and !mem.eql(u8, label.id, "TRASH")))) {
            try placements.refuse(owner, arena, label.collection, item, "Gmail cannot move messages to Drafts or Sent, or out of those labels except to Trash");
            return false;
        }
        if (!fixed(label.id)) {
            if (try readMessage(client, arena, origin.handle, false)) |current| {
                if (current.belongs(label.id)) return confirmPlacement(owner, arena, label, item, current, null);
                const changes_visibility = spamTrash(from.id) or spamTrash(label.id) or current.has("SPAM") or current.has("TRASH");
                if (changes_visibility and (!origin.deleted or !store.permits(from.collection, .delete))) {
                    try placements.refuse(owner, arena, label.collection, item, "Gmail spam and trash are mailbox-wide; copying this placement would hide or restore the original message");
                    return false;
                }
                if (changes_visibility and try placements.hasOtherDestination(owner, arena, label.collection, item, origin)) return false;
                var remove: std.ArrayList([]const u8) = .empty;
                if (changes_visibility) {
                    if (current.has("SPAM") and !mem.eql(u8, label.id, "SPAM")) try remove.append(arena, "SPAM");
                    if (current.has("TRASH") and !mem.eql(u8, label.id, "TRASH")) try remove.append(arena, "TRASH");
                    if (!fixed(from.id) and !mem.eql(u8, from.id, label.id) and !himalaya.mail.hasFlag(remove.items, from.id)) try remove.append(arena, from.id);
                }
                const response = try modify(client, arena, origin.handle, .{ .addLabelIds = &.{label.id}, .removeLabelIds = remove.items });
                if (response.status != 200) {
                    if (response.status == 404) return false;
                    try refuseStatus(owner, arena, label, item, response);
                    return false;
                }
                const changed = try responseMessage(arena, response, origin.handle);
                return confirmPlacement(owner, arena, label, item, changed, null);
            }
        }
    }

    if (try matchingDestination(owner, arena, label, item)) {
        // A server-side move may have landed in an already-bound target
        // between queue application and pull. Importing a new message is
        // unsafe once the original remote id can no longer be confirmed.
        try placements.refuse(owner, arena, label.collection, item, "Matching Gmail content already exists in the destination; the intended remote identity is uncertain");
        return false;
    }

    // Import is non-idempotent. Reserve the delivery before sending bytes;
    // a later listing can bind an accepted message whose reply was lost.
    if (!store.scope.contains(item.date)) return false;
    const hash = item.hash orelse return false;
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    const raw = producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject => return false,
        else => return err,
    };
    const payload = try jsonPayload(arena, .{ .raw = try transport.encodeRaw(arena, raw), .labelIds = try importLabels(arena, label.id, desired) });
    const address = try client.url(arena, "/messages/import?internalDateSource=dateHeader&neverMarkSpam=true", .{});
    var hold: CreateHold = .{ .owner = owner, .arena = arena, .label = label, .item = item };
    var handover: remote.Handover = .{ .context = &hold, .mark = CreateHold.begin };
    const response = client.request(arena, .POST, address, payload, remote.max_json_bytes, 25, &handover) catch |err| {
        if (handover.mark_error) |failure| return failure;
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        return false;
    };
    if (response.status != 200) {
        if (response.status == 401 or rateLimited(arena, response)) try placements.rejectDelivery(owner, arena, label.collection, item) else if (permanentRefusal(arena, response)) try refuseStatus(owner, arena, label, item, response);
        return false;
    }
    const accepted = try responseMessage(arena, response, null);
    const observed = (try readMessage(client, arena, accepted.id, true)) orelse return false;
    const downloaded = try transport.decodeRaw(arena, observed.raw.?);
    return confirmPlacement(owner, arena, label, item, observed, downloaded);
}

fn pushFlags(owner: local.Owner, arena: Allocator, client: *Client, label: Label, item: placements.Pending) !bool {
    const current = (try readMessage(client, arena, item.handle, false)) orelse {
        try placements.removed(owner, arena, label.collection, item);
        return false;
    };
    if (!current.belongs(label.id)) {
        try placements.removed(owner, arena, label.collection, item);
        return false;
    }
    const actual = try current.flags(arena);
    const incoming = try local.Flags.encode(arena, actual);
    const wanted = if (item.base_known) try local.Flags.merge(arena, item.base_flags, item.flags, incoming) else item.flags;
    const desired = try himalaya.mail.decodeFlags(arena, @intCast(wanted.marks), wanted.keywords);
    if (!supportedFlags(desired)) {
        try placements.refuse(owner, arena, label.collection, item, "Gmail cannot represent the requested message flags");
        return false;
    }
    const patch = try flagPatch(arena, actual, desired);
    if (patch.addLabelIds.len == 0 and patch.removeLabelIds.len == 0) {
        try refreshKnownFlags(owner, arena, current);
        return false;
    }
    const response = try modify(client, arena, current.id, patch);
    if (response.status != 200) {
        if (response.status == 404) try placements.removed(owner, arena, label.collection, item) else try refuseStatus(owner, arena, label, item, response);
        return false;
    }
    const observed = try responseMessage(arena, response, current.id);
    try refreshKnownFlags(owner, arena, observed);
    return true;
}

fn deleteRemote(owner: local.Owner, arena: Allocator, client: *Client, label: Label, item: placements.Pending) !bool {
    const current = (try readMessage(client, arena, item.handle, false)) orelse {
        try placements.removed(owner, arena, label.collection, item);
        return true;
    };
    if (!current.belongs(label.id)) {
        // A remote move already satisfied this placement's removal. In
        // particular never permanently delete a message restored from Trash.
        try placements.removed(owner, arena, label.collection, item);
        return true;
    }
    const permanent = mem.eql(u8, label.id, "TRASH");
    const response = if (permanent)
        try client.request(arena, .DELETE, try client.url(arena, "/messages/{s}", .{try remote.segment(arena, item.handle)}), null, remote.max_json_bytes, 10, null)
    else
        try modify(client, arena, item.handle, if (fixed(label.id)) .{ .addLabelIds = &.{"TRASH"} } else .{ .removeLabelIds = &.{label.id} });
    if (response.status == 200 or response.status == 204 or response.status == 404 or response.status == 410) {
        if (response.status == 200 and !permanent) {
            const observed = try responseMessage(arena, response, item.handle);
            if (observed.belongs(label.id)) return false;
            try refreshKnownFlags(owner, arena, observed);
        }
        try placements.removed(owner, arena, label.collection, item);
        return true;
    }
    try refuseStatus(owner, arena, label, item, response);
    return false;
}

fn pushListed(gpa: Allocator, owner: local.Owner, client: *Client, labels: []const Label) !PushReport {
    var report: PushReport = .{};
    // Land new placements before deleting any source. Gmail's label changes
    // are idempotent; only imports require an uncertain-delivery hold.
    for (labels) |label| {
        if (!owner.store.permits(label.collection, .create)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        try placements.stageLacking(owner, arena, label.collection);
        for (try placements.pending(owner, arena, label.collection)) |item| {
            if (item.deleted or item.base_present or item.conflicted or item.refusal != null) continue;
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try createRemote(owner, operation.allocator(), client, labels, label, item)) report.created += 1;
        }
    }
    for (labels) |label| {
        if (!owner.store.permits(label.collection, .flags)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        for (try placements.pending(owner, scratch.allocator(), label.collection)) |item| {
            if (item.deleted or !item.base_present or item.conflicted or item.refusal != null or !item.known) continue;
            if (item.base_known and item.flags.marks == item.base_flags.marks and mem.eql(u8, item.flags.keywords, item.base_flags.keywords)) continue;
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try pushFlags(owner, operation.allocator(), client, label, item)) report.flags += 1;
        }
    }
    for (labels) |label| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        if (owner.store.permits(label.collection, .delete)) for (try placements.pending(owner, arena, label.collection)) |item| {
            if (!item.deleted or item.conflicted or !item.base_present or item.refusal != null) continue;
            if (try placements.hasPendingDestination(owner, arena, label.collection, item)) continue;
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try deleteRemote(owner, operation.allocator(), client, label, item)) report.removed += 1;
        };
        report.pending += (try placements.pending(owner, arena, label.collection)).len;
    }
    return report;
}

// A successful Gmail submission supplies a real message id, so a requested
// additional label can be applied idempotently after an interrupted send.
const accepted_prefix = "unconfirmed: Gmail accepted message ";
const SubmitHold = struct {
    db: Db,
    id: i64,

    fn begin(context: *anyopaque) !void {
        const self: *SubmitHold = @ptrCast(@alignCast(context));
        try submit.beginHandover(self.db, self.id);
    }
};

fn beforeSubmit(db: Db, id: i64, reason: ?[]const u8) !submit.Outcome {
    try submit.failBeforeHandover(db, id, reason);
    return if (reason != null) .parked else .retryable;
}

fn copyLabel(db: Db, arena: Allocator, store: local.Store, labels: []const Label, envelope: submit.Envelope) !?Label {
    const target = (try submit.copyTarget(db, store, envelope.copy, true)) orelse return null;
    const label = (try labelForCollection(store, arena, labels, target)) orelse return error.InvalidCopyCollection;
    if (fixed(label.id)) return error.InvalidCopyCollection;
    return label;
}

fn finishAccepted(db: Db, arena: Allocator, store: local.Store, client: *Client, labels: []const Label, intent: submit.Intent, envelope: submit.Envelope, held: []const u8) !submit.Outcome {
    const id = held[accepted_prefix.len..];
    try validateId(id);
    const copy = copyLabel(db, arena, store, labels, envelope) catch |err| switch (err) {
        error.InvalidCopyCollection => return .unconfirmed,
        else => return err,
    };
    if (copy) |label| {
        const observed = (try readMessage(client, arena, id, false)) orelse return .unconfirmed;
        if (!observed.has(label.id)) {
            const response = modify(client, arena, id, .{ .addLabelIds = &.{label.id} }) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => return .unconfirmed,
            };
            if (response.status != 200) return .unconfirmed;
            const confirmed = try responseMessage(arena, response, id);
            if (!confirmed.has(label.id)) return .unconfirmed;
        }
    }
    try submit.acknowledgeHeld(db, arena, intent, null, held);
    return .sent;
}

fn deliver(db: Db, arena: Allocator, store: local.Store, client: *Client, labels: []const Label, intent: submit.Intent) !submit.Outcome {
    const envelope = (intent.decode(arena) catch |err| switch (err) {
        error.InvalidSubmitPayload => return beforeSubmit(db, intent.id, "Malformed submit payload"),
        else => return err,
    }) orelse return .skipped;
    if (!mem.eql(u8, envelope.source, try store.sourceId(arena, source))) return .skipped;
    _ = copyLabel(db, arena, store, labels, envelope) catch |err| switch (err) {
        error.InvalidCopyCollection => return beforeSubmit(db, intent.id, "Requested Gmail sent-copy label is unavailable"),
        else => return err,
    };
    const hash = intent.hash orelse return beforeSubmit(db, intent.id, "Submit body is missing");
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    const raw = producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject, error.InvalidObjectHash => return beforeSubmit(db, intent.id, "Submit body is missing or corrupt"),
        else => return err,
    };
    if (!try submit.matchesEnvelope(arena, raw, envelope)) return beforeSubmit(db, intent.id, "Gmail MIME envelope disagrees with queued sender or recipients");
    const payload = try jsonPayload(arena, .{ .raw = try transport.encodeRaw(arena, raw) });
    const address = try client.url(arena, "/messages/send", .{});
    var hold: SubmitHold = .{ .db = db, .id = intent.id };
    var handover: remote.Handover = .{ .context = &hold, .mark = SubmitHold.begin };
    const response = client.request(arena, .POST, address, payload, remote.max_json_bytes, 100, &handover) catch |err| {
        if (handover.mark_error) |failure| return failure;
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        if (handover.started) return .unconfirmed;
        return beforeSubmit(db, intent.id, null);
    };
    if (response.status == 200) {
        const accepted = responseMessage(arena, response, null) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .unconfirmed,
        };
        const held = try mem.concat(arena, u8, &.{ accepted_prefix, accepted.id });
        try submit.recordAccepted(db, intent.id, held);
        return finishAccepted(db, arena, store, client, labels, intent, envelope, held);
    }
    if (response.status == 401 or rateLimited(arena, response)) {
        try submit.rejected(db, intent.id, null);
        return .retryable;
    }
    if (permanentRefusal(arena, response)) {
        try submit.rejected(db, intent.id, try std.fmt.allocPrint(arena, "Gmail submit rejected (HTTP {d})", .{response.status}));
        return .parked;
    }
    return .unconfirmed;
}

fn sendIntents(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *Client, labels: []const Label, config: himalaya.config.Config, name: []const u8) !submit.Report {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    var report: submit.Report = .{};
    const Accepted = struct { id: i64, held: []const u8 };
    var accepted: std.ArrayList(Accepted) = .empty;
    {
        const query = try db.prepare("SELECT q.id,q.error FROM queue q JOIN collections c ON c.id=q.collection WHERE c.account=?1 AND q.action='submit' AND substr(q.error,1,length(?2))=?2 ORDER BY q.id", &.{ .{ .text = store.account }, .{ .text = accepted_prefix } });
        defer query.close();
        while (try query.next()) try accepted.append(arena, .{ .id = query.int(0), .held = try query.text(arena, 1) });
    }
    for (accepted.items) |entry| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const intent = (try submit.loadHeld(db, a, store, entry.id, entry.held)) orelse continue;
        const envelope = (try intent.decode(a)) orelse continue;
        if (!mem.eql(u8, envelope.source, try store.sourceId(a, source))) continue;
        report.note(try finishAccepted(db, a, store, client, labels, intent, envelope, entry.held));
    }
    // Neverest's legacy SMTP table overrides Gmail's messages.send channel.
    if (config.raw(arena, name, "smtp.server") != null) {
        const sent = try smtp.drainForSource(gpa, arena, owner, config, name, source);
        report.sent += sent.sent;
        report.parked += sent.parked;
        report.retryable += sent.retryable;
        report.unconfirmed += sent.unconfirmed;
        report.skipped += sent.skipped;
        return report;
    }
    for (try submit.pending(db, arena, store)) |id| {
        try Io.checkCancel(store.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const intent = (try submit.load(db, a, store, id)) orelse continue;
        report.note(try deliver(db, a, store, client, labels, intent));
    }
    return report;
}

pub fn drainIntents(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: Options) !submit.Report {
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return drainIntentsOwned(gpa, arena, owner, config, name, options);
}

pub fn drainIntentsOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: Options) !submit.Report {
    var client = try Client.init(gpa, arena, owner.store.io, config, name, options);
    defer client.deinit();
    const labels = try owner.store.policy.filter(arena, try listLabels(&client, arena));
    try declare(owner, arena, labels);
    return sendIntents(gpa, arena, owner, &client, labels, config, name);
}

pub fn syncOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: Options) !imap.FullReport {
    var client = try Client.init(gpa, arena, owner.store.io, config, name, options);
    defer client.deinit();
    const labels = try owner.store.policy.filter(arena, try listLabels(&client, arena));
    try declare(owner, arena, labels);
    var report: imap.FullReport = .{ .send = try sendIntents(gpa, arena, owner, &client, labels, config, name), .queue = try queue.drain(gpa, arena, owner) };
    report.pull = try pullListed(gpa, arena, owner, &client, labels);
    report.push = try pushListed(gpa, owner, &client, labels);
    // Global Gmail label changes can affect other already-known views.
    // Reconcile the resulting history as part of this explicit sync.
    if (report.push.created != 0 or report.push.flags != 0 or report.push.removed != 0) report.pull.merge(try pullListed(gpa, arena, owner, &client, labels));
    return report;
}

test "Gmail system flags and spam and trash membership match Neverest label semantics" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const message: Message = .{ .id = "id", .labelIds = &.{ "INBOX", "Label_1", "UNREAD", "STARRED", "IMPORTANT" } };
    try std.testing.expect(message.belongs("INBOX") and message.belongs("Label_1"));
    const flags = try message.flags(arena);
    try std.testing.expect(!himalaya.mail.hasFlag(flags, "\\Seen") and himalaya.mail.hasFlag(flags, "\\Flagged") and himalaya.mail.hasFlag(flags, "$Important"));
    const trashed: Message = .{ .id = "id", .labelIds = &.{ "Label_1", "INBOX", "TRASH" } };
    try std.testing.expect(trashed.belongs("TRASH") and !trashed.belongs("INBOX") and !trashed.belongs("Label_1"));
    try std.testing.expect(himalaya.mail.hasFlag(try trashed.flags(arena), "\\Seen"));
}
