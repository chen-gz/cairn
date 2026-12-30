//! Transactional application of producer actions to the shared pimdir store.
//! Remote intents (including submit) remain queued for their connectors.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const pim = @import("pim_store.zig");
const format = @import("pim_format.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Db = himalaya.db.Db;
const Value = himalaya.db.Value;
const Flags = local.Flags;

pub const Report = struct {
    applied: usize = 0,
    parked: usize = 0,
    skipped: usize = 0,
};

const Action = enum { add, @"set-flags", move, copy, remove, update };

const Payload = struct {
    v: i64,
    seq: ?i64 = null,
    flags: ?[]const []const u8 = null,
    base: ?[]const []const u8 = null,
    to: ?[]const u8 = null,
    link_id: ?[]const u8 = null,
    object: ?[]const u8 = null,
    if_match: ?[]const u8 = null,
};

const Row = struct {
    id: i64,
    collection: []const u8,
    kind: []const u8,
    action: []const u8,
    payload: []const u8,
    target: ?[]const u8,
    object: ?i64,
    hash: ?[]const u8,

    fn media(self: Row) ?local.Kind {
        for (std.meta.tags(local.Kind)) |kind| if (mem.eql(u8, self.kind, kind.mediaType())) return kind;
        return null;
    }
};

const Outcome = union(enum) {
    applied: ?i64,
    parked: []const u8,
    skipped,
};

pub fn drainAccount(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8) !Report {
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return drain(gpa, arena, owner);
}

/// Snapshot the pending row ids in append order. Each action, receipt, and
/// pin transfer commits together; new producer rows wait for the next pass.
pub fn drain(gpa: Allocator, arena: Allocator, owner: local.Owner) !Report {
    const store = owner.store;
    const lock = try store.lock(arena, "objects.lock", .shared, false);
    defer lock.close(store.io);
    const db = try store.open(arena, true);
    defer db.close();

    var ids: std.ArrayList(i64) = .empty;
    {
        const query = try db.prepare(
            "SELECT q.id FROM queue q JOIN collections c ON c.id=q.collection WHERE c.account=?1 AND q.error IS NULL ORDER BY q.id",
            &.{.{ .text = store.account }},
        );
        defer query.close();
        while (try query.next()) try ids.append(arena, query.int(0));
    }

    var report: Report = .{};
    for (ids.items) |id| {
        try Io.checkCancel(store.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        switch (try applyRow(scratch.allocator(), store, db, id)) {
            .applied => report.applied += 1,
            .parked => report.parked += 1,
            .skipped => report.skipped += 1,
        }
    }
    return report;
}

fn applyRow(arena: Allocator, store: local.Store, db: Db, id: i64) !Outcome {
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const row = (try loadRow(arena, store, db, id)) orelse {
        try db.exec("COMMIT;");
        return .skipped;
    };
    try db.exec("SAVEPOINT action;");
    const outcome = try apply(arena, store, db, row);
    switch (outcome) {
        .applied => |seq| {
            if (row.object) |object| try local.pin(db, object, -1);
            try db.run(
                "INSERT INTO receipts(id,applied_at,collection,seq) VALUES(?1,strftime('%Y-%m-%dT%H:%M:%fZ','now'),?2,?3)",
                &.{ .{ .integer = row.id }, .{ .text = row.collection }, integer(seq) },
            );
            try db.run("DELETE FROM queue WHERE id=?1", &.{.{ .integer = row.id }});
            if (db.changes() != 1) return error.QueueRowChanged;
            try db.exec("UPDATE store_meta SET sync_version='sync-v1' WHERE id=1 AND sync_version IS NULL;");
            try db.exec("RELEASE action;");
        },
        .parked, .skipped => {
            try db.exec("ROLLBACK TO action; RELEASE action;");
            if (outcome == .parked) {
                try db.run("UPDATE queue SET attempts=attempts+1,error=?2 WHERE id=?1 AND error IS NULL", &.{ .{ .integer = row.id }, .{ .text = outcome.parked } });
            }
        },
    }
    try Io.checkCancel(store.io);
    try db.exec("COMMIT;");
    return outcome;
}

fn loadRow(arena: Allocator, store: local.Store, db: Db, id: i64) !?Row {
    const query = try db.prepare(
        "SELECT q.collection,c.kind,q.action,q.payload,q.target_collection,coalesce(q.object,0),o.hash " ++
            "FROM queue q JOIN collections c ON c.id=q.collection LEFT JOIN objects o ON o.id=q.object " ++
            "WHERE q.id=?1 AND c.account=?2 AND q.error IS NULL",
        &.{ .{ .integer = id }, .{ .text = store.account } },
    );
    defer query.close();
    if (!try query.next()) return null;
    return .{
        .id = id,
        .collection = try query.text(arena, 0),
        .kind = try query.text(arena, 1),
        .action = try query.text(arena, 2),
        .payload = try query.text(arena, 3),
        .target = try query.optionalText(arena, 4),
        .object = nonzero(query.int(5)),
        .hash = try query.optionalText(arena, 6),
    };
}

fn apply(arena: Allocator, store: local.Store, db: Db, row: Row) !Outcome {
    const action = std.meta.stringToEnum(Action, row.action) orelse return .skipped;
    _ = row.media() orelse return .skipped;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, row.payload, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .parked = "Malformed queue payload" },
    };
    if (value != .object) return .{ .parked = "Malformed queue payload" };
    const version = value.object.get("v") orelse return .{ .parked = "Missing payload version" };
    if (version == .number_string) return .skipped;
    if (version != .integer) return .{ .parked = "Invalid payload version" };
    if (version.integer != 1) return .skipped;
    // Explicit conflict and replacement operations have their own semantics.
    // Leave them intact until that reconciliation is available.
    if (value.object.contains("resolves") or value.object.contains("supersedes")) return .skipped;
    if (value.object.get("base")) |base| if (base == .null) return .{ .parked = "Invalid flag base" };
    if (value.object.get("if_match")) |match| if (match == .null) return .{ .parked = "Invalid message body precondition" };

    const allowed: []const []const u8 = switch (action) {
        .add => &.{ "v", "flags", "link_id", "object" },
        .@"set-flags" => &.{ "v", "seq", "flags", "base" },
        .move, .copy => &.{ "v", "seq", "to" },
        .remove => &.{ "v", "seq", "if_match" },
        .update => &.{ "v", "seq", "object", "if_match" },
    };
    for (value.object.keys()) |key| if (!himalaya.mail.hasFlag(allowed, key)) {
        return .{ .parked = "Unknown field in queue payload" };
    };
    const payload = std.json.parseFromValueLeaky(Payload, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .parked = "Invalid queue payload fields" },
    };
    if ((action == .add or action == .update) and !optionalTextEqual(payload.object, row.hash)) {
        return .{ .parked = "Payload body disagrees with queue object" };
    }
    if (action != .add and action != .update and row.object != null) return .{ .parked = "Unexpected queued body" };

    const mutation: local.source_policy.Mutation = switch (action) {
        .add => .create,
        .@"set-flags" => .flags,
        .move, .remove => .delete,
        .copy => .read,
        .update => .update,
    };
    // A configuration restriction can be temporary. Keep the original
    // producer action eligible for a later run when permission is restored.
    if (!try store.permitsStored(arena, db, row.collection, mutation)) return .skipped;
    if (action == .move or action == .copy) {
        if (row.target orelse payload.to) |target| {
            if (!try store.permitsStored(arena, db, target, .create)) return .skipped;
        }
    }

    const result = switch (action) {
        .add => add(arena, store, db, row, payload),
        .@"set-flags", .move, .copy, .remove, .update => applyItem(arena, store, db, row, payload, action),
    };
    return result catch |err| switch (err) {
        error.InvalidFlag => .{ .parked = "Invalid message flag" },
        error.UnsupportedOperation => .{ .parked = "Source no longer supports this operation" },
        error.InvalidPimDocument => .{ .parked = "Invalid PIM resource" },
        else => return err,
    };
}

fn integer(value: ?i64) Value {
    return if (value) |number| .{ .integer = number } else .null_value;
}

fn nonzero(value: i64) ?i64 {
    return if (value == 0) null else value;
}

fn optionalTextEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left) |text| return if (right) |other| mem.eql(u8, text, other) else false;
    return right == null;
}

const Item = struct {
    id: i64,
    seq: i64,
    link: []const u8,
    object: ?i64,
    hash: ?[]const u8,
    known: bool,
    flags: Flags,
    deleted: bool,
    conflicted: bool,
    sort_key: []const u8,
    level: i64,
};

fn loadItem(arena: Allocator, db: Db, collection: []const u8, seq: i64) !?Item {
    const query = try db.prepare(
        "SELECT i.id,i.seq,i.link_id,coalesce(i.object,0),o.hash,i.flags_known,i.marks,i.keywords,i.deleted," ++
            "i.conflicted OR EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id AND b.conflicted=1),i.sort_key,i.level " ++
            "FROM items i LEFT JOIN objects o ON o.id=i.object WHERE i.collection=?1 AND i.seq=?2",
        &.{ .{ .text = collection }, .{ .integer = seq } },
    );
    defer query.close();
    if (!try query.next()) return null;
    return .{
        .id = query.int(0),
        .seq = query.int(1),
        .link = try query.text(arena, 2),
        .object = nonzero(query.int(3)),
        .hash = try query.optionalText(arena, 4),
        .known = query.int(5) != 0,
        .flags = .{ .marks = query.int(6), .keywords = try query.text(arena, 7) },
        .deleted = query.int(8) != 0,
        .conflicted = query.int(9) != 0,
        .sort_key = try query.text(arena, 10),
        .level = query.int(11),
    };
}

fn applyItem(arena: Allocator, store: local.Store, db: Db, row: Row, payload: Payload, action: Action) !Outcome {
    const seq = payload.seq orelse return .{ .parked = "Missing message sequence" };
    if (seq <= 0) return .{ .parked = "Invalid message sequence" };
    const item = (try loadItem(arena, db, row.collection, seq)) orelse {
        if (action == .remove) return .{ .applied = null };
        if (action == .@"set-flags") {
            const counter = try db.prepare("SELECT next_seq FROM store_meta WHERE id=1", &.{});
            defer counter.close();
            if (try counter.next() and seq < counter.int(0)) return .{ .applied = null };
        }
        return .{ .parked = "Message no longer exists" };
    };
    if (item.deleted) {
        // An already removed placement cannot receive a stale flag or removal.
        if (action == .remove or action == .@"set-flags") return .{ .applied = seq };
        return .{ .parked = "Message has already been removed" };
    }
    if (action != .@"set-flags" and item.conflicted) return .{ .parked = "Message has an unresolved content conflict" };
    if (payload.if_match) |hash| {
        if (!optionalTextEqual(hash, item.hash)) return .{ .parked = "Message body changed since it was read" };
    }
    return switch (action) {
        .@"set-flags" => setFlags(arena, store, db, row, item, payload),
        .remove => blk: {
            const kind = row.media().?;
            try checkCapability(arena, db, row.collection, item.seq, true, try objectCapability(arena, kind, "remove"));
            if (kind == .calendar) {
                const body = (try itemBody(arena, store, item)) orelse return .{ .parked = "Calendar body is unavailable" };
                try calendarCapabilities(arena, db, row.collection, item.seq, true, .remove, body, null);
            }
            try removeItem(db, item);
            break :blk .{ .applied = item.seq };
        },
        .move, .copy => refile(arena, store, db, row, item, payload, action == .move),
        .update => update(arena, store, db, row, item),
        .add => unreachable,
    };
}

fn objectCapability(arena: Allocator, kind: local.Kind, verb: []const u8) ![]const u8 {
    const prefix = switch (kind) {
        .mail => "mail.message.",
        .contact => "contacts.card.",
        .calendar => "calendar.item.",
    };
    return mem.concat(arena, u8, &.{ prefix, verb });
}

fn checkCapability(arena: Allocator, db: Db, collection: []const u8, seq: ?i64, held_only: bool, capability: []const u8) !void {
    var partial: std.ArrayList([]const u8) = .empty;
    try himalaya.store.checkCapability(db, arena, collection, seq, held_only, capability, &partial, &.{});
}

fn checkFlagChanges(arena: Allocator, db: Db, collection: []const u8, seq: ?i64, before: Flags, after: Flags) !void {
    const old = try himalaya.mail.decodeFlags(arena, @intCast(before.marks), before.keywords);
    const next = try himalaya.mail.decodeFlags(arena, @intCast(after.marks), after.keywords);
    for (old) |flag| if (!himalaya.mail.hasFlag(next, flag)) {
        try checkCapability(arena, db, collection, seq, false, himalaya.store.flagCapability(flag));
    };
    for (next) |flag| if (!himalaya.mail.hasFlag(old, flag)) {
        try checkCapability(arena, db, collection, seq, false, himalaya.store.flagCapability(flag));
    };
}

fn gmailRole(stored: []const u8, label: []const u8) []const u8 {
    if (mem.eql(u8, label, "DRAFT")) return "drafts";
    if (mem.eql(u8, label, "SENT")) return "sent";
    if (mem.eql(u8, label, "TRASH")) return "trash";
    if (mem.eql(u8, label, "SPAM")) return "junk";
    return stored;
}

fn setFlags(arena: Allocator, store: local.Store, db: Db, row: Row, item: Item, payload: Payload) !Outcome {
    const desired = try Flags.encode(arena, payload.flags orelse return .{ .parked = "Missing flag set" });
    const merged = if (payload.base) |base| blk: {
        if (!item.known) return .{ .parked = "Current message flags are unknown" };
        break :blk try Flags.merge(arena, try Flags.encode(arena, base), desired, item.flags);
    } else desired;
    const mail = row.media().? == .mail;
    if (mail) try checkFlagChanges(arena, db, row.collection, item.seq, item.flags, merged);
    try db.run("UPDATE items SET flags_known=1,marks=?1,keywords=?2 WHERE id=?3", &.{ .{ .integer = merged.marks }, .{ .text = merged.keywords }, .{ .integer = item.id } });
    if (mail) {
        if (!item.known or item.flags.marks != merged.marks or !mem.eql(u8, item.flags.keywords, merged.keywords)) try local.clearDefiniteRefusals(db, item.id);
        // Gmail labels are placements of one message. A queued flag edit
        // updates all known placements of its immutable Gmail id so two
        // label-local views cannot issue contrary changes to the same flag.
        const query = try db.prepare("SELECT DISTINCT i.id,i.flags_known,i.marks,i.keywords,peer.collection,origin.source FROM bindings origin JOIN bindings peer ON peer.source=origin.source AND peer.handle=origin.handle JOIN items i ON i.id=peer.item WHERE origin.item=?1 AND origin.base_present=1 AND peer.base_present=1 AND peer.item<>origin.item AND i.deleted=0", &.{.{ .integer = item.id }});
        defer query.close();
        while (try query.next()) {
            if (!store.isGmailSource(try query.text(arena, 5))) continue;
            if (!try store.permitsStored(arena, db, try query.text(arena, 4), .read)) continue;
            const peer: Flags = .{ .marks = query.int(2), .keywords = try query.text(arena, 3) };
            const next = if (query.int(1) != 0 and item.known) try Flags.merge(arena, item.flags, merged, peer) else merged;
            try db.run("UPDATE items SET flags_known=1,marks=?1,keywords=?2 WHERE id=?3", &.{ .{ .integer = next.marks }, .{ .text = next.keywords }, .{ .integer = query.int(0) } });
            if (peer.marks != next.marks or !mem.eql(u8, peer.keywords, next.keywords)) try local.clearDefiniteRefusals(db, query.int(0));
        }
    } else {
        // Non-mail flags are local pimdir tags, independent of the remote body.
        try db.run("UPDATE bindings SET base_flags_known=0,base_marks=0,base_keywords='' WHERE item=?1", &.{.{ .integer = item.id }});
    }
    return .{ .applied = item.seq };
}

fn removeItem(db: Db, item: Item) !void {
    // Withdraw unsent provisional creates, releasing any binding pins.
    const query = try db.prepare("SELECT coalesce(base_object,0),coalesce(shared_object,0),coalesce(conflict_object,0) FROM bindings WHERE item=?1 AND base_present=0 AND substr(handle,1,1)=char(1) AND (refusal IS NULL OR refusal NOT LIKE 'unconfirmed:%')", &.{.{ .integer = item.id }});
    defer query.close();
    while (try query.next()) {
        for (0..3) |column| if (nonzero(query.int(@intCast(column)))) |object| {
            try local.pin(db, object, -1);
        };
    }
    try db.run("DELETE FROM bindings WHERE item=?1 AND base_present=0 AND substr(handle,1,1)=char(1) AND (refusal IS NULL OR refusal NOT LIKE 'unconfirmed:%')", &.{.{ .integer = item.id }});
    try db.run(
        "UPDATE items SET deleted=1,retained_at=CASE WHEN NOT EXISTS(SELECT 1 FROM bindings WHERE item=?1) THEN strftime('%Y-%m-%dT%H:%M:%fZ','now') ELSE NULL END,retained_by=NULL WHERE id=?1",
        &.{.{ .integer = item.id }},
    );
    try local.clearDefiniteRefusals(db, item.id);
}

fn targetSource(arena: Allocator, db: Db, collection: []const u8, preferred: ?[]const u8) !?[]const u8 {
    const query = try db.prepare(
        "SELECT source FROM (SELECT source FROM sources WHERE collection=?1 UNION SELECT source FROM bindings WHERE collection=?1) " ++
            "ORDER BY source IS NOT ?2,source LIMIT 1",
        &.{ .{ .text = collection }, if (preferred) |source| .{ .text = source } else .null_value },
    );
    defer query.close();
    if (!try query.next()) return null;
    return try query.text(arena, 0);
}

fn itemSource(arena: Allocator, db: Db, item: i64) !?[]const u8 {
    const query = try db.prepare("SELECT source FROM bindings WHERE item=?1 ORDER BY base_present DESC,source LIMIT 1", &.{.{ .integer = item }});
    defer query.close();
    if (!try query.next()) return null;
    return try query.text(arena, 0);
}

const Destination = struct {
    collection: []const u8,
    source: ?[]const u8,
    link: []const u8,
    existing: ?i64 = null,
    seq: ?i64 = null,
};

/// Mint another identity only when the destination already has a different
/// placement. The provisional-handle form is the pimdir relocation key.
fn destination(arena: Allocator, db: Db, collection: []const u8, source: ?[]const u8, hint: []const u8, object: ?i64, mint: bool) !?Destination {
    var link = hint;
    const provisional = try std.fmt.allocPrint(arena, "\x01{s}", .{hint});
    while (true) {
        const query = try db.prepare(
            "SELECT id,seq,coalesce(object,0),deleted,conflicted OR EXISTS(SELECT 1 FROM bindings b WHERE b.item=items.id AND b.conflicted=1) FROM items WHERE collection=?1 AND link_id=?2",
            &.{ .{ .text = collection }, .{ .text = link } },
        );
        defer query.close();
        if (!try query.next()) return .{ .collection = collection, .source = source, .link = link };
        if (query.int(3) != 0 and query.int(4) == 0 and nonzero(query.int(2)) == object) {
            return .{ .collection = collection, .source = source, .link = link, .existing = query.int(0), .seq = query.int(1) };
        }
        if (!mint) return null;
        link = try std.fmt.allocPrint(arena, "dup:{s}#{s}", .{ link, provisional });
    }
}

const Content = struct {
    object: ?i64,
    known: bool,
    flags: Flags,
    sort_key: []const u8 = "",
    level: i64 = 2,
};

const Placed = struct { id: i64, seq: i64 };

fn place(arena: Allocator, db: Db, dest: Destination, content: Content) !Placed {
    const result: Placed = if (dest.existing) |item| blk: {
        try db.run(
            "UPDATE items SET flags_known=?1,marks=?2,keywords=?3,sort_key=?4,level=?5,deleted=0,retained_at=NULL,retained_by=NULL WHERE id=?6",
            &.{ .{ .integer = @intFromBool(content.known) }, .{ .integer = content.flags.marks }, .{ .text = content.flags.keywords }, .{ .text = content.sort_key }, .{ .integer = content.level }, .{ .integer = item } },
        );
        break :blk .{ .id = item, .seq = dest.seq.? };
    } else blk: {
        const seq = try local.nextSequence(db, dest.link, content.object);
        try db.run(
            "INSERT INTO items(collection,link_id,seq,flags_known,marks,keywords,object,sort_key,level) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)",
            &.{ .{ .text = dest.collection }, .{ .text = dest.link }, .{ .integer = seq }, .{ .integer = @intFromBool(content.known) }, .{ .integer = content.flags.marks }, .{ .text = content.flags.keywords }, integer(content.object), .{ .text = content.sort_key }, .{ .integer = content.level } },
        );
        const item = db.lastRow();
        if (content.object) |object| try local.pin(db, object, 1);
        break :blk .{ .id = item, .seq = seq };
    };
    if (dest.source) |source| {
        const handle = try std.fmt.allocPrint(arena, "\x01{s}", .{dest.link});
        try db.run(
            "INSERT INTO bindings(item,collection,source,handle) VALUES(?1,?2,?3,?4) ON CONFLICT(item,source) DO NOTHING",
            &.{ .{ .integer = result.id }, .{ .text = dest.collection }, .{ .text = source }, .{ .text = handle } },
        );
    }
    return result;
}

fn targetCapabilities(arena: Allocator, db: Db, collection: []const u8, kind: local.Kind, flags: Flags, exclude: []const []const u8) !void {
    var partial: std.ArrayList([]const u8) = .empty;
    try himalaya.store.checkCapability(db, arena, collection, null, false, try objectCapability(arena, kind, "add"), &partial, exclude);
    if (kind != .mail) return;
    for (try himalaya.mail.decodeFlags(arena, @intCast(flags.marks), flags.keywords)) |flag| {
        try himalaya.store.checkCapability(db, arena, collection, null, false, himalaya.store.flagCapability(flag), &partial, exclude);
    }
}

fn queuedBody(arena: Allocator, store: local.Store, row: Row) !?[]const u8 {
    const hash = row.hash orelse return null;
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    return producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject, error.InvalidObjectHash => null,
        else => return err,
    };
}

fn itemBody(arena: Allocator, store: local.Store, item: Item) !?[]const u8 {
    const hash = item.hash orelse return null;
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    return producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject, error.InvalidObjectHash => null,
        else => return err,
    };
}

fn calendarScheduled(components: []const format.Component) bool {
    for (components) |component| {
        for (component.properties.items) |line| {
            if (!line.is("ATTENDEE")) continue;
            const agent = line.param("SCHEDULE-AGENT") orelse "SERVER";
            if (!std.ascii.eqlIgnoreCase(agent, "CLIENT") and !std.ascii.eqlIgnoreCase(agent, "NONE")) return true;
        }
    }
    return false;
}

fn asksMeeting(components: []const format.Component) bool {
    for (components) |component| {
        for (component.properties.items) |line| {
            if (line.is("X-PIMDIR-ONLINE-MEETING") and std.ascii.eqlIgnoreCase(line.value, "TRUE")) return true;
        }
    }
    return false;
}

fn occurrenceSignatures(arena: Allocator, body: []const u8) ![]const []const u8 {
    const lines = try format.unfold(arena, body);
    var entries: std.ArrayList([]const u8) = .empty;
    var start: ?usize = null;
    var depth: usize = 0;
    var exception = false;
    for (lines, 0..) |raw, index| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (line.is("BEGIN")) {
            if (start == null and (std.ascii.eqlIgnoreCase(line.value, "VEVENT") or std.ascii.eqlIgnoreCase(line.value, "VTODO") or std.ascii.eqlIgnoreCase(line.value, "VJOURNAL"))) {
                start = index;
                depth = 1;
                exception = false;
            } else if (start != null) depth += 1;
        } else if (line.is("END") and start != null) {
            depth -= 1;
            if (depth == 0) {
                if (exception) try entries.append(arena, try mem.join(arena, "\n", lines[start.? .. index + 1]));
                start = null;
            }
        } else if (start != null and depth == 1 and line.is("RECURRENCE-ID")) exception = true;
    }
    mem.sort([]const u8, entries.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return mem.order(u8, left, right) == .lt;
        }
    }.less);
    return entries.toOwnedSlice(arena);
}

fn calendarCapabilities(arena: Allocator, db: Db, collection: []const u8, seq: ?i64, held_only: bool, action: Action, current_body: ?[]const u8, new_body: ?[]const u8) !void {
    const current = if (current_body) |body| try format.components(arena, body) else &.{};
    const next = if (new_body) |body| try format.components(arena, body) else &.{};
    if ((action == .remove and calendarScheduled(current)) or (new_body != null and calendarScheduled(next))) {
        try checkCapability(arena, db, collection, seq, held_only, "calendar.scheduling");
    }
    if (new_body != null and asksMeeting(next) and !asksMeeting(current)) {
        try checkCapability(arena, db, collection, seq, held_only, "calendar.online-meeting");
    }
    if (action == .update and current_body != null and new_body != null) {
        const before = try occurrenceSignatures(arena, current_body.?);
        const after = try occurrenceSignatures(arena, new_body.?);
        if (before.len != after.len or !equalStrings(before, after)) try checkCapability(arena, db, collection, seq, held_only, "calendar.occurrence.update");
    }
    if (new_body != null) {
        const master = format.calendarMaster(next) orelse return error.InvalidPimDocument;
        if (std.ascii.eqlIgnoreCase(master.name, "VTODO")) {
            const query = try db.prepare("SELECT 1 FROM sources s WHERE s.collection=?1 AND " ++
                "coalesce((SELECT c.support FROM capabilities c WHERE c.source=s.source AND c.capability='calendar.component.vtodo' AND (c.collection=?1 OR c.collection IS NULL) ORDER BY c.collection IS NULL LIMIT 1),'full')='none' LIMIT 1", &.{.{ .text = collection }});
            defer query.close();
            if (try query.next()) return error.UnsupportedOperation;
        }
    }
}

fn equalStrings(left: []const []const u8, right: []const []const u8) bool {
    for (left, right) |a, b| if (!mem.eql(u8, a, b)) return false;
    return true;
}

fn bodyIdentity(arena: Allocator, db: Db, hint: []const u8, object: i64) ![]const u8 {
    var link = hint;
    const provisional = try std.fmt.allocPrint(arena, "\x01{s}", .{hint});
    while (true) {
        const query = try db.prepare("SELECT EXISTS(SELECT 1 FROM items WHERE link_id=?1),EXISTS(SELECT 1 FROM items WHERE link_id=?1 AND object=?2)", &.{ .{ .text = link }, .{ .integer = object } });
        defer query.close();
        if (!try query.next()) return error.StoreUnavailable;
        if (query.int(0) == 0 or query.int(1) != 0) return link;
        link = try std.fmt.allocPrint(arena, "dup:{s}#{s}", .{ link, provisional });
    }
}

fn add(arena: Allocator, store: local.Store, db: Db, row: Row, payload: Payload) !Outcome {
    const kind = row.media().?;
    const flags = try Flags.encode(arena, payload.flags orelse if (kind == .mail) return .{ .parked = "Missing flag set" } else &.{});
    const object = row.object orelse return .{ .parked = "Missing queued message body" };
    const body = (try queuedBody(arena, store, row)) orelse return .{ .parked = "Queued message body is missing or corrupt" };
    const derived = if (kind != .mail) try pim.derive(arena, store.io, kind, body) else null;
    if (derived) |resource| if (resource.summary == null) return .{ .parked = "Invalid queued PIM resource" };
    const identity = if (derived) |resource| resource.link else (try himalaya.mail.linkId(arena, body)) orelse try std.fmt.allocPrint(arena, "hash:{s}", .{row.hash.?});
    const hint = payload.link_id orelse identity;
    if (hint.len == 0 or mem.findScalar(u8, hint, 0) != null) return .{ .parked = "Invalid message identity" };
    if (mem.startsWith(u8, hint, "hash:") and !(if (kind == .mail) mem.eql(u8, hint[5..], row.hash.?) else mem.eql(u8, hint, identity))) return .{ .parked = "Message identity does not match its body" };
    try targetCapabilities(arena, db, row.collection, kind, flags, &.{});
    if (kind == .calendar) try calendarCapabilities(arena, db, row.collection, null, false, .add, null, body);
    const source = try targetSource(arena, db, row.collection, null);
    const link = if (kind == .mail) try bodyIdentity(arena, db, hint, object) else hint;
    const target = (try destination(arena, db, row.collection, source, link, object, false)) orelse return .{ .parked = "Message identity is already present" };
    const placed = try place(arena, db, target, .{ .object = object, .known = true, .flags = flags });
    if (derived) |resource| try pim.writeSummary(db, placed.id, resource) else try local.writeSummary(db, arena, placed.id, body);
    return .{ .applied = placed.seq };
}

fn copySummary(db: Db, from: i64, to: i64) !void {
    // The summary, including address ordering, follows even a metadata
    // placement that has yet to receive its body.
    try db.run("DELETE FROM summary WHERE item=?1", &.{.{ .integer = to }});
    try db.run(
        "INSERT INTO summary(item,component,uid,title,sender,sender_name,date,size,attachment,invitation,card_kind,org,location,dtstart,dtstart_tzid,dtstart_value,dtend,recurring,until,due,due_tzid,due_value,status,completed,percent,priority,parent,mid,created,media_type,part) " ++
            "SELECT ?2,component,uid,title,sender,sender_name,date,size,attachment,invitation,card_kind,org,location,dtstart,dtstart_tzid,dtstart_value,dtend,recurring,until,due,due_tzid,due_value,status,completed,percent,priority,parent,mid,created,media_type,part FROM summary WHERE item=?1",
        &.{ .{ .integer = from }, .{ .integer = to } },
    );
    try db.run("DELETE FROM summary_value WHERE item=?1", &.{.{ .integer = to }});
    try db.run(
        "INSERT INTO summary_value(item,role,position,value,name) SELECT ?2,role,position,value,name FROM summary_value WHERE item=?1",
        &.{ .{ .integer = from }, .{ .integer = to } },
    );
}

fn refile(arena: Allocator, store: local.Store, db: Db, row: Row, item: Item, payload: Payload, move: bool) !Outcome {
    const kind = row.media().?;
    const stated = payload.to orelse return .{ .parked = "Missing target collection" };
    // The indexed target follows a collection rename and is authoritative.
    const target = row.target orelse stated;
    if (target.len == 0) return .{ .parked = "Invalid target collection" };
    if (move and mem.eql(u8, row.collection, target)) return .{ .applied = item.seq };
    {
        const query = try db.prepare("SELECT 1 FROM collections WHERE id=?1 AND account=?2 AND kind=?3", &.{ .{ .text = target }, .{ .text = store.account }, .{ .text = row.kind } });
        defer query.close();
        if (!try query.next()) return .{ .parked = "Target mailbox is missing or belongs to another account" };
    }
    try checkCapability(arena, db, row.collection, item.seq, true, try objectCapability(arena, kind, if (move) "move" else "copy"));
    const preferred = try itemSource(arena, db, item.id);
    const target_source = try targetSource(arena, db, target, preferred);
    if (preferred != null and target_source != null and store.isGmailSource(preferred.?) and mem.eql(u8, preferred.?, target_source.?)) {
        const gmail_source = preferred.?;
        // A Gmail message can already have the requested label. Reusing its
        // real placement is safe for ordinary labels and avoids minting a
        // second local copy of the same immutable remote id. Moves out of
        // Trash or Spam still need an explicit remote label transition.
        const query = try db.prepare("SELECT i.seq,coalesce(c.role,''),coalesce(dest.role,''),c.name,dest.name FROM bindings origin JOIN collections c ON c.id=origin.collection JOIN bindings peer ON peer.source=origin.source AND peer.handle=origin.handle JOIN items i ON i.id=peer.item JOIN collections dest ON dest.id=peer.collection WHERE origin.item=?1 AND origin.source=?2 AND origin.base_present=1 AND i.deleted=0 AND peer.base_present=1 AND peer.collection=?3", &.{ .{ .integer = item.id }, .{ .text = gmail_source }, .{ .text = target } });
        defer query.close();
        if (try query.next()) {
            const source_role = gmailRole(try query.text(arena, 1), try query.text(arena, 3));
            const destination_role = gmailRole(try query.text(arena, 2), try query.text(arena, 4));
            if (move and (mem.eql(u8, source_role, "drafts") or mem.eql(u8, source_role, "sent")) and !mem.eql(u8, destination_role, "trash")) return .{ .parked = "Gmail cannot move out of Drafts or Sent except to Trash" };
            if (!move or !(mem.eql(u8, source_role, "trash") or mem.eql(u8, source_role, "junk"))) {
                if (move) try removeItem(db, item);
                return .{ .applied = query.int(0) };
            }
        }
    }
    // A remote-origin copy can hydrate a bodiless placement on the same
    // source; a cross-source transfer needs locally available bytes.
    var holders: std.ArrayList([]const u8) = .empty;
    {
        const query = try db.prepare("SELECT source FROM bindings WHERE item=?1 AND base_present=1 AND substr(handle,1,1)<>char(1) ORDER BY source", &.{.{ .integer = item.id }});
        defer query.close();
        while (try query.next()) try holders.append(arena, try query.text(arena, 0));
    }
    if (item.object == null and (target_source == null or !himalaya.mail.hasFlag(holders.items, target_source.?))) {
        return .{ .parked = "Message body is unavailable for the target mailbox" };
    }
    try targetCapabilities(arena, db, target, kind, item.flags, holders.items);
    if (kind == .calendar) {
        const body = (try itemBody(arena, store, item)) orelse return .{ .parked = "Calendar body is unavailable" };
        if (move) try calendarCapabilities(arena, db, row.collection, item.seq, true, .remove, body, null);
        try calendarCapabilities(arena, db, target, null, false, if (move) .move else .copy, null, body);
    }
    const dest = (try destination(arena, db, target, target_source, item.link, item.object, true)).?;
    const placed = try place(arena, db, dest, .{
        .object = item.object,
        .known = item.known,
        .flags = item.flags,
        .sort_key = item.sort_key,
        .level = item.level,
    });
    try copySummary(db, item.id, placed.id);
    if (move) try removeItem(db, item);
    return .{ .applied = placed.seq };
}

fn update(arena: Allocator, store: local.Store, db: Db, row: Row, item: Item) !Outcome {
    const kind = row.media().?;
    try checkCapability(arena, db, row.collection, item.seq, false, try objectCapability(arena, kind, "update"));
    const object = row.object orelse return .{ .parked = "Missing replacement body" };
    const body = (try queuedBody(arena, store, row)) orelse return .{ .parked = "Replacement body is missing or corrupt" };
    const derived = if (kind != .mail) try pim.derive(arena, store.io, kind, body) else null;
    if (derived) |resource| if (resource.summary == null) return .{ .parked = "Invalid replacement PIM resource" };
    const hint = if (derived) |resource| resource.link else (try himalaya.mail.linkId(arena, body)) orelse try std.fmt.allocPrint(arena, "hash:{s}", .{row.hash.?});
    var link = item.link;
    if (kind != .mail) {
        while (mem.startsWith(u8, link, "dup:")) link = link[4..];
    }
    if (!mem.eql(u8, hint, link) and !(kind != .mail and mem.startsWith(u8, item.link, "dup:") and mem.startsWith(u8, link, hint) and link.len > hint.len and link[hint.len] == '#')) return .{ .parked = "Replacement body derives a different identity" };
    if (kind == .calendar) {
        const current = (try itemBody(arena, store, item)) orelse return .{ .parked = "Calendar body is unavailable" };
        try calendarCapabilities(arena, db, row.collection, item.seq, false, .update, current, body);
    }
    if (item.object != object) {
        try local.pin(db, object, 1);
        try db.run("UPDATE items SET object=?1,level=2 WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = item.id } });
        if (item.object) |old| try local.pin(db, old, -1);
        try local.clearDefiniteRefusals(db, item.id);
    }
    if (derived) |resource| try pim.writeSummary(db, item.id, resource) else try local.writeSummary(db, arena, item.id, body);
    return .{ .applied = item.seq };
}

fn scalar(db: Db, sql: []const u8) !i64 {
    const query = try db.prepare(sql, &.{});
    defer query.close();
    if (!try query.next()) return error.TestUnexpectedResult;
    return query.int(0);
}

fn verifyPins(db: Db) !void {
    try std.testing.expectEqual(@as(i64, 0), try scalar(
        db,
        "SELECT count(*) FROM objects o WHERE refcount<> " ++
            "(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+" ++
            "(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+" ++
            "(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)",
    ));
    const query = try db.prepare("PRAGMA foreign_key_check", &.{});
    defer query.close();
    try std.testing.expect(!try query.next());
}

test "native queue drain applies mail placements and flag deltas once, preserves submit and pins" {
    const io = std.testing.io;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ home, "store" });
    const path = try std.json.Stringify.valueAlloc(arena, root, .{});
    const document = try std.fmt.allocPrint(arena, "[accounts.fixture]\ndefault=true\npimdir.root={s}\nmessage.send.save-copy=false\n", .{path});
    const config: himalaya.config.Config = .{ .documents = &.{document}, .home = home };
    const store = try local.Store.fromConfig(config, arena, io, "fixture");
    _ = try store.initialize(arena);
    const inbox: local.Collection = .{ .source = "imap", .remote_id = "INBOX", .name = "INBOX", .role = "inbox" };
    {
        const owner = try store.acquireOwner(arena);
        defer owner.close();
        try owner.declare(arena, &.{
            inbox,
            .{ .source = "imap", .remote_id = "Archive", .name = "Archive", .role = "archive" },
            .{ .source = "imap", .remote_id = "Trash", .name = "Trash", .role = "trash" },
            .{ .source = "imap", .remote_id = "Drafts", .name = "Drafts", .role = "drafts" },
            .{ .source = "imap", .remote_id = "Sent", .name = "Sent", .role = "sent" },
        });
        try owner.recordImapEpoch(arena, "INBOX", 1);
        try std.testing.expect(try owner.importMail(arena, inbox, .{ .handle = "1", .flags = &.{}, .body = "From: First <first@example.invalid>\r\nMessage-ID: <first@example.invalid>\r\nSubject: First\r\n\r\nFirst body\r\n" }));
        try std.testing.expect(try owner.importMail(arena, inbox, .{ .handle = "2", .flags = &.{}, .body = "From: second@example.invalid\r\nMessage-ID: <second@example.invalid>\r\nSubject: Second\r\n\r\nSecond body\r\n" }));
    }
    const producer = try config.client(arena, io, "fixture");
    const items = try producer.envelopes(arena, "inbox", 10, 0);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    var first: i64 = 0;
    var second: i64 = 0;
    for (items) |item| {
        if (mem.eql(u8, item.subject, "First")) first = try std.fmt.parseInt(i64, item.id, 10) else second = try std.fmt.parseInt(i64, item.id, 10);
    }
    try std.testing.expect(first > 0 and second > 0);
    const flagged = try producer.flag(arena, "inbox", &.{first}, &.{"Flagged"}, .add);
    try std.testing.expectEqual(@as(usize, 1), flagged.items.len);
    // A different remote flag lands after the producer read its base.
    {
        const owner = try store.acquireOwner(arena);
        defer owner.close();
        try std.testing.expect(!try owner.importMail(arena, inbox, .{ .handle = "1", .flags = &.{"\\Seen"} }));
    }
    _ = try producer.refile(arena, "inbox", "archive", &.{first}, true);
    _ = try producer.refile(arena, "inbox", "trash", &.{first}, false);
    _ = try producer.delete(arena, "inbox", &.{second});
    _ = try producer.add(arena, "drafts", &.{"Draft"}, "From: fixture@example.invalid\r\nMessage-ID: <draft@example.invalid>\r\nSubject: Draft\r\n\r\nDraft body\r\n");
    const sent = try producer.send(arena, "From: fixture@example.invalid\r\nTo: recipient@example.invalid\r\nMessage-ID: <send@example.invalid>\r\nSubject: Send\r\n\r\nSend body\r\n");

    const first_pass = try drainAccount(std.testing.allocator, arena, io, config, "fixture");
    try std.testing.expectEqual(@as(usize, 5), first_pass.applied);
    try std.testing.expectEqual(@as(usize, 1), first_pass.skipped);
    try std.testing.expectEqual(@as(usize, 0), first_pass.parked);
    try std.testing.expectEqual(@as(usize, 0), (try producer.envelopes(arena, "inbox", 10, 0)).len);
    const archived = try producer.envelopes(arena, "archive", 10, 0);
    try std.testing.expectEqual(@as(usize, 1), archived.len);
    try std.testing.expect(himalaya.mail.hasFlag(archived[0].flags, "\\Seen"));
    try std.testing.expect(himalaya.mail.hasFlag(archived[0].flags, "\\Flagged"));
    try std.testing.expectEqual(@as(usize, 2), (try producer.envelopes(arena, "trash", 10, 0)).len);
    try std.testing.expectEqual(@as(usize, 1), (try producer.envelopes(arena, "drafts", 10, 0)).len);
    const submitted = try producer.queueRow(arena, sent.handle);
    try std.testing.expectEqualStrings("submit", submitted.kind);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try std.testing.expectEqual(@as(i64, 5), try scalar(db, "SELECT count(*) FROM receipts"));
        try std.testing.expectEqual(@as(i64, 4), try scalar(db, "SELECT count(*) FROM bindings WHERE base_present=0"));
        try std.testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM queue"));
        try verifyPins(db);
    }
    // Remove an unsent placement: it is retained without a phantom create.
    _ = try producer.delete(arena, "trash", &.{second});
    const removed = try drainAccount(std.testing.allocator, arena, io, config, "fixture");
    try std.testing.expectEqual(@as(usize, 1), removed.applied);
    const repeat = try drainAccount(std.testing.allocator, arena, io, config, "fixture");
    try std.testing.expectEqual(@as(usize, 0), repeat.applied);
    try std.testing.expectEqual(@as(usize, 1), repeat.skipped);
    const db = try store.open(arena, false);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 6), try scalar(db, "SELECT count(*) FROM receipts"));
    try std.testing.expectEqual(@as(i64, 3), try scalar(db, "SELECT count(*) FROM bindings WHERE base_present=0"));
    try verifyPins(db);
}

test "native queue preserves future versions, parks malformed rows, and acknowledges stale flags" {
    const io = std.testing.io;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "store" });
    const store: local.Store = .{ .io = io, .root = root, .account = "fixture" };
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    const inbox: local.Collection = .{ .source = "imap", .remote_id = "INBOX", .name = "INBOX", .role = "inbox" };
    try owner.declare(arena, &.{inbox});
    try owner.recordImapEpoch(arena, "INBOX", 1);
    try std.testing.expect(try owner.importMail(arena, inbox, .{ .handle = "1", .flags = &.{}, .body = "From: test@example.invalid\r\nMessage-ID: <removed@example.invalid>\r\n\r\nRemoved elsewhere\r\n" }));
    try std.testing.expectEqual(@as(usize, 1), try owner.completeSnapshot(arena, inbox, &.{}));
    const future = "{\"v\":2,\"seq\":1,\"future\":true}";
    {
        const db = try store.open(arena, true);
        defer db.close();
        for ([_][]const u8{ future, "{\"v\":1,\"seq\":1,\"flags\":[7]}", "{\"v\":1,\"seq\":1,\"flags\":[\"\\\\Seen\"]}" }) |payload| {
            try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'test','fixture/imap/INBOX','set-flags',?1)", &.{.{ .text = payload }});
        }
    }
    const report = try drain(std.testing.allocator, arena, owner);
    try std.testing.expectEqual(@as(usize, 1), report.applied);
    try std.testing.expectEqual(@as(usize, 1), report.parked);
    try std.testing.expectEqual(@as(usize, 1), report.skipped);
    const db = try store.open(arena, false);
    defer db.close();
    const pending = try db.prepare("SELECT payload,attempts,error FROM queue ORDER BY id", &.{});
    defer pending.close();
    try std.testing.expect(try pending.next());
    try std.testing.expectEqualStrings(future, try pending.text(arena, 0));
    try std.testing.expectEqual(@as(i64, 0), pending.int(1));
    try std.testing.expect((try pending.optionalText(arena, 2)) == null);
    try std.testing.expect(try pending.next());
    try std.testing.expectEqual(@as(i64, 1), pending.int(1));
    try std.testing.expect((try pending.optionalText(arena, 2)) != null);
    try std.testing.expect(!try pending.next());
    try std.testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM receipts"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM items WHERE deleted=1 AND retained_at IS NOT NULL"));
    try verifyPins(db);
}
