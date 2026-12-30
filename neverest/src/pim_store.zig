//! Native pimdir contact/calendar resource import and revision tracking.
//! The owner holds the cross-process lock across connector operations, and
//! each body, summary, binding and reference count commits together.
const std = @import("std");
const himalaya = @import("himalaya");
const placements = @import("placements.zig");
const local = @import("store.zig");
const format = @import("pim_format.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Db = himalaya.db.Db;
const Value = himalaya.db.Value;

pub const Remote = struct {
    handle: []const u8,
    revision: ?[]const u8 = null,
    body: []const u8,
};

pub const Report = struct {
    received: usize = 0,
    updated: usize = 0,
    unchanged: usize = 0,
    removed: usize = 0,
    conflicted: usize = 0,
    collections_removed: usize = 0,
    collections_held: usize = 0,

    pub fn merge(self: *Report, other: Report) void {
        self.received += other.received;
        self.updated += other.updated;
        self.unchanged += other.unchanged;
        self.removed += other.removed;
        self.conflicted += other.conflicted;
        self.collections_removed += other.collections_removed;
        self.collections_held += other.collections_held;
    }

    pub fn note(self: *Report, change: Change) void {
        switch (change) {
            .received => self.received += 1,
            .updated => self.updated += 1,
            .unchanged => self.unchanged += 1,
            .conflicted => self.conflicted += 1,
        }
    }
};

pub const Change = enum { received, updated, unchanged, conflicted };

/// Settle a confirmed remote mutation against the exact local bytes used
/// in its request. The owner lock excludes other queue consumers.
pub fn accept(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, handle: []const u8, revision: ?[]const u8) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const source = try store.sourceId(arena, collection.source);
    const query = try db.prepare("SELECT i.object,coalesce(b.base_object,0),coalesce(b.shared_object,0),coalesce(b.conflict_object,0) FROM items i JOIN bindings b ON b.item=i.id JOIN objects o ON o.id=i.object WHERE i.id=?1 AND b.source=?2 AND o.hash=?3", &.{ .{ .integer = pending.item }, .{ .text = source }, optional(pending.hash) });
    defer query.close();
    if (!try query.next()) return error.BindingChanged;
    const object = query.int(0);
    for ([_]i64{ query.int(1), query.int(2) }) |old| {
        if (old == object) continue;
        if (old != 0) try local.pin(db, old, -1);
        try local.pin(db, object, 1);
    }
    if (query.int(3) != 0) try local.pin(db, query.int(3), -1);
    try db.run("UPDATE bindings SET handle=?1,base_present=1,base_flags_known=0,base_marks=0,base_keywords='',base_object=?2,shared_object=?2,base_revision=?3,conflicted=0,conflict_object=NULL,conflict_revision=NULL,refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?4 AND source=?5", &.{ .{ .text = handle }, .{ .integer = object }, optional(revision), .{ .integer = pending.item }, .{ .text = source } });
    try db.exec("COMMIT;");
}

/// Reserve the idempotent resource address and the uploaded body in one
/// durable commit before any network write. A later GET can prove delivery.
pub fn reserve(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, handle: []const u8) !void {
    return reserveKey(owner, arena, collection, pending, handle, null);
}

pub fn reserveKey(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, handle: []const u8, key: ?[]const u8) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const source = try store.sourceId(arena, collection.source);
    const query = try db.prepare("SELECT i.object,coalesce(b.shared_object,0) FROM items i JOIN bindings b ON b.item=i.id JOIN objects o ON o.id=i.object WHERE i.id=?1 AND b.source=?2 AND b.base_present=0 AND b.conflicted=0 AND i.deleted=0 AND o.hash=?3", &.{ .{ .integer = pending.item }, .{ .text = source }, optional(pending.hash) });
    defer query.close();
    if (!try query.next()) return error.BindingChanged;
    const object = query.int(0);
    const previous = query.int(1);
    if (previous != object) {
        if (previous != 0) try local.pin(db, previous, -1);
        try local.pin(db, object, 1);
    }
    try db.run("UPDATE bindings SET handle=?1,shared_object=?2,refusal='unconfirmed: remote creation may have been accepted',refused_key=coalesce(?5,lower(hex(randomblob(8)))),refused_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE item=?3 AND source=?4", &.{ .{ .text = handle }, .{ .integer = object }, .{ .integer = pending.item }, .{ .text = source }, optional(key) });
    try db.exec("COMMIT;");
}

pub const Reservation = struct { item: i64, hash: []const u8, base_hash: ?[]const u8 = null };

/// Correlate a server-assigned resource with a reserved POST by its private
/// creation key. A UID alone cannot distinguish copies of the same contact.
pub fn findReservation(owner: local.Owner, arena: Allocator, collection: local.Collection, key: []const u8) !?Reservation {
    return findReserved(owner, arena, collection, key, true);
}

pub fn findReservedHandle(owner: local.Owner, arena: Allocator, collection: local.Collection, handle: []const u8) !?Reservation {
    return findReserved(owner, arena, collection, handle, false);
}

fn findReserved(owner: local.Owner, arena: Allocator, collection: local.Collection, identity: []const u8, is_key: bool) !?Reservation {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare("SELECT b.item,o.hash FROM bindings b JOIN objects o ON o.id=b.shared_object WHERE b.collection=?1 AND b.source=?2 AND b.base_present=0 AND b.refusal LIKE 'unconfirmed:%' AND (CASE WHEN ?4 THEN b.refused_key ELSE b.handle END)=?3 AND (NOT ?4 OR substr(b.handle,1,1)=char(1))", &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .text = identity }, .{ .integer = @intFromBool(is_key) } });
    defer query.close();
    if (!try query.next()) return null;
    const result: Reservation = .{ .item = query.int(0), .hash = try query.text(arena, 1) };
    if (try query.next()) return error.DuplicateCreationKey;
    return result;
}

/// A provider may canonicalize an update and then lose its HTTP response.
/// Check only placements with an actual outstanding body edit for semantic
/// convergence when the next pull obtains a different remote revision.
pub fn findPendingEdit(owner: local.Owner, arena: Allocator, collection: local.Collection, handle: []const u8) !?Reservation {
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare("SELECT b.item,o.hash,base.hash FROM bindings b JOIN items i ON i.id=b.item JOIN objects o ON o.id=i.object LEFT JOIN objects base ON base.id=b.base_object WHERE b.collection=?1 AND b.source=?2 AND b.handle=?3 AND b.base_present=1 AND b.owes=1 AND i.deleted=0 AND i.object<>b.base_object", &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .text = handle } });
    defer query.close();
    return if (try query.next()) .{ .item = query.int(0), .hash = try query.text(arena, 1), .base_hash = try query.optionalText(arena, 2) } else null;
}

pub fn rememberHandle(owner: local.Owner, arena: Allocator, collection: local.Collection, item: i64, handle: []const u8) !void {
    if (handle.len == 0 or handle[0] == 1 or mem.findScalar(u8, handle, 0) != null) return error.InvalidPimResource;
    const protection = Io.swapCancelProtection(owner.store.io, .blocked);
    defer _ = Io.swapCancelProtection(owner.store.io, protection);
    const db = try owner.store.open(arena, true);
    defer db.close();
    try db.run("UPDATE bindings SET handle=?1 WHERE item=?2 AND source=?3 AND base_present=0 AND refusal LIKE 'unconfirmed:%'", &.{ .{ .text = handle }, .{ .integer = item }, .{ .text = try owner.store.sourceId(arena, collection.source) } });
    if (db.changes() != 1) return error.BindingChanged;
}

/// Confirm a server-issued identity and the server's canonical projection.
/// If the projection lost data, retain both versions with a conflict. If a
/// newer local edit arrived after a reserved upload, keep it owed.
pub fn confirmProjected(owner: local.Owner, arena: Allocator, collection: local.Collection, reservation: Reservation, remote: Remote, matches: bool) !Change {
    if (remote.handle.len == 0 or remote.handle[0] == 1 or mem.findScalar(u8, remote.handle, 0) != null) return error.InvalidPimResource;
    if (remote.body.len == 0 or remote.body.len > himalaya.mail.max_message_bytes) return error.InvalidPimResource;
    const store = owner.store;
    const lock = try store.lock(arena, "objects.lock", .shared, false);
    defer lock.close(store.io);
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const source = try store.sourceId(arena, collection.source);
    const query = try db.prepare("SELECT coalesce(i.object,0),coalesce(b.base_object,0),coalesce(b.shared_object,0),coalesce(b.conflict_object,0),o.id,b.base_present FROM items i JOIN bindings b ON b.item=i.id JOIN objects o ON o.hash=?3 WHERE i.id=?1 AND b.source=?2 AND (i.object=o.id OR b.shared_object=o.id)", &.{ .{ .integer = reservation.item }, .{ .text = source }, .{ .text = reservation.hash } });
    defer query.close();
    if (!try query.next()) return error.BindingChanged;
    const current = query.int(0);
    const base = query.int(1);
    const shared = query.int(2);
    const conflict = query.int(3);
    const sent = query.int(4);
    const creation = query.int(5) == 0;
    const hash = himalaya.mail.hash(remote.body);
    const object = try local.publishBody(store, db, arena, remote.body, &hash);
    if (!matches) {
        const preserved_base = if (base == 0) sent else base;
        if (base == 0) try local.pin(db, preserved_base, 1);
        if (conflict != object) {
            if (conflict != 0) try local.pin(db, conflict, -1);
            try local.pin(db, object, 1);
        }
        try db.run("UPDATE bindings SET handle=?1,base_present=1,base_object=?2,conflicted=1,conflict_object=?3,conflict_revision=?4,refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?5 AND source=?6", &.{ .{ .text = remote.handle }, .{ .integer = preserved_base }, .{ .integer = object }, optional(remote.revision), .{ .integer = reservation.item }, .{ .text = source } });
        try db.exec("COMMIT;");
        return .conflicted;
    }
    for ([_]i64{ base, shared }) |old| {
        if (old == object) continue;
        if (old != 0) try local.pin(db, old, -1);
        try local.pin(db, object, 1);
    }
    if (conflict != 0) try local.pin(db, conflict, -1);
    if (current == sent and current != object) {
        try local.pin(db, current, -1);
        try local.pin(db, object, 1);
        try db.run("UPDATE items SET object=?1,level=2 WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = reservation.item } });
        try writeSummary(db, reservation.item, try derive(arena, store.io, collection.kind, remote.body));
    }
    try db.run("UPDATE bindings SET handle=?1,base_present=1,base_flags_known=0,base_marks=0,base_keywords='',base_object=?2,shared_object=?2,base_revision=?3,conflicted=0,conflict_object=NULL,conflict_revision=NULL,refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?4 AND source=?5", &.{ .{ .text = remote.handle }, .{ .integer = object }, optional(remote.revision), .{ .integer = reservation.item }, .{ .text = source } });
    try db.exec("COMMIT;");
    return if (creation) .received else .updated;
}

/// A definite rejection of a create releases its reservation. A later
/// user edit can try a new create, and a removal just cancels it locally.
pub fn rejectCreate(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, reason: []const u8) !void {
    return releaseCreate(owner, arena, collection, pending, reason);
}

pub fn releaseCreate(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, reason: ?[]const u8) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const source = try store.sourceId(arena, collection.source);
    const query = try db.prepare("SELECT coalesce(b.shared_object,0) FROM bindings b WHERE b.item=?1 AND b.source=?2 AND b.base_present=0", &.{ .{ .integer = pending.item }, .{ .text = source } });
    defer query.close();
    if (!try query.next()) return error.BindingChanged;
    if (query.int(0) != 0) try local.pin(db, query.int(0), -1);
    try db.run("UPDATE bindings SET handle=char(1)||?1,shared_object=NULL,refusal=?2,refused_key=CASE WHEN ?2 IS NOT NULL THEN lower(hex(randomblob(8))) END,refused_at=CASE WHEN ?2 IS NOT NULL THEN strftime('%Y-%m-%dT%H:%M:%fZ','now') END WHERE item=?3 AND source=?4", &.{ .{ .text = pending.link }, optional(reason), .{ .integer = pending.item }, .{ .text = source } });
    try db.exec("COMMIT;");
}

/// A revision means the same remote version only if its body is hydrated.
/// A conflict with that exact revision is also already preserved.
pub fn needsBody(owner: local.Owner, arena: Allocator, collection: local.Collection, handle: []const u8, revision: ?[]const u8) !bool {
    const value = revision orelse return true;
    if (value.len == 0) return true;
    const store = owner.store;
    const db = try store.open(arena, false);
    defer db.close();
    const query = try db.prepare(
        "SELECT (i.object IS NOT NULL AND b.base_object IS NOT NULL AND b.base_present=1 AND b.base_revision=?4 AND b.conflicted=0) " ++
            "OR (b.conflicted=1 AND b.conflict_object IS NOT NULL AND b.conflict_revision=?4) FROM bindings b JOIN items i ON i.id=b.item " ++
            "WHERE b.collection=?1 AND b.source=?2 AND b.handle=?3",
        &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .text = handle }, .{ .text = value } },
    );
    defer query.close();
    return !(try query.next() and query.int(0) != 0);
}

pub fn derive(arena: Allocator, io: Io, kind: local.Kind, body: []const u8) !format.Derived {
    const result = switch (kind) {
        .contact => format.deriveCard(arena, body),
        .calendar => format.deriveCalendar(arena, io, body),
        .mail => return error.InvalidPimKind,
    };
    // Keep even a malformed remote resource as a raw object. It must not
    // abort an otherwise valid folder delta or cause deletion of its peers.
    return result catch |err| switch (err) {
        error.InvalidPimDocument => .{ .link = try format.linkKey(arena, null, body) },
        else => return err,
    };
}

pub fn import(owner: local.Owner, arena: Allocator, collection: local.Collection, remote: Remote) !Change {
    if (collection.kind == .mail or remote.handle.len == 0 or remote.handle[0] == 1 or mem.findScalar(u8, remote.handle, 0) != null) return error.InvalidPimResource;
    if (remote.body.len == 0 or remote.body.len > himalaya.mail.max_message_bytes) return error.InvalidPimResource;
    const store = owner.store;
    const derived = try derive(arena, store.io, collection.kind, remote.body);
    const hash = himalaya.mail.hash(remote.body);
    const collection_id = try store.collectionId(arena, collection.source, collection.remote_id);
    const source = try store.sourceId(arena, collection.source);
    const lock = try store.lock(arena, "objects.lock", .shared, false);
    defer lock.close(store.io);
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const object = try local.publishBody(store, db, arena, remote.body, &hash);
    const result = try applyResource(store, collection, db, arena, collection_id, source, remote, derived, object);
    try db.exec("UPDATE store_meta SET sync_version='sync-v1' WHERE id=1 AND sync_version IS NULL; COMMIT;");
    return result;
}

fn equivalentLines(left: []const u8, right: []const u8) bool {
    var a: usize = 0;
    var b: usize = 0;
    while (a < left.len and b < right.len) {
        if (left[a] == '\r' and a + 1 < left.len and left[a + 1] == '\n') a += 1;
        if (right[b] == '\r' and b + 1 < right.len and right[b + 1] == '\n') b += 1;
        if (left[a] != right[b]) return false;
        a += 1;
        b += 1;
    }
    return a == left.len and b == right.len;
}

fn equivalent(store: local.Store, arena: Allocator, db: Db, normalize_lines: bool, old: i64, object: i64, remote: []const u8) !bool {
    if (old == object) return true;
    if (old == 0 or !normalize_lines) return false;
    const query = try db.prepare("SELECT hash FROM objects WHERE id=?1", &.{.{ .integer = old }});
    defer query.close();
    if (!try query.next()) return error.InvalidPimResource;
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    return equivalentLines(try producer.readObject(arena, try query.text(arena, 0)), remote);
}

fn applyResource(store: local.Store, collection: local.Collection, db: Db, arena: Allocator, collection_id: []const u8, source: []const u8, remote: Remote, derived: format.Derived, object: i64) !Change {
    const binding = try db.prepare(
        "SELECT i.id,coalesce(i.object,0),coalesce(b.base_object,0),coalesce(b.shared_object,0),coalesce(b.conflict_object,0)," ++
            "i.conflicted,b.conflicted,EXISTS(SELECT 1 FROM bindings other WHERE other.item=i.id AND other.source<>b.source),i.deleted,b.base_present " ++
            "FROM bindings b JOIN items i ON i.id=b.item WHERE b.collection=?1 AND b.source=?2 AND b.handle=?3",
        &.{ .{ .text = collection_id }, .{ .text = source }, .{ .text = remote.handle } },
    );
    defer binding.close();
    if (try binding.next()) {
        const item = binding.int(0);
        const held: local.BodyBases = .{
            .current = binding.int(1),
            .base = binding.int(2),
            .shared = binding.int(3),
            .conflict = binding.int(4),
            .cross_source = binding.int(5) != 0 or binding.int(7) != 0,
            .local_deleted = binding.int(8) != 0,
        };
        // A deterministic remote create may have succeeded before we received
        // its response. Its reserved body is the evidence of that operation.
        const normalize_lines = mem.eql(u8, collection.source, "carddav") or mem.eql(u8, collection.source, "caldav");
        if (binding.int(9) == 0 and try equivalent(store, arena, db, normalize_lines, held.shared, object, remote.body)) {
            // The confirmed upload may have had its line endings normalized.
            // Preserve a newer local edit if one arrived after the upload.
            if (held.current == held.shared and held.current != object) {
                try local.pin(db, held.current, -1);
                try local.pin(db, object, 1);
                try db.run("UPDATE items SET object=?1 WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = item } });
            }
            if (held.shared != object) try local.pin(db, held.shared, -1);
            try local.pin(db, object, if (held.shared == object) 1 else 2);
            if (held.conflict != 0) try local.pin(db, held.conflict, -1);
            try db.run("UPDATE bindings SET base_present=1,base_flags_known=0,base_marks=0,base_keywords='',base_object=?1,shared_object=?1,base_revision=?4,conflicted=0,conflict_object=NULL,conflict_revision=NULL,refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?2 AND source=?3", &.{ .{ .integer = object }, .{ .integer = item }, .{ .text = source }, optional(remote.revision) });
            return .updated;
        }
        if (held.current != 0 and try equivalent(store, arena, db, normalize_lines, held.base, object, remote.body)) {
            // Remote body did not change, although its etag may have.
            // A former remote content conflict can resolve by reverting.
            if (binding.int(6) != 0 and !held.cross_source) {
                if (held.conflict != 0) try local.pin(db, held.conflict, -1);
                try db.run("UPDATE bindings SET conflicted=0,conflict_object=NULL,conflict_revision=NULL WHERE item=?1 AND source=?2", &.{ .{ .integer = item }, .{ .text = source } });
            }
            try db.run("UPDATE bindings SET base_present=1,base_revision=?3 WHERE item=?1 AND source=?2", &.{ .{ .integer = item }, .{ .text = source }, optional(remote.revision) });
            return .unchanged;
        }
        if (!try local.reconcileBody(db, item, source, held, object, remote.revision)) return .conflicted;
        try db.run("UPDATE bindings SET base_flags_known=0,base_marks=0,base_keywords='',refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?1 AND source=?2", &.{ .{ .integer = item }, .{ .text = source } });
        try writeSummary(db, item, derived);
        return .updated;
    }
    return insertResource(db, arena, collection_id, source, remote, derived, object);
}

fn insertResource(db: Db, arena: Allocator, collection_id: []const u8, source: []const u8, remote: Remote, derived: format.Derived, object: i64) !Change {
    var link = derived.link;
    while (true) {
        const existing = try db.prepare(
            "SELECT i.id,coalesce(i.object,0),i.deleted,i.retained_at IS NOT NULL,i.conflicted," ++
                "EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id)," ++
                "EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id AND b.source=?3) " ++
                "FROM items i WHERE i.collection=?1 AND i.link_id=?2",
            &.{ .{ .text = collection_id }, .{ .text = link }, .{ .text = source } },
        );
        defer existing.close();
        if (try existing.next()) {
            const old_object = existing.int(1);
            const live = existing.int(2) == 0;
            const can_revive = !live and existing.int(3) != 0 and existing.int(5) == 0 and existing.int(4) == 0;
            const can_share = live and old_object == object and existing.int(6) == 0 and existing.int(4) == 0;
            if (can_revive or can_share) {
                const item = existing.int(0);
                if (old_object != object) {
                    if (old_object != 0) try local.pin(db, old_object, -1);
                    try local.pin(db, object, 1);
                }
                try db.run("UPDATE items SET object=?1,level=2,deleted=0,retained_at=NULL,retained_by=NULL WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = item } });
                try bind(db, item, collection_id, source, remote, object);
                try writeSummary(db, item, derived);
                return .received;
            }
            // The handle is the canonical mint suffix for vCard and
            // iCalendar identities, exactly as the storage format specifies.
            link = try std.fmt.allocPrint(arena, "dup:{s}#{s}", .{ link, remote.handle });
        } else break;
    }
    const seq = if (mem.startsWith(u8, link, "hash:") or mem.startsWith(u8, link, "dup:"))
        try local.allocateSequence(db)
    else
        try local.nextSequence(db, link, object);
    try db.run(
        "INSERT INTO items(collection,link_id,seq,flags_known,object,sort_key,level) VALUES(?1,?2,?3,1,?4,?5,2)",
        &.{ .{ .text = collection_id }, .{ .text = link }, .{ .integer = seq }, .{ .integer = object }, .{ .text = derived.sort_key } },
    );
    const item = db.lastRow();
    try local.pin(db, object, 1);
    try bind(db, item, collection_id, source, remote, object);
    try writeSummary(db, item, derived);
    return .received;
}

fn bind(db: Db, item: i64, collection: []const u8, source: []const u8, remote: Remote, object: i64) !void {
    try db.run(
        "INSERT INTO bindings(item,collection,source,handle,base_present,base_object,shared_object,base_revision) VALUES(?1,?2,?3,?4,1,?5,?5,?6)",
        &.{ .{ .integer = item }, .{ .text = collection }, .{ .text = source }, .{ .text = remote.handle }, .{ .integer = object }, optional(remote.revision) },
    );
    try local.pin(db, object, 2);
}

pub fn writeSummary(db: Db, item: i64, derived: format.Derived) !void {
    try db.run("UPDATE items SET sort_key=?1 WHERE id=?2", &.{ .{ .text = derived.sort_key }, .{ .integer = item } });
    try db.run("DELETE FROM summary_value WHERE item=?1", &.{.{ .integer = item }});
    try db.run("DELETE FROM summary WHERE item=?1", &.{.{ .integer = item }});
    const summary = derived.summary orelse return;
    try db.run(
        "INSERT INTO summary(item,component,uid,title,card_kind,org,location,dtstart,dtstart_tzid,dtstart_value,dtend,recurring,until,due,due_tzid,due_value,status,completed,percent,priority,parent,mid,created) " ++
            "VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,?23)",
        &.{
            .{ .integer = item },
            .{ .text = @tagName(summary.component) },
            optional(summary.uid),
            .{ .text = summary.title },
            optional(summary.card_kind),
            optional(summary.org),
            optional(summary.location),
            optional(if (summary.dtstart) |date| date.value else null),
            optional(if (summary.dtstart) |date| date.tzid else null),
            optional(if (summary.dtstart) |date| date.valueType() else null),
            optional(summary.dtend),
            if (summary.recurring) |recurring| .{ .integer = @intFromBool(recurring) } else .null_value,
            optional(summary.until),
            optional(if (summary.due) |date| date.value else null),
            optional(if (summary.due) |date| date.tzid else null),
            optional(if (summary.due) |date| date.valueType() else null),
            optional(summary.status),
            optional(summary.completed),
            integer(summary.percent),
            integer(summary.priority),
            optional(summary.parent),
            optional(summary.mid),
            optional(summary.created),
        },
    );
    var email: i64 = 0;
    var organizer: i64 = 0;
    var attendee: i64 = 0;
    var category: i64 = 0;
    var contact: i64 = 0;
    for (summary.people) |person| {
        const position = if (mem.eql(u8, person.role, "email"))
            &email
        else if (mem.eql(u8, person.role, "organizer"))
            &organizer
        else if (mem.eql(u8, person.role, "attendee"))
            &attendee
        else if (mem.eql(u8, person.role, "category"))
            &category
        else
            &contact;
        try db.run("INSERT INTO summary_value(item,role,position,value,name) VALUES(?1,?2,?3,?4,?5)", &.{
            .{ .integer = item }, .{ .text = person.role }, .{ .integer = position.* }, .{ .text = person.address }, optional(person.name),
        });
        position.* += 1;
    }
}

fn optional(value: ?[]const u8) Value {
    return if (value) |v| .{ .text = v } else .null_value;
}

fn integer(value: ?i64) Value {
    return if (value) |v| .{ .integer = v } else .null_value;
}

test "contact and calendar revisions preserve identity, local edits and object pins" {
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
    const contacts: local.Collection = .{ .source = "msgraph-contact", .remote_id = "contacts", .name = "Contacts", .kind = .contact, .role = "default" };
    const calendar: local.Collection = .{ .source = "msgraph-calendar", .remote_id = "work", .name = "Work", .kind = .calendar, .role = "default" };
    try owner.declare(arena, &.{ contacts, calendar });
    const original = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:card1\r\nFN:Original\r\nEMAIL:TEST@example.com\r\nEND:VCARD\r\n";
    const updated = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:card1\r\nFN:Updated\r\nEMAIL:new@example.com\r\nEND:VCARD\r\n";
    try std.testing.expect(try needsBody(owner, arena, contacts, "handle1", "a"));
    try std.testing.expectEqual(Change.received, try import(owner, arena, contacts, .{ .handle = "handle1", .revision = "a", .body = original }));
    try std.testing.expect(!try needsBody(owner, arena, contacts, "handle1", "a"));
    try std.testing.expect(try needsBody(owner, arena, contacts, "handle1", "b"));
    try std.testing.expectEqual(Change.updated, try import(owner, arena, contacts, .{ .handle = "handle1", .revision = "b", .body = updated }));
    try std.testing.expectEqual(Change.unchanged, try import(owner, arena, contacts, .{ .handle = "handle1", .revision = "b2", .body = updated }));
    const first = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:event1\r\nSUMMARY:Meeting\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T140000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try std.testing.expectEqual(Change.received, try import(owner, arena, calendar, .{ .handle = "event", .revision = "1", .body = first }));
    _ = try owner.completeDelta(arena, contacts, &.{"handle1"}, true, "cursor1");
    try std.testing.expectEqualStrings("cursor1", (try owner.sourceCheckpoint(arena, contacts)).?);
    {
        const db = try store.open(arena, true);
        defer db.close();
        const q = try db.prepare("SELECT i.id,i.seq,i.object,s.title,v.value FROM items i JOIN summary s ON s.item=i.id JOIN summary_value v ON v.item=i.id WHERE i.link_id='card1'", &.{});
        defer q.close();
        try std.testing.expect(try q.next());
        try std.testing.expectEqual(@as(i64, 1), q.int(1));
        try std.testing.expectEqualStrings("Updated", try q.text(arena, 3));
        try std.testing.expectEqualStrings("new@example.com", try q.text(arena, 4));
        const edit = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:card1\r\nFN:Local edit\r\nEND:VCARD\r\n";
        const hash = himalaya.mail.hash(edit);
        const object = try local.publishBody(store, db, arena, edit, &hash);
        try local.pin(db, q.int(2), -1);
        try local.pin(db, object, 1);
        try db.run("UPDATE items SET object=?1 WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = q.int(0) } });
        try writeSummary(db, q.int(0), try format.deriveCard(arena, edit));
    }
    try std.testing.expectEqual(Change.conflicted, try import(owner, arena, contacts, .{ .handle = "handle1", .revision = "c", .body = original }));
    try std.testing.expect(!try needsBody(owner, arena, contacts, "handle1", "c"));
    try std.testing.expectEqual(@as(usize, 1), try owner.completePimSnapshot(arena, calendar, &.{}));
    {
        const db = try store.open(arena, false);
        defer db.close();
        const q = try db.prepare("SELECT s.title,b.conflicted,b.conflict_revision,o.refcount FROM items i JOIN summary s ON s.item=i.id JOIN bindings b ON b.item=i.id JOIN objects o ON o.id=b.conflict_object WHERE i.link_id='card1'", &.{});
        defer q.close();
        try std.testing.expect(try q.next());
        try std.testing.expectEqualStrings("Local edit", try q.text(arena, 0));
        try std.testing.expectEqual(@as(i64, 1), q.int(1));
        try std.testing.expectEqualStrings("c", try q.text(arena, 2));
        try std.testing.expectEqual(@as(i64, 1), q.int(3));
        const pins = try db.prepare("SELECT count(*) FROM objects o WHERE o.refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)", &.{});
        defer pins.close();
        try std.testing.expect(try pins.next());
        try std.testing.expectEqual(@as(i64, 0), pins.int(0));
    }
}

test "deleted remote PIM collections retire only when no local changes or queued targets remain" {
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
    const collections: []const local.Collection = &.{
        .{ .source = "carddav", .remote_id = "live", .name = "Live", .kind = .contact },
        .{ .source = "carddav", .remote_id = "gone", .name = "Gone", .kind = .contact },
        .{ .source = "carddav", .remote_id = "queued", .name = "Queued", .kind = .contact },
        .{ .source = "carddav", .remote_id = "edited", .name = "Edited", .kind = .contact },
    };
    try owner.declare(arena, collections);
    const body = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:card\r\nFN:Same contact\r\nEND:VCARD\r\n";
    for (collections) |collection| _ = try import(owner, arena, collection, .{ .handle = "handle", .revision = "v1", .body = body });
    {
        const db = try store.open(arena, true);
        defer db.close();
        // A pending move can refer to the missing collection as its target,
        // even when the action itself is attached to an existing collection.
        try db.exec("INSERT INTO queue(created_at,producer,collection,action,payload,target_collection) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture','fixture/carddav/live','move','{}','fixture/carddav/queued');");
        const edit = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:card\r\nFN:Local edit\r\nEND:VCARD\r\n";
        const hash = himalaya.mail.hash(edit);
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        const object = try local.publishBody(store, db, arena, edit, &hash);
        const row = try db.prepare("SELECT id,object FROM items WHERE collection='fixture/carddav/edited'", &.{});
        defer row.close();
        try std.testing.expect(try row.next());
        try local.pin(db, row.int(1), -1);
        try local.pin(db, object, 1);
        try db.run("UPDATE items SET object=?1 WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = row.int(0) } });
        try writeSummary(db, row.int(0), try format.deriveCard(arena, edit));
        try db.exec("COMMIT;");
    }
    try std.testing.expectEqual(@as(usize, 0), (try owner.retireCollections(arena, "carddav", .contact, &.{})).removed);
    const retired = try owner.retireCollections(arena, "carddav", .contact, collections[0..1]);
    try std.testing.expectEqual(@as(usize, 1), retired.removed);
    try std.testing.expectEqual(@as(usize, 2), retired.held);
    const db = try store.open(arena, false);
    defer db.close();
    const check = try db.prepare("SELECT (SELECT count(*) FROM collections),(SELECT count(*) FROM queue),(SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE i.collection='fixture/carddav/edited' AND s.title='Local edit')", &.{});
    defer check.close();
    try std.testing.expect(try check.next());
    try std.testing.expectEqual(@as(i64, 3), check.int(0));
    try std.testing.expectEqual(@as(i64, 1), check.int(1));
    try std.testing.expectEqual(@as(i64, 1), check.int(2));
    const pins = try db.prepare("SELECT count(*) FROM objects o WHERE o.refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)", &.{});
    defer pins.close();
    try std.testing.expect(try pins.next());
    try std.testing.expectEqual(@as(i64, 0), pins.int(0));
}
