//! Shared reconciliation state for the native mail connectors. A provisional
//! create is held before a non-idempotent remote operation and landed only
//! after the server identifies the accepted placement.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Db = himalaya.db.Db;

pub const Pending = struct {
    item: i64,
    link: []const u8,
    handle: []const u8,
    deleted: bool,
    conflicted: bool,
    known: bool,
    flags: local.Flags,
    base_present: bool,
    base_known: bool,
    base_flags: local.Flags,
    hash: ?[]const u8,
    base_hash: ?[]const u8,
    refusal: ?[]const u8,
    base_revision: ?[]const u8 = null,
    date: ?[]const u8 = null,
};

pub fn permitsPimWrite(owner: local.Owner, collection: local.Collection, pending_item: Pending) bool {
    const mutation: local.source_policy.Mutation = if (pending_item.deleted) .delete else if (!pending_item.base_present) .create else .update;
    return owner.store.permits(collection, mutation);
}

pub fn stageLacking(owner: local.Owner, arena: Allocator, collection: local.Collection) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    const id = try store.collectionId(arena, collection.source, collection.remote_id);
    const source = try store.sourceId(arena, collection.source);
    try db.run(
        "INSERT INTO bindings(item,collection,source,handle) SELECT i.id,i.collection,?2,char(1)||i.link_id FROM items i " ++
            "WHERE i.collection=?1 AND i.lacks=1 AND i.deleted=0 AND i.conflicted=0 AND NOT EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id AND b.source=?2)",
        &.{ .{ .text = id }, .{ .text = source } },
    );
}

pub fn pending(owner: local.Owner, arena: Allocator, collection: local.Collection) ![]Pending {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare(
        "SELECT i.id,i.link_id,b.handle,i.deleted,i.conflicted OR b.conflicted,i.flags_known,i.marks,i.keywords,b.base_present,b.base_flags_known,b.base_marks,b.base_keywords,o.hash,base.hash,b.refusal,b.base_revision,s.date " ++
            "FROM bindings b JOIN items i ON i.id=b.item LEFT JOIN objects o ON o.id=i.object LEFT JOIN objects base ON base.id=b.base_object LEFT JOIN summary s ON s.item=i.id " ++
            "WHERE b.collection=?1 AND b.source=?2 AND b.owes=1 ORDER BY i.seq",
        &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) } },
    );
    defer query.close();
    var result: std.ArrayList(Pending) = .empty;
    while (try query.next()) try result.append(arena, .{
        .item = query.int(0),
        .link = try query.text(arena, 1),
        .handle = try query.text(arena, 2),
        .deleted = query.int(3) != 0,
        .conflicted = query.int(4) != 0,
        .known = query.int(5) != 0,
        .flags = .{ .marks = query.int(6), .keywords = try query.text(arena, 7) },
        .base_present = query.int(8) != 0,
        .base_known = query.int(9) != 0,
        .base_flags = .{ .marks = query.int(10), .keywords = try query.text(arena, 11) },
        .hash = try query.optionalText(arena, 12),
        .base_hash = try query.optionalText(arena, 13),
        .refusal = try query.optionalText(arena, 14),
        .base_revision = try query.optionalText(arena, 15),
        .date = try query.optionalText(arena, 16),
    });
    return result.toOwnedSlice(arena);
}

pub const Origin = struct {
    item: i64,
    link: []const u8,
    collection: []const u8,
    handle: []const u8,
    deleted: bool,
    flags: ?local.Flags,
};

pub fn origin(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending) !?Origin {
    return findOrigin(owner, arena, collection, item, false);
}

pub fn graphOrigin(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending) !?Origin {
    return findOrigin(owner, arena, collection, item, true);
}

fn findOrigin(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending, prefer_deleted: bool) !?Origin {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    // The minted-over-provisional identity is the canonical pimdir copy key.
    const query = try db.prepare(
        "SELECT b.collection,b.handle,b.base_flags_known,b.base_marks,b.base_keywords,i.id,i.link_id,i.deleted FROM items i JOIN bindings b ON b.item=i.id " ++
            "WHERE (i.link_id=?1 OR 'dup:'||i.link_id||'#'||char(1)||i.link_id=?1) AND b.source=?2 AND b.collection<>?3 AND b.base_present=1 " ++
            "AND substr(b.handle,1,1)<>char(1) AND (?4 IS NULL OR b.base_object=(SELECT id FROM objects WHERE hash=?4)) " ++
            "ORDER BY CASE WHEN ?5 THEN i.deleted ELSE 0 END DESC,i.link_id<>?1,b.collection LIMIT 1",
        &.{ .{ .text = item.link }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, if (item.hash) |hash| .{ .text = hash } else .null_value, .{ .integer = @intFromBool(prefer_deleted) } },
    );
    defer query.close();
    if (!try query.next()) return null;
    return .{
        .item = query.int(5),
        .link = try query.text(arena, 6),
        .collection = try query.text(arena, 0),
        .handle = try query.text(arena, 1),
        .deleted = query.int(7) != 0,
        .flags = if (query.int(2) != 0) .{ .marks = query.int(3), .keywords = try query.text(arena, 4) } else null,
    };
}

/// Copy other pending destinations before using Graph's atomic move on
/// the final destination. The original remote handle must remain usable
/// until all requested copies have been made.
pub fn hasOtherDestination(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending, source_origin: Origin) !bool {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare(
        "SELECT 1 FROM items i JOIN bindings b ON b.item=i.id JOIN collections c ON c.id=i.collection " ++
            "WHERE c.account=?1 AND b.source=?2 AND i.id<>?3 AND i.deleted=0 AND b.base_present=0 " ++
            "AND (i.link_id=?4 OR i.link_id='dup:'||?4||'#'||char(1)||?4) LIMIT 1",
        &.{ .{ .text = store.account }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .integer = item.item }, .{ .text = source_origin.link } },
    );
    defer query.close();
    return query.next();
}

/// Never delete a move's source before the destination is confirmed.
pub fn hasPendingDestination(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending) !bool {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare(
        "SELECT 1 FROM items i JOIN bindings b ON b.item=i.id JOIN collections c ON c.id=i.collection " ++
            "WHERE c.account=?1 AND i.collection<>?2 AND i.deleted=0 AND (i.link_id=?3 OR i.link_id='dup:'||?3||'#'||char(1)||?3) " ++
            "AND (b.base_present=0 OR substr(b.handle,1,1)=char(1)) LIMIT 1",
        &.{ .{ .text = store.account }, .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = item.link } },
    );
    defer query.close();
    return query.next();
}

/// Preserve an uncertain delivery across process death. A definitive command
/// rejection clears the hold; a listing can land a successfully received
/// identical body without sending it twice.
pub fn beginDelivery(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.run(
        "UPDATE bindings SET refusal='unconfirmed: remote creation may have been accepted',refused_key=lower(hex(randomblob(8))),refused_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') " ++
            "WHERE item=?1 AND source=?2 AND base_present=0 AND refusal IS NULL",
        &.{ .{ .integer = item.item }, .{ .text = try store.sourceId(arena, collection.source) } },
    );
    if (db.changes() != 1) return error.DeliveryAlreadyPending;
}

pub fn rejectDelivery(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.run("UPDATE bindings SET refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?1 AND source=?2 AND base_present=0 AND refusal LIKE 'unconfirmed:%'", &.{ .{ .integer = item.item }, .{ .text = try store.sourceId(arena, collection.source) } });
}

/// Record a definitive refusal on the placement while keeping the local
/// action's desired state and body available for a later user edit.
pub fn refuse(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending, reason: []const u8) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.run(
        "UPDATE bindings SET refusal=?3,refused_key=lower(hex(randomblob(8))),refused_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE item=?1 AND source=?2",
        &.{ .{ .integer = item.item }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .text = reason } },
    );
    if (db.changes() != 1) return error.BindingNotFound;
}

/// The tagged response assigned a real handle. Transfer the two base pins
/// and keep any local flag changes owed until they are confirmed remotely.
pub fn land(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending, handle: []const u8, flags: ?local.Flags) !void {
    try landConfirmed(owner, arena, collection, item, handle, flags, null, false, null);
}

/// Graph can move a message and return its new handle in one request.
/// Confirm the destination and retire the old binding in the same commit.
pub fn landGraph(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending, handle: []const u8, flags: ?local.Flags, moved: ?Origin) !void {
    const io = owner.store.io;
    const protection = Io.swapCancelProtection(io, .blocked);
    defer _ = Io.swapCancelProtection(io, protection);
    try landConfirmed(owner, arena, collection, item, handle, flags, moved, true, null);
}

/// A confirmed import can have been normalized, or Gmail may have returned
/// an existing message. Pin the actual observed bytes with the returned
/// identity, preserving a divergent local body in the same transaction.
pub fn landObserved(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending, handle: []const u8, flags: local.Flags, body: []const u8) !void {
    const lock = try owner.store.lock(arena, "objects.lock", .shared, false);
    defer lock.close(owner.store.io);
    try landConfirmed(owner, arena, collection, item, handle, flags, null, false, body);
}

fn landConfirmed(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending, handle: []const u8, flags: ?local.Flags, moved: ?Origin, graph: bool, observed_body: ?[]const u8) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const source = try store.sourceId(arena, collection.source);
    const query = try db.prepare("SELECT coalesce(i.object,0),coalesce(b.base_object,0),coalesce(b.shared_object,0) FROM items i JOIN bindings b ON b.item=i.id WHERE i.id=?1 AND b.source=?2 AND b.base_present=0", &.{ .{ .integer = item.item }, .{ .text = source } });
    defer query.close();
    if (!try query.next()) return error.DeliveryAlreadyPending;
    const object = query.int(0);
    const old_base = query.int(1);
    const old_shared = query.int(2);
    if (old_base != 0 or (old_shared != 0 and old_shared != object)) return error.InvalidDeliveryBase;
    const remote = flags orelse local.Flags{ .marks = 0, .keywords = "" };
    try db.run(
        "UPDATE bindings SET handle=?1,base_present=1,base_flags_known=?2,base_marks=?3,base_keywords=?4,base_object=?5,shared_object=?5,refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?6 AND source=?7",
        &.{ .{ .text = handle }, .{ .integer = @intFromBool(flags != null) }, .{ .integer = remote.marks }, .{ .text = remote.keywords }, if (object != 0) .{ .integer = object } else .null_value, .{ .integer = item.item }, .{ .text = source } },
    );
    if (object != 0) try local.pin(db, object, if (old_shared == 0) 2 else 1);
    if (observed_body) |body| {
        const hash = himalaya.mail.hash(body);
        const observed = try local.publishBody(store, db, arena, body, &hash);
        if (observed != object) {
            // The provider's id is known, but the content is different.
            // Keep both versions and forbid replay of this accepted import.
            try local.pin(db, observed, 1);
            try db.run("UPDATE bindings SET conflicted=1,conflict_object=?1 WHERE item=?2 AND source=?3", &.{ .{ .integer = observed }, .{ .integer = item.item }, .{ .text = source } });
        }
    }
    // Graph assigns the Draft flag based on the server's placement. Keep
    // other local flags owed, but agree with the server-controlled bit.
    if (graph and flags != null) {
        try db.run("UPDATE items SET marks=(marks&~8)|(?1&8) WHERE id=?2 AND flags_known=1", &.{ .{ .integer = remote.marks }, .{ .integer = item.item } });
    }
    if (moved) |previous| _ = try local.dropBinding(db, previous.item, source);
    try db.exec("COMMIT;");
}

/// An acknowledged expunge (or a confirmed absence) retires one binding.
pub fn removed(owner: local.Owner, arena: Allocator, collection: local.Collection, item: Pending) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    _ = try local.dropBinding(db, item.item, try store.sourceId(arena, collection.source));
    try db.exec("COMMIT;");
}
