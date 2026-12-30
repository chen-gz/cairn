//! Native producer for pimdir storage-v1. Remote reconciliation is performed by Neverest.
const std = @import("std");
const db_mod = @import("db.zig");
const mail = @import("mail.zig");
const mime = @import("mime.zig");
const Db = db_mod.Db;
const Value = db_mod.Value;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const private_file: Io.File.Permissions = .fromMode(0o600);
const private_dir: Io.File.Permissions = .fromMode(0o700);
extern "c" fn fsync(c_int) c_int;

pub const Aliases = struct {
    inbox: ?[]const u8 = null,
    sent: ?[]const u8 = null,
    drafts: ?[]const u8 = null,
    trash: ?[]const u8 = null,
    archive: ?[]const u8 = null,
    junk: ?[]const u8 = null,

    pub fn get(self: Aliases, name: []const u8) ?[]const u8 {
        inline for (comptime std.meta.fieldNames(Aliases)) |field| {
            if (std.ascii.eqlIgnoreCase(name, field)) return @field(self, field);
        }
        return null;
    }
};

pub const Identity = struct {
    store_id: []const u8,
    incarnation: i64,

    fn handle(self: Identity, arena: Allocator, row: i64) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}.{d}.{d}", .{ self.store_id, self.incarnation, row });
    }

    fn resolve(self: Identity, raw: []const u8) !i64 {
        var parts = mem.splitScalar(u8, raw, '.');
        const first = parts.next() orelse return error.InvalidQueueHandle;
        if (parts.next()) |incarnation| {
            const id = parts.next() orelse return error.InvalidQueueHandle;
            if (parts.next() != null) return error.InvalidQueueHandle;
            if (!mem.eql(u8, first, self.store_id) or (std.fmt.parseInt(i64, incarnation, 10) catch return error.InvalidQueueHandle) != self.incarnation) return error.StoreReset;
            return parseId(id);
        }
        return parseId(first);
    }
};

pub fn parseId(raw: []const u8) !i64 {
    if (raw.len == 0) return error.InvalidId;
    for (raw) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidId;
    const n = std.fmt.parseInt(i64, raw, 10) catch return error.InvalidId;
    if (n <= 0) return error.InvalidId;
    return n;
}

pub fn identity(db: Db, arena: Allocator) !Identity {
    const version = try db.prepare("PRAGMA user_version", &.{});
    defer version.close();
    if (!try version.next() or version.int(0) != 1) return error.StoreVersion;
    const stmt = db.prepare("SELECT store_id, incarnation, format, format_version, version, produce_version, hash_algo FROM store_meta WHERE id=1", &.{}) catch return error.StoreVersion;
    defer stmt.close();
    if (!try stmt.next()) return error.StoreVersion;
    const result: Identity = .{ .store_id = try stmt.text(arena, 0), .incarnation = stmt.int(1) };
    if (result.store_id.len != 32 or result.incarnation < 1 or
        !mem.eql(u8, try stmt.text(arena, 2), "pimdir") or
        !mem.eql(u8, try stmt.text(arena, 3), "storage-v1") or
        stmt.int(4) != 1 or stmt.int(5) != 1 or
        !mem.eql(u8, try stmt.text(arena, 6), "blake3")) return error.StoreVersion;
    for (result.store_id) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return error.StoreVersion;
    return result;
}

pub const Staged = struct { id: []const u8, row: i64, handle: []const u8 };
pub const Submitted = struct {
    id: []const u8,
    row: i64,
    handle: []const u8,
    copy: bool,
    copyRow: ?i64 = null,
    copyHandle: ?[]const u8 = null,
};
pub const FlagOp = enum { add, remove, set };
pub const ItemError = struct { id: ?[]const u8, code: []const u8, @"error": []const u8, sources: []const []const u8 = &.{} };
pub const Flagged = struct { id: []const u8, row: ?i64, handle: ?[]const u8, partial: []const []const u8 = &.{} };
pub const FlagResult = struct { items: []const Flagged, errors: []const ItemError };
pub const ChangeResult = struct { count: usize, ids: []const []const u8, action: ?[]const u8 = null, errors: []const ItemError };
pub const QueueRow = struct {
    row: i64,
    handle: []const u8,
    kind: []const u8,
    collection: []const u8,
    linkId: ?[]const u8,
    itemId: ?[]const u8,
    producer: []const u8,
    queuedAt: []const u8,
    attempts: i64,
    unconfirmed: bool,
    @"error": ?[]const u8,
    subject: ?[]const u8,
};
pub const Refusal = struct { collection: []const u8, itemId: []const u8, source: []const u8, reason: []const u8, refusedAt: []const u8 };
pub const QueueList = struct { actions: []const QueueRow, parked: []const QueueRow, errors: []const ItemError, refused: []const Refusal };
pub const Cancelled = struct { row: i64, handle: []const u8, kind: []const u8, unconfirmed: bool };
pub const QueueShow = struct {
    row: i64,
    handle: []const u8,
    kind: ?[]const u8 = null,
    collection: ?[]const u8 = null,
    linkId: ?[]const u8 = null,
    itemId: ?[]const u8 = null,
    producer: ?[]const u8 = null,
    queuedAt: ?[]const u8 = null,
    attempts: ?i64 = null,
    unconfirmed: bool = false,
    @"error": ?[]const u8 = null,
    subject: ?[]const u8 = null,
    state: enum { pending, parked, unconfirmed, applied },
    appliedAt: ?[]const u8 = null,
    refusals: []const Refusal = &.{},
};

const Item = struct { known: bool, flags: []const []const u8 };
const QueuePin = struct { row: i64, handle: []const u8 };

pub const Client = struct {
    io: Io,
    root: []const u8,
    account: []const u8,
    aliases: Aliases = .{},
    save_copy: ?[]const u8 = "sent",
    producer: []const u8 = "himalaya",

    fn checkedPath(self: Client, arena: Allocator) ![]const u8 {
        if (!std.fs.path.isAbsolute(self.root) or self.account.len == 0) return error.InvalidConfig;
        const path = try std.fs.path.join(arena, &.{ self.root, "pimdir.db" });
        try checkPrivate(arena, self.root);
        try checkPrivate(arena, path);
        return path;
    }

    fn openDb(self: Client, arena: Allocator, write: bool) !Db {
        const path = try self.checkedPath(arena);
        const db = try Db.open(self.io, arena, path, write);
        errdefer db.close();
        _ = try identity(db, arena);
        return db;
    }

    pub fn check(self: Client, arena: Allocator) !void {
        const db = try self.openDb(arena, false);
        defer db.close();
        const stmt = try db.prepare("SELECT 1 FROM collections WHERE account=?1 AND kind='message/rfc822' LIMIT 1", &.{.{ .text = self.account }});
        defer stmt.close();
        if (!try stmt.next()) return error.AccountNotFound;
    }

    /// Resolve an exact collection before aliases and roles. Every query is account scoped.
    fn collection(self: Client, db: Db, arena: Allocator, mailbox: []const u8) ![]const u8 {
        const alias = self.aliases.get(mailbox) orelse mailbox;
        const role = try std.ascii.allocLowerString(arena, mailbox);
        const stmt = try db.prepare(
            "SELECT id,CASE WHEN id=?2 THEN 0 WHEN id=?3 THEN 1 WHEN role=?4 THEN 2 WHEN name=?2 THEN 3 ELSE 4 END AS priority FROM collections WHERE account=?1 AND kind='message/rfc822' " ++
                "AND (id=?2 OR name=?2 OR id=?3 OR name=?3 COLLATE NOCASE OR role=?4) " ++
                "ORDER BY priority,id LIMIT 2",
            &.{ .{ .text = self.account }, .{ .text = mailbox }, .{ .text = alias }, .{ .text = role } },
        );
        defer stmt.close();
        if (!try stmt.next()) return error.MailboxNotFound;
        const id = try stmt.text(arena, 0);
        const priority = stmt.int(1);
        if (try stmt.next() and stmt.int(1) == priority) return error.AmbiguousMailbox;
        return id;
    }

    pub fn resolveMailbox(self: Client, arena: Allocator, name: []const u8) ![]const u8 {
        const db = try self.openDb(arena, false);
        defer db.close();
        return self.collection(db, arena, name);
    }

    fn begin(self: Client, db: Db, arena: Allocator) !Identity {
        _ = self;
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        return identity(db, arena);
    }

    fn queue(self: Client, db: Db, arena: Allocator, store_id: Identity, collection_id: []const u8, action: []const u8, payload: []const u8, target: ?[]const u8, object: ?[]const u8) !QueuePin {
        if (object) |name| {
            try db.run("UPDATE objects SET refcount=refcount+1 WHERE hash=?1", &.{.{ .text = name }});
            if (db.changes() != 1) return error.MissingObject;
        }
        try db.run(
            "INSERT INTO queue(created_at,producer,collection,action,payload,target_collection,object) " ++
                "VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),?1,?2,?3,?4,?5,CASE WHEN ?6 IS NULL THEN NULL ELSE (SELECT id FROM objects WHERE hash=?6) END)",
            &.{ .{ .text = self.producer }, .{ .text = collection_id }, .{ .text = action }, .{ .text = payload }, optional(target), optional(object) },
        );
        const row = db.lastRow();
        return .{ .row = row, .handle = try store_id.handle(arena, row) };
    }

    fn readItem(db: Db, arena: Allocator, collection_id: []const u8, seq: i64) !?Item {
        const stmt = try db.prepare(
            "SELECT i.marks,i.keywords,i.flags_known FROM items i WHERE i.collection=?1 AND i.seq=?2 AND i.deleted=0 " ++
                "AND NOT EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id AND b.handle LIKE char(1)||'dup:%') " ++
                "AND NOT EXISTS(SELECT 1 FROM queue q WHERE q.collection=i.collection AND q.error IS NULL AND q.action IN ('move','remove') AND CASE WHEN json_valid(q.payload) THEN json_extract(q.payload,'$.seq') END=i.seq)",
            &.{ .{ .text = collection_id }, .{ .integer = seq } },
        );
        defer stmt.close();
        if (!try stmt.next()) return null;
        const marks: u64 = @intCast(stmt.int(0));
        const keywords = try stmt.text(arena, 1);
        var flags = try mail.decodeFlags(arena, marks, keywords);
        var known = stmt.int(2) != 0;
        const pending = try db.prepare(
            "SELECT payload FROM queue WHERE collection=?1 AND action='set-flags' AND error IS NULL AND CASE WHEN json_valid(payload) THEN json_extract(payload,'$.seq') END=?2 ORDER BY id",
            &.{ .{ .text = collection_id }, .{ .integer = seq } },
        );
        defer pending.close();
        while (try pending.next()) {
            const payload = try std.json.parseFromSliceLeaky(struct { flags: []const []const u8, base: ?[]const []const u8 = null }, arena, try pending.text(arena, 0), .{ .ignore_unknown_fields = true });
            // Apply the row's three-way delta to the current set; a set operation replaces it.
            if (payload.base) |base| {
                var changed: std.ArrayList([]const u8) = .empty;
                for (flags) |name| if (!mail.hasFlag(base, name) or mail.hasFlag(payload.flags, name)) try changed.append(arena, name);
                for (payload.flags) |name| if (!mail.hasFlag(base, name) and !mail.hasFlag(changed.items, name)) try changed.append(arena, name);
                flags = try changed.toOwnedSlice(arena);
            } else {
                flags = payload.flags;
                known = true;
            }
        }
        return .{ .known = known, .flags = try mail.sortRawFlags(arena, flags) };
    }

    pub fn flag(self: Client, arena: Allocator, mailbox: []const u8, ids: []const i64, input: []const []const u8, op: FlagOp) !FlagResult {
        const wanted = try mail.flagsSorted(arena, input);
        const db = try self.openDb(arena, true);
        defer db.close();
        const store_id = try self.begin(db, arena);
        defer db.rollback();
        const col = try self.collection(db, arena, mailbox);
        var items: std.ArrayList(Flagged) = .empty;
        var errors: std.ArrayList(ItemError) = .empty;
        for (ids) |seq| {
            if (seq <= 0) return error.InvalidId;
            const id = try std.fmt.allocPrint(arena, "{d}", .{seq});
            const item = (try readItem(db, arena, col, seq)) orelse {
                try errors.append(arena, missingItem(id));
                continue;
            };
            if (!item.known and op != .set) {
                try errors.append(arena, .{ .id = id, .code = "unknown-flags", .@"error" = "Message flags are unknown; synchronize before changing individual flags" });
                continue;
            }
            var next: std.ArrayList([]const u8) = .empty;
            switch (op) {
                .set => try next.appendSlice(arena, wanted),
                .add => {
                    try next.appendSlice(arena, item.flags);
                    for (wanted) |flag_name| if (!mail.hasFlag(next.items, flag_name)) try next.append(arena, flag_name);
                },
                .remove => for (item.flags) |flag_name| {
                    if (!mail.hasFlag(wanted, flag_name)) try next.append(arena, flag_name);
                },
            }
            const sorted = try mail.sortRawFlags(arena, next.items);
            var partial: std.ArrayList([]const u8) = .empty;
            if (item.known and equalFlags(item.flags, sorted)) {
                try items.append(arena, .{ .id = id, .row = null, .handle = null });
                continue;
            }
            for (item.flags) |old| if (!mail.hasFlag(sorted, old)) try checkCapability(db, arena, col, seq, false, flagCapability(old), &partial, &.{});
            for (sorted) |new| if (!mail.hasFlag(item.flags, new)) try checkCapability(db, arena, col, seq, false, flagCapability(new), &partial, &.{});
            const payload = if (op == .set)
                try std.json.Stringify.valueAlloc(arena, .{ .v = @as(u8, 1), .seq = seq, .flags = sorted }, .{})
            else
                try std.json.Stringify.valueAlloc(arena, .{ .v = @as(u8, 1), .seq = seq, .flags = sorted, .base = item.flags }, .{});
            const staged = try self.queue(db, arena, store_id, col, "set-flags", payload, null, null);
            try items.append(arena, .{ .id = id, .row = staged.row, .handle = staged.handle, .partial = try partial.toOwnedSlice(arena) });
        }
        try db.exec("COMMIT;");
        return .{ .items = try items.toOwnedSlice(arena), .errors = try errors.toOwnedSlice(arena) };
    }

    pub fn refile(self: Client, arena: Allocator, from: []const u8, to: []const u8, ids: []const i64, copy: bool) !ChangeResult {
        return self.changeMessages(arena, from, to, ids, if (copy) "copy" else "move");
    }

    pub fn delete(self: Client, arena: Allocator, mailbox: []const u8, ids: []const i64) !ChangeResult {
        const db = try self.openDb(arena, true);
        defer db.close();
        const store_id = try self.begin(db, arena);
        defer db.rollback();
        const col = try self.collection(db, arena, mailbox);
        // Like Himalaya's delete, file into Trash first; remove permanently if already there.
        const trash = try self.trashCollection(db, arena, col);
        const target: ?[]const u8 = if (mem.eql(u8, trash, col)) null else trash;
        var result = try self.changeInTransaction(db, arena, store_id, col, target, ids, if (target != null) "move" else "remove");
        result.action = if (target != null) "moved-to-trash" else "deleted";
        try db.exec("COMMIT;");
        return result;
    }

    fn trashCollection(self: Client, db: Db, arena: Allocator, col: []const u8) ![]const u8 {
        const configured = self.collection(db, arena, "trash") catch |err| switch (err) {
            error.MailboxNotFound, error.AmbiguousMailbox => null,
            else => return err,
        };
        const origin_sources = try sources(db, arena, col, null, false);
        if (configured) |trash| {
            const target_sources = try sources(db, arena, trash, null, false);
            if (origin_sources.len == 0 or target_sources.len == 0) return trash;
            for (origin_sources) |source| if (mail.hasFlag(target_sources, source)) return trash;
        }
        // An account-wide Trash role can belong to another endpoint. A
        // normal delete must stay on the message's own source; it must not
        // implicitly copy private mail to an unrelated remote account.
        const query = try db.prepare(
            "SELECT DISTINCT c.id FROM collections c JOIN sources target ON target.collection=c.id JOIN sources origin ON origin.source=target.source " ++
                "WHERE origin.collection=?1 AND c.account=?2 AND c.kind='message/rfc822' AND (c.role='trash' OR lower(c.name) IN ('trash','bin','deleted items','deleted messages','[gmail]/trash','[gmail]/bin')) ORDER BY c.id LIMIT 2",
            &.{ .{ .text = col }, .{ .text = self.account } },
        );
        defer query.close();
        if (!try query.next()) return error.MailboxNotFound;
        const trash = try query.text(arena, 0);
        if (try query.next()) return error.AmbiguousMailbox;
        return trash;
    }

    fn changeMessages(self: Client, arena: Allocator, from: []const u8, to: []const u8, ids: []const i64, kind: []const u8) !ChangeResult {
        const db = try self.openDb(arena, true);
        defer db.close();
        const store_id = try self.begin(db, arena);
        defer db.rollback();
        const source = try self.collection(db, arena, from);
        const target = try self.collection(db, arena, to);
        if (!mem.eql(u8, target, to)) {
            const origin_sources = try sources(db, arena, source, null, false);
            const target_sources = try sources(db, arena, target, null, false);
            if (origin_sources.len != 0 and target_sources.len != 0) {
                for (origin_sources) |origin| {
                    if (mail.hasFlag(target_sources, origin)) break;
                } else return error.AmbiguousMailbox;
            }
        }
        const result = try self.changeInTransaction(db, arena, store_id, source, target, ids, kind);
        try db.exec("COMMIT;");
        return result;
    }

    fn changeInTransaction(self: Client, db: Db, arena: Allocator, store_id: Identity, col: []const u8, target: ?[]const u8, ids: []const i64, kind: []const u8) !ChangeResult {
        var errors: std.ArrayList(ItemError) = .empty;
        var changed: std.ArrayList([]const u8) = .empty;
        const cap = try std.fmt.allocPrint(arena, "mail.message.{s}", .{kind});
        for (ids) |seq| {
            if (seq <= 0) return error.InvalidId;
            const item = (try readItem(db, arena, col, seq)) orelse {
                try errors.append(arena, missingItem(try std.fmt.allocPrint(arena, "{d}", .{seq})));
                continue;
            };
            try changed.append(arena, try std.fmt.allocPrint(arena, "{d}", .{seq}));
            if (target) |t| if (mem.eql(u8, col, t) and mem.eql(u8, kind, "move")) continue;
            var partial: std.ArrayList([]const u8) = .empty;
            try checkCapability(db, arena, col, seq, true, cap, &partial, &.{});
            if (mem.eql(u8, kind, "copy")) for (item.flags) |flag_name| try checkCapability(db, arena, col, seq, true, flagCapability(flag_name), &partial, &.{});
            if (target) |t| {
                const holders = try sources(db, arena, col, seq, true);
                try checkCapability(db, arena, t, null, false, "mail.message.add", &partial, holders);
                for (item.flags) |flag_name| try checkCapability(db, arena, t, null, false, flagCapability(flag_name), &partial, holders);
            }
            const payload = if (target) |t|
                try std.json.Stringify.valueAlloc(arena, .{ .v = @as(u8, 1), .seq = seq, .to = t }, .{})
            else
                try std.json.Stringify.valueAlloc(arena, .{ .v = @as(u8, 1), .seq = seq }, .{});
            _ = try self.queue(db, arena, store_id, col, kind, payload, target, null);
        }
        return .{ .count = changed.items.len, .ids = try changed.toOwnedSlice(arena), .errors = try errors.toOwnedSlice(arena) };
    }

    pub fn add(self: Client, arena: Allocator, mailbox: []const u8, input_flags: []const []const u8, body: []const u8) !Staged {
        if (body.len > mail.max_message_bytes) return error.MessageTooLarge;
        const flags = try mail.flagsSorted(arena, input_flags);
        const link = try mail.linkId(arena, body);
        const hash_bytes = mail.hash(body);
        const hash_name = &hash_bytes;
        const lock = try self.lockFile(arena, "objects.lock", .shared, false);
        defer lock.close(self.io);
        const db = try self.openDb(arena, true);
        defer db.close();
        const store_id = try self.begin(db, arena);
        defer db.rollback();
        const col = try self.collection(db, arena, mailbox);
        const pin = try self.stageAdd(db, arena, store_id, col, flags, body, link, hash_name);
        try self.verifyLock(arena, lock, "objects.lock");
        try db.exec("COMMIT;");
        return .{ .id = link orelse try std.fmt.allocPrint(arena, "hash:{s}", .{hash_name}), .row = pin.row, .handle = pin.handle };
    }

    fn stageAdd(self: Client, db: Db, arena: Allocator, store_id: Identity, col: []const u8, flags: []const []const u8, body: []const u8, link: ?[]const u8, hash_name: []const u8) !QueuePin {
        var partial: std.ArrayList([]const u8) = .empty;
        try checkCapability(db, arena, col, null, false, "mail.message.add", &partial, &.{});
        for (flags) |flag_name| try checkCapability(db, arena, col, null, false, flagCapability(flag_name), &partial, &.{});
        if (link) |id| {
            const duplicate = try db.prepare(
                "SELECT 1 FROM items i WHERE i.collection=?1 AND i.link_id=?2 AND i.deleted=0 " ++
                    "AND NOT EXISTS(SELECT 1 FROM queue q WHERE q.collection=i.collection AND q.error IS NULL AND q.action IN ('remove','move') AND CASE WHEN json_valid(q.payload) THEN json_extract(q.payload,'$.seq') END=i.seq) " ++
                    "UNION ALL SELECT 1 FROM queue q WHERE q.collection=?1 AND q.action='add' AND q.error IS NULL AND CASE WHEN json_valid(q.payload) THEN json_extract(q.payload,'$.link_id') END=?2 LIMIT 1",
                &.{ .{ .text = col }, .{ .text = id } },
            );
            defer duplicate.close();
            if (try duplicate.next()) return error.DuplicateMessage;
        }
        try self.stageBody(db, arena, body, hash_name);
        const payload = if (link) |id|
            try std.json.Stringify.valueAlloc(arena, .{ .v = @as(u8, 1), .link_id = id, .flags = flags, .object = hash_name }, .{})
        else
            try std.json.Stringify.valueAlloc(arena, .{ .v = @as(u8, 1), .flags = flags, .object = hash_name }, .{});
        return self.queue(db, arena, store_id, col, "add", payload, null, hash_name);
    }

    pub fn send(self: Client, arena: Allocator, body: []const u8) !Submitted {
        const envelope = try mail.envelope(arena, body);
        const link = try mail.linkId(arena, body);
        const hash_bytes = mail.hash(body);
        const hash_name = &hash_bytes;
        const lock = try self.lockFile(arena, "objects.lock", .shared, false);
        defer lock.close(self.io);
        const db = try self.openDb(arena, true);
        defer db.close();
        const store_id = try self.begin(db, arena);
        defer db.rollback();
        const col = try self.collection(db, arena, self.save_copy orelse "sent");
        const performer = try self.submitPerformer(db, arena, col);
        const carries_copy = self.save_copy != null and performer.declared;
        if (carries_copy) {
            const support = try capabilitySupport(db, arena, performer.name, col, "mail.submit.copy");
            if (support == null or mem.eql(u8, support.?, "none")) return error.UnsupportedOperation;
        }
        try self.stageBody(db, arena, body, hash_name);
        var payload: std.json.ObjectMap = .empty;
        try payload.put(arena, "v", .{ .integer = 1 });
        try payload.put(arena, "source", .{ .string = performer.name });
        try payload.put(arena, "from", .{ .string = envelope.from });
        var recipients = std.json.Array.init(arena);
        for (envelope.rcpts) |recipient| try recipients.append(.{ .string = recipient });
        try payload.put(arena, "rcpts", .{ .array = recipients });
        if (envelope.subject) |subject| try payload.put(arena, "subject", .{ .string = subject });
        if (carries_copy) try payload.put(arena, "copy", .{ .string = col });
        const serialized = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = payload }, .{});
        const queued = try self.queue(db, arena, store_id, col, "submit", serialized, null, hash_name);
        const copy = if (self.save_copy != null and !carries_copy) try self.stageAdd(db, arena, store_id, col, &.{"\\Seen"}, body, link, hash_name) else null;
        try self.verifyLock(arena, lock, "objects.lock");
        try db.exec("COMMIT;");
        return .{
            .id = link orelse try std.fmt.allocPrint(arena, "hash:{s}", .{hash_name}),
            .row = queued.row,
            .handle = queued.handle,
            .copy = carries_copy,
            .copyRow = if (copy) |value| value.row else null,
            .copyHandle = if (copy) |value| value.handle else null,
        };
    }

    fn submitPerformer(self: Client, db: Db, arena: Allocator, col: []const u8) !struct { name: []const u8, declared: bool } {
        const stmt = try db.prepare(
            "SELECT DISTINCT c.source FROM capabilities c WHERE c.account=?1 AND c.capability='mail.submit' AND c.support<>'none' " ++
                "AND (c.collection=?2 OR (c.collection IS NULL AND NOT EXISTS(SELECT 1 FROM capabilities o WHERE o.source=c.source AND o.capability=c.capability AND o.collection=?2))) ORDER BY c.source",
            &.{ .{ .text = self.account }, .{ .text = col } },
        );
        defer stmt.close();
        var candidates: std.ArrayList([]const u8) = .empty;
        while (try stmt.next()) try candidates.append(arena, try stmt.text(arena, 0));
        if (candidates.items.len == 1) return .{ .name = candidates.items[0], .declared = true };
        if (candidates.items.len > 1) {
            const choice = try db.prepare("SELECT source FROM performers WHERE account=?1 AND capability='mail.submit'", &.{.{ .text = self.account }});
            defer choice.close();
            if (try choice.next()) {
                const name = try choice.text(arena, 0);
                for (candidates.items) |candidate| if (mem.eql(u8, candidate, name)) return .{ .name = name, .declared = true };
            }
            return error.AmbiguousPerformer;
        }
        const declared = try db.prepare("SELECT 1 FROM capabilities WHERE account=?1 LIMIT 1", &.{.{ .text = self.account }});
        defer declared.close();
        if (try declared.next()) return error.NoPerformer;
        const held = try sources(db, arena, col, null, false);
        if (held.len == 0) return error.NoPerformer;
        if (held.len != 1) return error.AmbiguousPerformer;
        return .{ .name = held[0], .declared = false };
    }

    fn lockFile(self: Client, arena: Allocator, name: []const u8, mode: Io.File.Lock, nonblocking: bool) !Io.File {
        _ = try self.checkedPath(arena);
        const path = try std.fs.path.join(arena, &.{ self.root, name });
        const file = Io.Dir.createFileAbsolute(self.io, path, .{ .truncate = false, .permissions = private_file, .lock = mode, .lock_nonblocking = nonblocking }) catch |err| switch (err) {
            error.WouldBlock => return error.StoreBusy,
            else => return err,
        };
        errdefer file.close(self.io);
        try self.verifyLock(arena, file, name);
        return file;
    }

    fn verifyLock(self: Client, arena: Allocator, file: Io.File, name: []const u8) !void {
        const path = try std.fs.path.join(arena, &.{ self.root, name });
        const named = try Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false });
        const held = try file.stat(self.io);
        if (named.kind != .file or held.inode != named.inode) return error.LockReplaced;
    }

    /// Publish and index a verified content-addressed body while the caller
    /// holds the shared collector lock and an open database transaction.
    pub fn stageBody(self: Client, db: Db, arena: Allocator, body: []const u8, name: []const u8) !void {
        if (!mail.validHash(name) or !mem.eql(u8, &mail.hash(body), name)) return error.InvalidObjectHash;
        const objects = try std.fs.path.join(arena, &.{ self.root, "objects" });
        const shard = try std.fs.path.join(arena, &.{ objects, name[0..2] });
        _ = try Io.Dir.cwd().createDirPathStatus(self.io, shard, private_dir);
        const path = try std.fs.path.join(arena, &.{ shard, name });
        var atomic = try Io.Dir.cwd().createFileAtomic(self.io, path, .{ .permissions = private_file });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, body);
        try atomic.file.sync(self.io);
        atomic.link(self.io) catch |err| switch (err) {
            error.PathAlreadyExists => {
                const existing = try self.readObject(arena, name);
                if (!mem.eql(u8, existing, body)) return error.CorruptObject;
                const file = try Io.Dir.openFileAbsolute(self.io, path, .{});
                defer file.close(self.io);
                try file.sync(self.io);
            },
            else => return err,
        };
        // The collector's shared lock is still held, and directory entries
        // must be durable before the pinning transaction commits.
        try syncDirectory(self.io, shard);
        try syncDirectory(self.io, objects);
        try db.run("INSERT INTO objects(hash,size,refcount) VALUES(?1,?2,0) ON CONFLICT(hash) DO NOTHING", &.{ .{ .text = name }, .{ .integer = @intCast(body.len) } });
        const size_row = try db.prepare("SELECT size FROM objects WHERE hash=?1", &.{.{ .text = name }});
        defer size_row.close();
        if (!try size_row.next() or size_row.int(0) != body.len) return error.CorruptObject;
    }

    pub fn readObject(self: Client, arena: Allocator, hash_name: []const u8) ![]const u8 {
        if (!mail.validHash(hash_name)) return error.InvalidObjectHash;
        const path = try std.fs.path.join(arena, &.{ self.root, "objects", hash_name[0..2], hash_name });
        const body = try Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(mail.max_message_bytes));
        if (!mem.eql(u8, &mail.hash(body), hash_name)) return error.CorruptObject;
        return body;
    }

    pub fn cancel(self: Client, arena: Allocator, handle: []const u8) !Cancelled {
        // The owner may be transmitting a submit outside SQLite. Do not
        // withdraw it mid-flight, even when the row is still pending.
        const lock = try self.lockFile(arena, "owner.lock", .exclusive, true);
        defer lock.close(self.io);
        const db = try self.openDb(arena, true);
        defer db.close();
        const store_id = try self.begin(db, arena);
        defer db.rollback();
        const row = try store_id.resolve(handle);
        const stmt = try db.prepare("SELECT q.action,q.object,q.error FROM queue q JOIN collections c ON c.id=q.collection WHERE q.id=?1 AND c.account=?2 AND c.kind='message/rfc822'", &.{ .{ .integer = row }, .{ .text = self.account } });
        defer stmt.close();
        if (!try stmt.next()) return error.QueueRowNotFound;
        const kind = try stmt.text(arena, 0);
        const object = stmt.int(1);
        const unconfirmed = if (try stmt.optionalText(arena, 2)) |reason| mem.startsWith(u8, reason, "unconfirmed: ") else false;
        try db.run("DELETE FROM queue WHERE id=?1", &.{.{ .integer = row }});
        if (db.changes() != 1) return error.QueueRowNotFound;
        if (object != 0) {
            try db.run("UPDATE objects SET refcount=refcount-1 WHERE id=?1", &.{.{ .integer = object }});
            if (db.changes() != 1) return error.MissingObject;
        }
        try self.verifyLock(arena, lock, "owner.lock");
        try db.exec("COMMIT;");
        return .{ .row = row, .handle = try store_id.handle(arena, row), .kind = kind, .unconfirmed = unconfirmed };
    }

    pub fn queueList(self: Client, arena: Allocator, mailbox: ?[]const u8) !QueueList {
        const db = try self.openDb(arena, false);
        defer db.close();
        try db.exec("BEGIN;");
        defer db.rollback();
        const store_id = try identity(db, arena);
        return self.listQueue(db, arena, store_id, mailbox);
    }

    fn listQueue(self: Client, db: Db, arena: Allocator, store_id: Identity, mailbox: ?[]const u8) !QueueList {
        const col = if (mailbox) |m| try self.collection(db, arena, m) else null;
        const stmt = try db.prepare(
            "SELECT q.id,q.collection,q.action,q.payload,q.producer,q.created_at,q.attempts,q.error,o.hash, " ++
                "(SELECT s.title FROM items i JOIN summary s ON s.item=i.id WHERE i.collection=q.collection AND i.seq=CASE WHEN json_valid(q.payload) THEN json_extract(q.payload,'$.seq') END) " ++
                "FROM queue q JOIN collections c ON c.id=q.collection LEFT JOIN objects o ON o.id=q.object " ++
                "WHERE c.account=?1 AND c.kind='message/rfc822' AND (?2 IS NULL OR q.collection=?2) ORDER BY q.id",
            &.{ .{ .text = self.account }, optional(col) },
        );
        defer stmt.close();
        var actions: std.ArrayList(QueueRow) = .empty;
        var parked: std.ArrayList(QueueRow) = .empty;
        var errors: std.ArrayList(ItemError) = .empty;
        while (try stmt.next()) {
            const row = stmt.int(0);
            const handle = try store_id.handle(arena, row);
            const err = try stmt.optionalText(arena, 7);
            const payload = std.json.parseFromSliceLeaky(std.json.Value, arena, try stmt.text(arena, 3), .{}) catch null;
            if (err == null and (payload == null or payload.? != .object)) {
                try errors.append(arena, .{ .id = handle, .code = "queue-payload", .@"error" = "invalid queue payload" });
                continue;
            }
            const link = if (payload) |p| jsonText(p, "link_id") else null;
            const seq = if (payload) |p| jsonInt(p, "seq") else null;
            var subject = if (payload) |p| jsonText(p, "subject") else null;
            if (subject == null) subject = try stmt.optionalText(arena, 9);
            if (subject == null) if (try stmt.optionalText(arena, 8)) |hash_name| {
                if (self.readObject(arena, hash_name)) |body| {
                    subject = (try mime.parseEmailHeaders(arena, body)).subject;
                } else |_| {}
            };
            const value: QueueRow = .{
                .row = row,
                .handle = handle,
                .kind = try stmt.text(arena, 2),
                .collection = try stmt.text(arena, 1),
                .linkId = link,
                .itemId = if (seq) |id| try std.fmt.allocPrint(arena, "{d}", .{id}) else null,
                .producer = try stmt.text(arena, 4),
                .queuedAt = try stmt.text(arena, 5),
                .attempts = stmt.int(6),
                .unconfirmed = if (err) |e| mem.startsWith(u8, e, "unconfirmed: ") else false,
                .@"error" = err,
                .subject = subject,
            };
            if (err != null) try parked.append(arena, value) else try actions.append(arena, value);
        }
        const refusal_rows = try db.prepare(
            "SELECT b.collection,i.seq,b.source,b.refusal,b.refused_at FROM bindings b JOIN items i ON i.id=b.item JOIN collections c ON c.id=b.collection " ++
                "WHERE c.account=?1 AND c.kind='message/rfc822' AND (?2 IS NULL OR c.id=?2) AND b.refusal IS NOT NULL ORDER BY b.collection,i.seq,b.source",
            &.{ .{ .text = self.account }, optional(col) },
        );
        defer refusal_rows.close();
        var refused: std.ArrayList(Refusal) = .empty;
        while (try refusal_rows.next()) try refused.append(arena, .{
            .collection = try refusal_rows.text(arena, 0),
            .itemId = try std.fmt.allocPrint(arena, "{d}", .{refusal_rows.int(1)}),
            .source = try refusal_rows.text(arena, 2),
            .reason = try refusal_rows.text(arena, 3),
            .refusedAt = try refusal_rows.text(arena, 4),
        });
        return .{ .actions = try actions.toOwnedSlice(arena), .parked = try parked.toOwnedSlice(arena), .errors = try errors.toOwnedSlice(arena), .refused = try refused.toOwnedSlice(arena) };
    }

    pub const Mailbox = struct { id: []const u8, name: []const u8, role: ?[]const u8 };
    pub const Summary = struct { id: []const u8, subject: []const u8, from: []const u8, date: []const u8, flags: []const []const u8, hasAttachment: bool };

    pub fn mailboxes(self: Client, arena: Allocator) ![]const Mailbox {
        const db = try self.openDb(arena, false);
        defer db.close();
        const stmt = try db.prepare("SELECT id,name,role FROM collections WHERE account=?1 AND kind='message/rfc822' ORDER BY name,id", &.{.{ .text = self.account }});
        defer stmt.close();
        var result: std.ArrayList(Mailbox) = .empty;
        while (try stmt.next()) try result.append(arena, .{ .id = try stmt.text(arena, 0), .name = try stmt.text(arena, 1), .role = try stmt.optionalText(arena, 2) });
        return result.toOwnedSlice(arena);
    }

    pub fn envelopes(self: Client, arena: Allocator, mailbox: []const u8, limit: usize, offset: usize) ![]const Summary {
        const db = try self.openDb(arena, false);
        defer db.close();
        const col = try self.collection(db, arena, mailbox);
        const stmt = try db.prepare("SELECT i.seq,coalesce(s.title,''),coalesce(s.sender,''),coalesce(s.date,''),coalesce(s.attachment,0) FROM items i LEFT JOIN summary s ON s.item=i.id WHERE i.collection=?1 AND i.deleted=0 AND NOT EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id AND b.handle LIKE char(1)||'dup:%') AND NOT EXISTS(SELECT 1 FROM queue q WHERE q.collection=i.collection AND q.error IS NULL AND q.action IN ('move','remove') AND CASE WHEN json_valid(q.payload) THEN json_extract(q.payload,'$.seq') END=i.seq) ORDER BY s.date DESC,i.seq DESC LIMIT ?2 OFFSET ?3", &.{ .{ .text = col }, .{ .integer = @intCast(@min(limit, 10000)) }, .{ .integer = @intCast(@min(offset, std.math.maxInt(i64))) } });
        defer stmt.close();
        var result: std.ArrayList(Summary) = .empty;
        while (try stmt.next()) {
            const seq = stmt.int(0);
            const item = (try readItem(db, arena, col, seq)) orelse continue;
            try result.append(arena, .{ .id = try std.fmt.allocPrint(arena, "{d}", .{seq}), .subject = try stmt.text(arena, 1), .from = try stmt.text(arena, 2), .date = try stmt.text(arena, 3), .flags = item.flags, .hasAttachment = stmt.int(4) != 0 });
        }
        return result.toOwnedSlice(arena);
    }

    pub fn readMessage(self: Client, arena: Allocator, mailbox: []const u8, seq: i64) ![]const u8 {
        const db = try self.openDb(arena, false);
        defer db.close();
        const col = try self.collection(db, arena, mailbox);
        _ = (try readItem(db, arena, col, seq)) orelse return error.MessageNotFound;
        const stmt = try db.prepare("SELECT o.hash FROM items i LEFT JOIN objects o ON o.id=i.object WHERE i.collection=?1 AND i.seq=?2", &.{ .{ .text = col }, .{ .integer = seq } });
        defer stmt.close();
        if (!try stmt.next()) return error.MessageNotFound;
        const hash_name = (try stmt.optionalText(arena, 0)) orelse return error.BodyNotHydrated;
        return self.readObject(arena, hash_name);
    }

    pub const QueuedMessage = struct { row: i64, collection: []const u8, kind: []const u8, body: []const u8 };

    pub fn queueMessage(self: Client, arena: Allocator, handle: []const u8) !?QueuedMessage {
        const lock = try self.lockFile(arena, "objects.lock", .shared, false);
        defer lock.close(self.io);
        const db = try self.openDb(arena, false);
        defer db.close();
        try db.exec("BEGIN;");
        defer db.rollback();
        const row = try (try identity(db, arena)).resolve(handle);
        const stmt = try db.prepare(
            "SELECT q.collection,q.action,o.hash FROM queue q JOIN collections c ON c.id=q.collection LEFT JOIN objects o ON o.id=q.object WHERE q.id=?1 AND c.account=?2 AND c.kind='message/rfc822'",
            &.{ .{ .integer = row }, .{ .text = self.account } },
        );
        defer stmt.close();
        if (!try stmt.next()) return null;
        const hash = (try stmt.optionalText(arena, 2)) orelse return error.BodyNotHydrated;
        const body = self.readObject(arena, hash) catch |err| switch (err) {
            error.FileNotFound => return error.BodyNotHydrated,
            else => return err,
        };
        return .{ .row = row, .collection = try stmt.text(arena, 0), .kind = try stmt.text(arena, 1), .body = body };
    }

    pub fn queueRow(self: Client, arena: Allocator, handle: []const u8) !QueueRow {
        const db = try self.openDb(arena, false);
        defer db.close();
        try db.exec("BEGIN;");
        defer db.rollback();
        const store_id = try identity(db, arena);
        const row = try store_id.resolve(handle);
        const listed = try self.listQueue(db, arena, store_id, null);
        for (listed.actions) |item| if (item.row == row) return item;
        for (listed.parked) |item| if (item.row == row) return item;
        return error.QueueRowNotFound;
    }

    pub fn showQueue(self: Client, arena: Allocator, handle: []const u8) !QueueShow {
        const db = try self.openDb(arena, false);
        defer db.close();
        try db.exec("BEGIN;");
        defer db.rollback();
        const store_id = try identity(db, arena);
        const row = try store_id.resolve(handle);
        const listed = try self.listQueue(db, arena, store_id, null);
        for ([_][]const QueueRow{ listed.actions, listed.parked }) |rows| {
            for (rows) |item| {
                if (item.row != row) continue;
                return .{
                    .row = row,
                    .handle = item.handle,
                    .kind = item.kind,
                    .collection = item.collection,
                    .linkId = item.linkId,
                    .itemId = item.itemId,
                    .producer = item.producer,
                    .queuedAt = item.queuedAt,
                    .attempts = item.attempts,
                    .unconfirmed = item.unconfirmed,
                    .@"error" = item.@"error",
                    .subject = item.subject,
                    .state = if (item.unconfirmed) .unconfirmed else if (item.@"error" != null) .parked else .pending,
                };
            }
        }
        const receipt = try db.prepare(
            "SELECT r.collection,r.seq,r.applied_at FROM receipts r JOIN collections c ON c.id=r.collection WHERE r.id=?1 AND c.account=?2 AND c.kind='message/rfc822'",
            &.{ .{ .integer = row }, .{ .text = self.account } },
        );
        defer receipt.close();
        if (!try receipt.next()) return error.QueueRowNotFound;
        const col = try receipt.text(arena, 0);
        const seq = receipt.int(1);
        const id = if (seq > 0) try std.fmt.allocPrint(arena, "{d}", .{seq}) else null;
        const applied_at = try receipt.text(arena, 2);
        var refusals: std.ArrayList(Refusal) = .empty;
        for (listed.refused) |refusal| {
            if (id != null and mem.eql(u8, refusal.collection, col) and mem.eql(u8, refusal.itemId, id.?)) try refusals.append(arena, refusal);
        }
        return .{
            .row = row,
            .handle = try store_id.handle(arena, row),
            .collection = col,
            .itemId = id,
            .state = .applied,
            .appliedAt = applied_at,
            .refusals = try refusals.toOwnedSlice(arena),
        };
    }
};

pub fn checkPrivate(arena: Allocator, path: []const u8) !void {
    const terminated = try arena.dupeSentinel(u8, path, 0);
    if (comptime @import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const result = linux.statx(linux.AT.FDCWD, terminated, linux.AT.NO_AUTOMOUNT, .{ .UID = true, .MODE = true }, &stat);
        if (linux.errno(result) != .SUCCESS or !stat.mask.UID or !stat.mask.MODE) return error.StoreUnavailable;
        if (stat.mode & 0o077 != 0 or stat.uid != linux.geteuid()) return error.ExposedStore;
    } else {
        var stat: std.c.Stat = undefined;
        if (std.c.stat(terminated, &stat) != 0) return error.StoreUnavailable;
        if (stat.mode & 0o077 != 0 or stat.uid != std.c.geteuid()) return error.ExposedStore;
    }
}

pub fn syncDirectory(io: Io, path: []const u8) !void {
    var directory = try Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer directory.close(io);
    if (fsync(directory.handle) != 0) return error.BlobSyncFailed;
}

fn optional(value: ?[]const u8) Value {
    return if (value) |text| .{ .text = text } else .null_value;
}
fn missingItem(id: []const u8) ItemError {
    return .{ .id = id, .code = "message-not-found", .@"error" = "Message not found" };
}
fn equalFlags(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!mem.eql(u8, left, right)) return false;
    return true;
}
fn jsonText(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}
fn jsonInt(value: std.json.Value, key: []const u8) ?i64 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .integer) field.integer else null;
}

fn sources(db: Db, arena: Allocator, col: []const u8, seq: ?i64, held_only: bool) ![]const []const u8 {
    const stmt = if (seq) |id|
        try db.prepare("SELECT DISTINCT b.source FROM bindings b JOIN items i ON i.id=b.item WHERE i.collection=?1 AND i.seq=?2 AND (?3=0 OR b.base_present=1)", &.{ .{ .text = col }, .{ .integer = id }, .{ .integer = if (held_only) 1 else 0 } })
    else
        try db.prepare("SELECT source FROM sources WHERE collection=?1 UNION SELECT source FROM bindings WHERE collection=?1 ORDER BY source", &.{.{ .text = col }});
    defer stmt.close();
    var result: std.ArrayList([]const u8) = .empty;
    while (try stmt.next()) try result.append(arena, try stmt.text(arena, 0));
    return result.toOwnedSlice(arena);
}

fn capabilitySupport(db: Db, arena: Allocator, source: []const u8, col: []const u8, capability: []const u8) !?[]const u8 {
    const stmt = try db.prepare("SELECT support FROM capabilities WHERE source=?1 AND capability=?2 AND (collection=?3 OR collection IS NULL) ORDER BY collection IS NULL LIMIT 1", &.{ .{ .text = source }, .{ .text = capability }, .{ .text = col } });
    defer stmt.close();
    if (!try stmt.next()) return null;
    return try stmt.text(arena, 0);
}

pub fn checkCapability(db: Db, arena: Allocator, col: []const u8, seq: ?i64, held_only: bool, capability: []const u8, partial: *std.ArrayList([]const u8), exclude: []const []const u8) !void {
    const relevant = try sources(db, arena, col, seq, held_only);
    for (relevant) |source| {
        if (mail.hasFlag(exclude, source)) continue;
        const declared = try db.prepare("SELECT 1 FROM capabilities WHERE source=?1 AND (collection=?2 OR collection IS NULL) LIMIT 1", &.{ .{ .text = source }, .{ .text = col } });
        defer declared.close();
        if (!try declared.next()) continue;
        var support = try capabilitySupport(db, arena, source, col, capability);
        if (support == null and (mem.eql(u8, capability, "mail.flags.important") or mem.eql(u8, capability, "mail.flags.junk"))) support = try capabilitySupport(db, arena, source, col, "mail.flags.keywords");
        const value = support orelse return error.UnsupportedOperation;
        if (mem.eql(u8, value, "none")) return error.UnsupportedOperation;
        if (mem.eql(u8, value, "partial")) try partial.append(arena, try std.fmt.allocPrint(arena, "{s}: partial {s}", .{ source, capability }));
    }
}

pub fn flagCapability(flag: []const u8) []const u8 {
    const names = [_][]const u8{ "\\Seen", "\\Flagged", "\\Answered", "\\Draft", "$Important", "$Junk" };
    const caps = [_][]const u8{ "mail.flags.seen", "mail.flags.flagged", "mail.flags.answered", "mail.flags.draft", "mail.flags.important", "mail.flags.junk" };
    for (names, caps) |name, cap| if (std.ascii.eqlIgnoreCase(flag, name)) return cap;
    return "mail.flags.keywords";
}

test "pimdir native producer writes compatible queue rows and preserves body pins" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "pimdir.db" });
    try tmp.dir.setFilePermissions(io, ".", private_dir, .{});
    const file = try tmp.dir.createFile(io, "pimdir.db", .{ .permissions = private_file });
    file.close(io);
    try db_mod.seedTestDatabase(arena, path, @embedFile("test_fixture.sql"));
    const client: Client = .{ .io = io, .root = root, .account = "a" };
    try client.check(arena);
    try tmp.dir.setFilePermissions(io, "pimdir.db", .fromMode(0o644), .{});
    try std.testing.expectError(error.ExposedStore, client.check(arena));
    try tmp.dir.setFilePermissions(io, "pimdir.db", private_file, .{});
    const first = try client.flag(arena, "inbox", &.{1}, &.{"seen"}, .add);
    try std.testing.expectEqual(@as(i64, 1), first.items[0].row.?);
    const second = try client.flag(arena, "INBOX", &.{1}, &.{"flagged"}, .add);
    try std.testing.expectEqual(@as(i64, 2), second.items[0].row.?);
    const no_change = try client.flag(arena, "INBOX", &.{1}, &.{"seen"}, .add);
    try std.testing.expectEqual(@as(?i64, null), no_change.items[0].row);
    try std.testing.expectError(error.MailboxNotFound, client.refile(arena, "INBOX", "b/msgraph-mail/Inbox", &.{1}, false));
    try std.testing.expectEqual(@as(usize, 1), (try client.delete(arena, "INBOX", &.{2})).count);
    try std.testing.expectEqual(@as(usize, 1), (try client.delete(arena, "trash", &.{4})).count);
    const raw = "From: Jane <jane@example.com>\r\nTo: a@example.com\r\nSubject: Draft\r\nMessage-ID: <draft@example.com>\r\n\r\nBody";
    const staged = try client.add(arena, "drafts", &.{"draft"}, raw);
    try std.testing.expectEqualStrings("draft@example.com", staged.id);
    try std.testing.expectError(error.DuplicateMessage, client.add(arena, "drafts", &.{"draft"}, raw));
    const sent = try client.send(arena, raw);
    try std.testing.expect(sent.copy);
    const listed = try client.queueList(arena, null);
    try std.testing.expectEqual(@as(usize, 6), listed.actions.len);
    try std.testing.expectEqualStrings("move", listed.actions[2].kind);
    try std.testing.expectEqualStrings("remove", listed.actions[3].kind);
    try std.testing.expectEqualStrings("Draft", listed.actions[4].subject.?);
    const db = try Db.open(io, arena, path, true);
    defer db.close();
    {
        const q = try db.prepare("SELECT payload FROM queue WHERE id=2", &.{});
        defer q.close();
        try std.testing.expect(try q.next());
        const flags = try std.json.parseFromSliceLeaky(struct { v: u8, seq: i64, flags: []const []const u8, base: []const []const u8 }, arena, try q.text(arena, 0), .{});
        try std.testing.expect(mail.hasFlag(flags.flags, "\\Seen"));
        try std.testing.expect(mail.hasFlag(flags.flags, "\\Flagged"));
        try std.testing.expectEqualStrings("\\Seen", flags.base[0]);
    }
    try std.testing.expectEqual(.pending, (try client.showQueue(arena, staged.handle)).state);
    {
        const owner = try client.lockFile(arena, "owner.lock", .exclusive, true);
        defer owner.close(io);
        try std.testing.expectError(error.StoreBusy, client.cancel(arena, staged.handle));
    }
    _ = try client.cancel(arena, staged.handle);
    try std.testing.expectError(error.StoreReset, client.cancel(arena, "0123456789abcdef0123456789abcdef.2.6"));
    const object = try db.prepare("SELECT hash,refcount FROM objects", &.{});
    defer object.close();
    try std.testing.expect(try object.next());
    try std.testing.expectEqual(@as(i64, 1), object.int(1));
    try std.testing.expectEqualStrings(raw, try client.readObject(arena, try object.text(arena, 0)));
    const other: Client = .{ .io = io, .root = root, .account = "b" };
    try std.testing.expectError(error.QueueRowNotFound, other.cancel(arena, sent.handle));
    try db.exec("INSERT INTO receipts VALUES(100,'2026-01-02T00:00:00.000Z','a/imap/INBOX',1);");
    try std.testing.expectEqual(.applied, (try client.showQueue(arena, "100")).state);
    try std.testing.expectError(error.QueueRowNotFound, other.showQueue(arena, "100"));
}
