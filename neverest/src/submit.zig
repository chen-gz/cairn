//! Durable lifecycle of remote mail submission intents.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Db = himalaya.db.Db;
const Value = himalaya.db.Value;
const mem = std.mem;

pub const Report = struct {
    sent: usize = 0,
    parked: usize = 0,
    retryable: usize = 0,
    unconfirmed: usize = 0,
    skipped: usize = 0,

    pub fn merge(self: *Report, other: Report) void {
        self.sent += other.sent;
        self.parked += other.parked;
        self.retryable += other.retryable;
        self.unconfirmed += other.unconfirmed;
        self.skipped += other.skipped;
    }

    pub fn note(self: *Report, outcome: Outcome) void {
        switch (outcome) {
            .sent => self.sent += 1,
            .parked => self.parked += 1,
            .retryable => self.retryable += 1,
            .unconfirmed => self.unconfirmed += 1,
            .skipped => self.skipped += 1,
        }
    }
};

pub const Outcome = enum { sent, parked, retryable, unconfirmed, skipped };

pub const Envelope = struct {
    v: i64,
    source: []const u8,
    from: []const u8,
    rcpts: []const []const u8,
    subject: ?[]const u8 = null,
    copy: ?[]const u8 = null,
};

pub const Intent = struct {
    id: i64,
    collection: []const u8,
    payload: []const u8,
    object: i64,
    hash: ?[]const u8,

    /// Reserve an unknown version for a newer connector. Invalid v1 rows
    /// can be parked, but a future envelope must never be transmitted.
    pub fn decode(self: Intent, arena: Allocator) !?Envelope {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, self.payload, .{
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidSubmitPayload,
        };
        if (value != .object) return error.InvalidSubmitPayload;
        const version = value.object.get("v") orelse return error.InvalidSubmitPayload;
        if (version == .number_string) return null;
        if (version != .integer or version.integer <= 0) return error.InvalidSubmitPayload;
        if (version.integer != 1) return null;
        return std.json.parseFromValueLeaky(Envelope, arena, value, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidSubmitPayload,
        };
    }
};

pub fn pending(db: Db, arena: Allocator, store: local.Store) ![]i64 {
    const query = try db.prepare(
        "SELECT q.id FROM queue q JOIN collections c ON c.id=q.collection " ++
            "WHERE c.account=?1 AND c.kind='message/rfc822' AND q.action='submit' AND q.error IS NULL ORDER BY q.id",
        &.{.{ .text = store.account }},
    );
    defer query.close();
    var ids: std.ArrayList(i64) = .empty;
    while (try query.next()) try ids.append(arena, query.int(0));
    return ids.toOwnedSlice(arena);
}

pub fn load(db: Db, arena: Allocator, store: local.Store, id: i64) !?Intent {
    return loadHeld(db, arena, store, id, null);
}

pub fn loadHeld(db: Db, arena: Allocator, store: local.Store, id: i64, held: ?[]const u8) !?Intent {
    const query = try db.prepare(
        "SELECT q.collection,q.payload,coalesce(q.object,0),o.hash FROM queue q " ++
            "JOIN collections c ON c.id=q.collection LEFT JOIN objects o ON o.id=q.object " ++
            "WHERE q.id=?1 AND c.account=?2 AND c.kind='message/rfc822' AND q.action='submit' AND q.error IS ?3",
        &.{ .{ .integer = id }, .{ .text = store.account }, optional(held) },
    );
    defer query.close();
    if (!try query.next()) return null;
    return .{
        .id = id,
        .collection = try query.text(arena, 0),
        .payload = try query.text(arena, 1),
        .object = query.int(2),
        .hash = try query.optionalText(arena, 3),
    };
}

/// Choose the requested copy before transmission. A provider that files in
/// Sent need not append a second copy there. Other folders receive an add.
pub fn copyTarget(db: Db, store: local.Store, copy: ?[]const u8, files_sent: bool) !?[]const u8 {
    const collection = copy orelse return null;
    const query = try db.prepare(
        "SELECT role='sent' FROM collections WHERE id=?1 AND account=?2 AND kind='message/rfc822'",
        &.{ .{ .text = collection }, .{ .text = store.account } },
    );
    defer query.close();
    if (!try query.next()) return error.InvalidCopyCollection;
    return if (files_sent and query.int(0) != 0) null else collection;
}

/// A connection failure before a non-idempotent handover can be retried.
pub fn failBeforeHandover(db: Db, id: i64, reason: ?[]const u8) !void {
    try db.run(
        "UPDATE queue SET attempts=attempts+1,error=?2 WHERE id=?1 AND action='submit' AND error IS NULL",
        &.{ .{ .integer = id }, optional(reason) },
    );
    if (db.changes() != 1) return error.QueueRowChanged;
}

pub const unconfirmed_reason = "unconfirmed: remote mail submission may have been accepted";

/// Commit the hold before the first operation that could deliver the message.
/// Both the producer cancellation API and other owners respect owner.lock.
pub fn beginHandover(db: Db, id: i64) !void {
    try failBeforeHandover(db, id, unconfirmed_reason);
}

/// A definite server rejection proves delivery did not occur. Complete the
/// state transition even if the caller is canceled while recording it.
pub fn rejected(db: Db, id: i64, reason: ?[]const u8) !void {
    const protection = Io.swapCancelProtection(db.io, .blocked);
    defer _ = Io.swapCancelProtection(db.io, protection);
    try db.run(
        "UPDATE queue SET error=?2 WHERE id=?1 AND action='submit' AND error=?3",
        &.{ .{ .integer = id }, optional(reason), .{ .text = unconfirmed_reason } },
    );
    if (db.changes() != 1) return error.QueueRowChanged;
}

/// The remote server has accepted the message. Its receipt, original pin,
/// and any requested local copy change together, so there is no replay
/// window even if a process exits while this transaction is being committed.
pub fn acknowledge(db: Db, arena: Allocator, intent: Intent, copy: ?[]const u8) !void {
    return acknowledgeHeld(db, arena, intent, copy, unconfirmed_reason);
}

pub fn acknowledgeHeld(db: Db, arena: Allocator, intent: Intent, copy: ?[]const u8, held: []const u8) !void {
    const protection = Io.swapCancelProtection(db.io, .blocked);
    defer _ = Io.swapCancelProtection(db.io, protection);
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    if (copy) |collection| {
        const payload = try std.json.Stringify.valueAlloc(arena, .{
            .v = @as(u8, 1),
            .flags = &[_][]const u8{"\\Seen"},
            .object = intent.hash orelse return error.MissingObject,
        }, .{});
        // Transfer the submit's existing body pin to a new queued add.
        try db.run(
            "INSERT INTO queue(created_at,producer,collection,action,payload,object) " ++
                "VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'neverest',?1,'add',?2,?3)",
            &.{ .{ .text = collection }, .{ .text = payload }, .{ .integer = intent.object } },
        );
    } else try local.pin(db, intent.object, -1);
    try db.run(
        "INSERT INTO receipts(id,applied_at,collection,seq) VALUES(?1,strftime('%Y-%m-%dT%H:%M:%fZ','now'),?2,NULL)",
        &.{ .{ .integer = intent.id }, .{ .text = intent.collection } },
    );
    try db.run(
        "DELETE FROM queue WHERE id=?1 AND action='submit' AND error=?2",
        &.{ .{ .integer = intent.id }, .{ .text = held } },
    );
    if (db.changes() != 1) return error.QueueRowChanged;
    try db.exec("COMMIT;");
}

/// The provider has returned a durable message identity. An idempotent
/// follow-up can finish the intent without ever repeating the submission.
pub fn recordAccepted(db: Db, id: i64, held: []const u8) !void {
    const protection = Io.swapCancelProtection(db.io, .blocked);
    defer _ = Io.swapCancelProtection(db.io, protection);
    try db.run("UPDATE queue SET error=?2 WHERE id=?1 AND action='submit' AND error=?3", &.{ .{ .integer = id }, .{ .text = held }, .{ .text = unconfirmed_reason } });
    if (db.changes() != 1) return error.QueueRowChanged;
}

pub fn matchesEnvelope(arena: Allocator, raw: []const u8, intended: Envelope) !bool {
    const actual = himalaya.mail.envelope(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    if (!std.ascii.eqlIgnoreCase(actual.from, intended.from) or intended.rcpts.len == 0) return false;
    for (actual.rcpts) |address| if (!hasAddress(intended.rcpts, address)) return false;
    for (intended.rcpts) |address| if (!hasAddress(actual.rcpts, address)) return false;
    return true;
}

fn hasAddress(addresses: []const []const u8, wanted: []const u8) bool {
    for (addresses) |address| if (std.ascii.eqlIgnoreCase(address, wanted)) return true;
    return false;
}

fn optional(value: ?[]const u8) Value {
    return if (value) |text| .{ .text = text } else .null_value;
}
