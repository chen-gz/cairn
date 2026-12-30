//! Storage-v1 owner. The producer and owner share SQLite, object storage and
//! locking conventions; the canonical schema lives alongside this module.
const std = @import("std");
const himalaya = @import("himalaya");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Db = himalaya.db.Db;
const Value = himalaya.db.Value;
const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);
const scoped_epoch_prefix = "\x01\x02imap-scope:";
pub const source_policy = @import("source_policy.zig");
pub const mail_scope = @import("mail_scope.zig");

pub const Kind = enum {
    mail,
    contact,
    calendar,

    pub fn mediaType(self: Kind) []const u8 {
        return switch (self) {
            .mail => "message/rfc822",
            .contact => "text/vcard",
            .calendar => "text/calendar",
        };
    }
};

pub const Collection = struct {
    source: []const u8,
    remote_id: []const u8,
    name: []const u8,
    kind: Kind = .mail,
    role: ?[]const u8 = null,
    time_zone: ?[]const u8 = null,
    owner_address: ?[]const u8 = null,
};

pub const Retirement = struct { removed: usize = 0, held: usize = 0 };

pub const Store = struct {
    io: Io,
    root: []const u8,
    account: []const u8,
    policy: source_policy.Policy = .{},
    scope: mail_scope.Scope = .{},
    aliases: himalaya.store.Aliases = .{},

    pub fn fromConfig(config: himalaya.config.Config, arena: Allocator, io: Io, name: []const u8) !Store {
        var result: Store = .{
            .io = io,
            .root = try config.storeRoot(arena, name),
            .account = try config.storeAccount(arena, name),
            .policy = try source_policy.Policy.parse(config, arena, name),
            .scope = try mail_scope.Scope.fromConfig(config, arena, io, name),
        };
        inline for (comptime std.meta.fieldNames(himalaya.store.Aliases)) |field| {
            @field(result.aliases, field) = config.string(arena, name, "mailbox.alias." ++ field);
        }
        return result;
    }

    pub fn scopeFor(self: Store, collection: Collection) mail_scope.Scope {
        return if (collection.kind == .mail) self.scope else .{};
    }

    pub fn permits(self: Store, collection: Collection, mutation: source_policy.Mutation) bool {
        return self.policy.rules(collection.source).permits(collection.remote_id, mutation);
    }

    /// Stored collection IDs contain the provider source followed by its
    /// stable remote ID. Check all associated sources before applying an
    /// existing producer action under a possibly changed configuration.
    pub fn permitsStored(self: Store, arena: Allocator, db: Db, collection: []const u8, mutation: source_policy.Mutation) !bool {
        const prefix = try mem.concat(arena, u8, &.{ self.account, "/" });
        const query = try db.prepare("SELECT source FROM sources WHERE collection=?1", &.{.{ .text = collection }});
        defer query.close();
        while (try query.next()) {
            const source = try query.text(arena, 0);
            if (!mem.startsWith(u8, source, prefix)) continue;
            if (!mem.startsWith(u8, collection, source) or collection.len <= source.len or collection[source.len] != '/') {
                // Legacy shared collections can carry bindings from more than
                // one source. Without that source's stable id, do not guess a
                // filtered collection's identity.
                const rule = self.policy.storedRules(source[prefix.len..]);
                if (rule.include != null or rule.exclude != null or !rule.permits("", mutation)) return false;
                continue;
            }
            if (!self.policy.storedRules(source[prefix.len..]).permits(collection[source.len + 1 ..], mutation)) return false;
        }
        return true;
    }

    pub fn dbPath(self: Store, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.root, "pimdir.db" });
    }

    fn prepareRoot(self: Store, arena: Allocator) !void {
        if (!std.fs.path.isAbsolute(self.root) or self.account.len == 0 or mem.findScalar(u8, self.account, 0) != null) return error.InvalidConfig;
        _ = try Io.Dir.cwd().createDirPathStatus(self.io, self.root, private_dir);
        try himalaya.store.checkPrivate(arena, self.root);
    }

    pub fn lock(self: Store, arena: Allocator, name: []const u8, mode: Io.File.Lock, nonblocking: bool) !Io.File {
        if (!std.fs.path.isAbsolute(self.root) or name.len == 0 or mem.eql(u8, name, ".") or mem.eql(u8, name, "..") or mem.findAny(u8, name, "/\x00") != null) return error.InvalidConfig;
        try himalaya.store.checkPrivate(arena, self.root);
        const path = try std.fs.path.join(arena, &.{ self.root, name });
        const file = Io.Dir.createFileAbsolute(self.io, path, .{
            .truncate = false,
            .permissions = private_file,
            .lock = mode,
            .lock_nonblocking = nonblocking,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.StoreBusy,
            else => return err,
        };
        errdefer file.close(self.io);
        try himalaya.store.checkPrivate(arena, path);
        const named = try Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false });
        const held = try file.stat(self.io);
        if (named.kind != .file or held.inode != named.inode) return error.LockReplaced;
        return file;
    }

    pub fn open(self: Store, arena: Allocator, writable: bool) !Db {
        try himalaya.store.checkPrivate(arena, self.root);
        const path = try self.dbPath(arena);
        const stat = try Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.StoreUnavailable;
        try himalaya.store.checkPrivate(arena, path);
        const db = try Db.open(self.io, arena, path, writable);
        errdefer db.close();
        _ = try himalaya.store.identity(db, arena);
        return db;
    }

    /// Create the shared store once, with a durable atomic publication of
    /// the initialized database. Existing stores retain their identity.
    pub fn initialize(self: Store, arena: Allocator) !himalaya.store.Identity {
        try self.prepareRoot(arena);
        const owner = try self.lock(arena, "owner.lock", .exclusive, true);
        defer owner.close(self.io);
        const path = try self.dbPath(arena);
        const exists = blk: {
            _ = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => break :blk false,
                else => return err,
            };
            break :blk true;
        };
        if (!exists) try self.createDatabase(arena, path);
        const db = try self.open(arena, true);
        defer db.close();
        const identity = try himalaya.store.identity(db, arena);
        // WAL enables producers to read and stage while the owner is active.
        try db.exec("PRAGMA journal_mode=WAL;");
        for ([_][]const u8{ "objects", "local" }) |name| {
            const directory = try std.fs.path.join(arena, &.{ self.root, name });
            _ = try Io.Dir.cwd().createDirPathStatus(self.io, directory, private_dir);
            try himalaya.store.checkPrivate(arena, directory);
        }
        try himalaya.store.syncDirectory(self.io, self.root);
        return identity;
    }

    fn createDatabase(self: Store, arena: Allocator, path: []const u8) !void {
        var nonce: [16]u8 = undefined;
        try self.io.randomSecure(&nonce);
        const temporary = try std.fmt.allocPrint(arena, "{s}/.pimdir-init-{s}.db", .{ self.root, std.fmt.bytesToHex(nonce, .lower) });
        const file = try Io.Dir.createFileAbsolute(self.io, temporary, .{ .exclusive = true, .permissions = private_file });
        file.close(self.io);
        defer Io.Dir.cwd().deleteFile(self.io, temporary) catch {};
        {
            const db = try Db.open(self.io, arena, temporary, true);
            defer db.close();
            try db.exec(@embedFile("schema/0001_init.sql"));
            try db.exec("PRAGMA user_version=1;");
            var store_id: [16]u8 = undefined;
            try self.io.randomSecure(&store_id);
            try db.run(
                "INSERT INTO store_meta(id,format_version,version,read_version,produce_version,store_id,incarnation,hash_algo,created_at,derivation) " ++
                    "VALUES(1,'storage-v1',1,1,1,?1,1,'blake3',strftime('%Y-%m-%dT%H:%M:%fZ','now'),3)",
                &.{.{ .text = &std.fmt.bytesToHex(store_id, .lower) }},
            );
            _ = try himalaya.store.identity(db, arena);
        }
        const completed = try Io.Dir.openFileAbsolute(self.io, temporary, .{});
        defer completed.close(self.io);
        try completed.sync(self.io);
        try Io.Dir.cwd().renamePreserve(temporary, Io.Dir.cwd(), path, self.io);
        try himalaya.store.syncDirectory(self.io, self.root);
    }

    pub fn sourceId(self: Store, arena: Allocator, source: []const u8) ![]const u8 {
        const name = self.policy.sourceName(source);
        if (name.len == 0 or mem.findAny(u8, name, "/\x00") != null) return error.InvalidSource;
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.account, name });
    }

    pub fn isGmailSource(self: Store, id: []const u8) bool {
        if (!mem.startsWith(u8, id, self.account) or id.len <= self.account.len or id[self.account.len] != '/') return false;
        return self.policy.storedBackend(id[self.account.len + 1 ..]) == .gmail;
    }

    pub fn collectionId(self: Store, arena: Allocator, source: []const u8, remote_id: []const u8) ![]const u8 {
        if (remote_id.len == 0 or mem.findScalar(u8, remote_id, 0) != null) return error.InvalidCollection;
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ try self.sourceId(arena, source), remote_id });
    }

    /// Declare a remote listing atomically. The owner never drops existing
    /// collections merely because a listing was incomplete.
    pub fn declare(self: Store, arena: Allocator, collections: []const Collection) !void {
        const owner = try self.acquireOwner(arena);
        defer owner.close();
        try owner.declare(arena, collections);
    }

    pub fn acquireOwner(self: Store, arena: Allocator) !Owner {
        const file = try self.lock(arena, "owner.lock", .exclusive, true);
        errdefer file.close(self.io);
        const db = try self.open(arena, false);
        defer db.close();
        const version = try db.prepare("SELECT sync_version FROM store_meta WHERE id=1", &.{});
        defer version.close();
        if (!try version.next()) return error.StoreVersion;
        if (try version.optionalText(arena, 0)) |value| {
            if (!mem.eql(u8, value, "sync-v1")) return error.StoreVersion;
        }
        return .{ .store = self, .file = file };
    }
};

pub const RemoteMail = struct {
    handle: []const u8,
    flags: []const []const u8,
    /// The body may be omitted when the placement is already hydrated.
    body: ?[]const u8 = null,
    /// Some providers edit drafts in place, preserving the remote handle.
    mutable_body: bool = false,
};

/// A complete IMAP epoch listing holds only metadata in memory. In-scope
/// bodies and known matching objects are published under the shared object
/// lock, with no item changes. A zero object identifies an unbound,
/// out-of-scope body whose identity still participates in ambiguity checks.
pub const EpochMessage = struct {
    handle: []const u8,
    hash: [52]u8,
    object: i64,
    link: []const u8,
    flags: Flags,
    in_scope: bool = true,
};

pub const MailState = struct {
    found: bool = false,
    hydrated: bool = false,
    date: ?[]const u8 = null,
    base_flags: ?Flags = null,
};

pub const FlagObservation = struct { handle: []const u8, flags: Flags };

pub const EpochReport = struct {
    received: usize = 0,
    updated: usize = 0,
    removed: usize = 0,
};

/// Owns the cross-process synchronization lock across remote commands.
/// Database transactions cover local changes only, so producers can stage
/// actions while the owner waits for the network.
pub const Owner = struct {
    store: Store,
    file: Io.File,

    pub fn close(self: Owner) void {
        self.file.close(self.store.io);
    }

    pub fn declare(self: Owner, arena: Allocator, collections: []const Collection) !void {
        const store = self.store;
        const db = try store.open(arena, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        for (collections) |collection| {
            try Io.checkCancel(store.io);
            if (!store.permits(collection, .read)) continue;
            const source = try store.sourceId(arena, collection.source);
            const id = try store.collectionId(arena, collection.source, collection.remote_id);
            const kind = collection.kind.mediaType();
            var role = collection.role;
            if (role != null and store.policy.named.len != 0) {
                // storage-v1 has one account-wide holder of a mailbox role.
                // Explicit collection aliases choose it; otherwise keep an
                // existing holder on another source stable across pulls.
                const alias = store.aliases.get(role.?);
                const account_prefix = try mem.concat(arena, u8, &.{ store.account, "/" });
                if (alias != null and mem.startsWith(u8, alias.?, account_prefix)) {
                    if (!mem.eql(u8, alias.?, id)) role = null;
                } else {
                    const query = try db.prepare("SELECT 1 FROM collections c WHERE c.account=?1 AND c.kind=?2 AND c.role=?3 AND c.id<>?4 AND NOT EXISTS (SELECT 1 FROM sources s WHERE s.collection=c.id AND s.source=?5)", &.{ .{ .text = store.account }, .{ .text = kind }, .{ .text = role.? }, .{ .text = id }, .{ .text = source } });
                    defer query.close();
                    if (try query.next()) role = null;
                }
            }
            if (role) |value| {
                try db.run(
                    "UPDATE collections SET role=NULL WHERE account=?1 AND kind=?2 AND role=?3 AND id<>?4",
                    &.{ .{ .text = store.account }, .{ .text = kind }, .{ .text = value }, .{ .text = id } },
                );
            }
            try db.run(
                "INSERT INTO collections(id,account,kind,name,role) VALUES(?1,?2,?3,?4,?5) " ++
                    "ON CONFLICT(id) DO UPDATE SET name=excluded.name,role=excluded.role " ++
                    "WHERE collections.account=excluded.account AND collections.kind=excluded.kind",
                &.{ .{ .text = id }, .{ .text = store.account }, .{ .text = kind }, .{ .text = collection.name }, optional(role) },
            );
            if (db.changes() != 1) return error.CollectionIdentityMismatch;
            try db.run(
                "INSERT INTO sources(collection,source) VALUES(?1,?2) ON CONFLICT(collection,source) DO NOTHING",
                &.{ .{ .text = id }, .{ .text = source } },
            );
        }
        try db.exec("COMMIT;");
    }

    /// A successfully completed nonempty connector listing can retire clean
    /// collections that disappeared remotely. Queued actions, unconfirmed
    /// changes, unresolved edits and collections shared by another source
    /// retain their storage and pins.
    pub fn retireCollections(self: Owner, arena: Allocator, name: []const u8, kind: Kind, listed: []const Collection) !Retirement {
        if (listed.len == 0) return .{};
        const store = self.store;
        const source = try store.sourceId(arena, name);
        const prefix = try std.fmt.allocPrint(arena, "{s}/", .{source});
        var live: std.StringHashMapUnmanaged(void) = .empty;
        for (listed) |collection| {
            if (collection.kind != kind or !mem.eql(u8, collection.source, name)) return error.CollectionIdentityMismatch;
            try live.put(arena, try store.collectionId(arena, name, collection.remote_id), {});
        }
        const lock = try store.lock(arena, "objects.lock", .shared, false);
        defer lock.close(store.io);
        const db = try store.open(arena, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        var missing: std.ArrayList([]const u8) = .empty;
        {
            const query = try db.prepare("SELECT c.id FROM collections c JOIN sources s ON s.collection=c.id " ++
                "WHERE c.account=?1 AND c.kind=?2 AND s.source=?3 " ++
                "AND NOT EXISTS(SELECT 1 FROM sources other WHERE other.collection=c.id AND other.source<>?3)", &.{ .{ .text = store.account }, .{ .text = kind.mediaType() }, .{ .text = source } });
            defer query.close();
            while (try query.next()) {
                const id = try query.text(arena, 0);
                if (mem.startsWith(u8, id, prefix) and store.policy.rules(name).includes(id[prefix.len..]) and !live.contains(id)) try missing.append(arena, id);
            }
        }
        var result: Retirement = .{};
        for (missing.items) |id| {
            try Io.checkCancel(store.io);
            const values: []const Value = &.{.{ .text = id }};
            const guard = try db.prepare("SELECT EXISTS(SELECT 1 FROM queue WHERE collection=?1 OR target_collection=?1) OR " ++
                "EXISTS(SELECT 1 FROM items WHERE collection=?1 AND (conflicted=1 OR lacks=1)) OR " ++
                "EXISTS(SELECT 1 FROM bindings b JOIN items i ON i.id=b.item WHERE b.collection=?1 AND " ++
                "(b.conflicted=1 OR b.refusal IS NOT NULL OR (i.deleted=0 AND b.owes=1)))", values);
            defer guard.close();
            if (!try guard.next()) return error.StoreUnavailable;
            if (guard.int(0) != 0) {
                result.held += 1;
                continue;
            }
            const pins = try db.prepare("SELECT object,count(*) FROM (" ++
                "SELECT object FROM items WHERE collection=?1 UNION ALL SELECT conflict_object FROM items WHERE collection=?1 " ++
                "UNION ALL SELECT base_object FROM bindings WHERE collection=?1 UNION ALL SELECT shared_object FROM bindings WHERE collection=?1 " ++
                "UNION ALL SELECT conflict_object FROM bindings WHERE collection=?1) WHERE object IS NOT NULL GROUP BY object", values);
            defer pins.close();
            while (try pins.next()) try pin(db, pins.int(0), -pins.int(1));
            try db.run("DELETE FROM collections WHERE id=?1", values);
            if (db.changes() != 1) return error.CollectionIdentityMismatch;
            result.removed += 1;
        }
        try db.exec("COMMIT;");
        return result;
    }

    /// Neverest v1 stores IMAP handles as decimal UIDs, with the mailbox's
    /// UIDVALIDITY in a 12-byte little-endian checkpoint. A zero MODSEQ
    /// requests a full enumeration, which is safe after interrupted pulls.
    pub fn recordImapEpoch(self: Owner, arena: Allocator, mailbox: []const u8, validity: u32) !void {
        if (validity == 0) return error.InvalidUidValidity;
        const store = self.store;
        const db = try store.open(arena, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        const collection = try store.collectionId(arena, "imap", mailbox);
        const source = try store.sourceId(arena, "imap");
        const values: []const Value = &.{ .{ .text = collection }, .{ .text = source } };
        const lookup = try db.prepare("SELECT checkpoint, (SELECT count(*) FROM bindings b WHERE b.collection=s.collection AND b.source=s.source AND b.base_present=1 AND substr(b.handle,1,1)<>char(1)), round_started_at FROM sources s WHERE collection=?1 AND source=?2", values);
        defer lookup.close();
        if (!try lookup.next()) return error.CollectionNotDeclared;
        if (try lookup.optionalText(arena, 2) != null) return error.SyncRoundOpen;
        const checkpoint_exists = if (try lookup.optionalBlob(arena, 0)) |held| blk: {
            if (held.len != 12) return error.InvalidCheckpoint;
            if (mem.readInt(u32, held[0..4], .little) != validity) return error.UidValidityChanged;
            break :blk true;
        } else blk: {
            if (lookup.int(1) > 0) return error.MissingUidValidity;
            break :blk false;
        };
        // A previous UIDVALIDITY rebuild may have left an out-of-scope
        // placement without a usable UID. When its Date enters coverage,
        // re-enumerate and prove the identity before any remote mutation.
        {
            const held = try db.prepare("SELECT s.date FROM bindings b LEFT JOIN summary s ON s.item=b.item WHERE b.collection=?1 AND b.source=?2 AND substr(b.handle,1,length(?3))=?3", &.{ values[0], values[1], .{ .text = scoped_epoch_prefix } });
            defer held.close();
            while (try held.next()) if (store.scope.contains(try held.optionalText(arena, 0))) return error.ImapScopeRebuild;
        }
        if (!checkpoint_exists) {
            const checkpoint = imapCheckpoint(validity, 0);
            try db.run("UPDATE sources SET checkpoint=?3 WHERE collection=?1 AND source=?2", &.{ values[0], values[1], .{ .blob = &checkpoint } });
        }
        try db.exec("UPDATE store_meta SET sync_version='sync-v1' WHERE id=1 AND sync_version IS NULL; COMMIT;");
    }

    pub fn hasBody(self: Owner, arena: Allocator, collection: Collection, handle: []const u8) !bool {
        const store = self.store;
        const db = try store.open(arena, false);
        defer db.close();
        const query = try db.prepare(
            "SELECT i.object IS NOT NULL AND b.base_object IS NOT NULL FROM bindings b JOIN items i ON i.id=b.item WHERE b.collection=?1 AND b.source=?2 AND b.handle=?3",
            &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .text = handle } },
        );
        defer query.close();
        return try query.next() and query.int(0) != 0;
    }

    /// The Date belongs to the stored RFC 5322 summary, independent of the
    /// provider's arrival timestamp or a collection's name.
    pub fn mailState(self: Owner, arena: Allocator, collection: Collection, handle: []const u8) !MailState {
        const store = self.store;
        const db = try store.open(arena, false);
        defer db.close();
        const query = try db.prepare(
            "SELECT i.object IS NOT NULL AND b.base_object IS NOT NULL,s.date FROM bindings b JOIN items i ON i.id=b.item LEFT JOIN summary s ON s.item=i.id WHERE b.collection=?1 AND b.source=?2 AND b.handle=?3",
            &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) }, .{ .text = handle } },
        );
        defer query.close();
        if (!try query.next()) return .{};
        return .{ .found = true, .hydrated = query.int(0) != 0, .date = try query.optionalText(arena, 1) };
    }

    pub fn mailStates(self: Owner, arena: Allocator, collection: Collection) !std.StringHashMapUnmanaged(MailState) {
        const store = self.store;
        const db = try store.open(arena, false);
        defer db.close();
        const query = try db.prepare(
            "SELECT b.handle,i.object IS NOT NULL AND b.base_object IS NOT NULL,s.date,i.flags_known AND b.base_flags_known,b.base_marks,b.base_keywords FROM bindings b JOIN items i ON i.id=b.item LEFT JOIN summary s ON s.item=i.id WHERE b.collection=?1 AND b.source=?2 AND b.base_present=1 AND substr(b.handle,1,1)<>char(1)",
            &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) } },
        );
        defer query.close();
        var result: std.StringHashMapUnmanaged(MailState) = .empty;
        while (try query.next()) {
            try Io.checkCancel(store.io);
            try result.put(arena, try query.text(arena, 0), .{
                .found = true,
                .hydrated = query.int(1) != 0,
                .date = try query.optionalText(arena, 2),
                .base_flags = if (query.int(3) != 0) .{ .marks = query.int(4), .keywords = try query.text(arena, 5) } else null,
            });
        }
        return result;
    }

    /// Ingest a complete remote message or update the flags on a hydrated
    /// binding. An immutable content mismatch stops before overwriting a
    /// local body. Mutable drafts reconcile against the recorded base.
    /// The producer queue is independent of these transactions.
    pub fn importMail(self: Owner, arena: Allocator, collection: Collection, remote: RemoteMail) !bool {
        if (collection.kind != .mail or remote.handle.len == 0 or mem.findScalar(u8, remote.handle, 0) != null) return error.InvalidMessage;
        if (remote.body) |body| if (body.len > himalaya.mail.max_message_bytes) return error.MessageTooLarge;
        const store = self.store;
        const id = try store.collectionId(arena, collection.source, collection.remote_id);
        const source = try store.sourceId(arena, collection.source);
        const incoming = try Flags.encode(arena, remote.flags);
        const object_lock = try store.lock(arena, "objects.lock", .shared, false);
        defer object_lock.close(store.io);
        const db = try store.open(arena, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        const added = try applyMail(store, db, arena, id, source, remote, incoming, null, true);
        try db.exec("COMMIT;");
        return added;
    }

    /// Apply a completed batch of observed flags through the same three-way
    /// merge as a single message. The owner holds the sync lock and the
    /// transaction contains no network operations.
    pub fn importFlags(self: Owner, arena: Allocator, collection: Collection, observations: []const FlagObservation) !void {
        if (observations.len == 0) return;
        if (collection.kind != .mail) return error.InvalidMessage;
        const store = self.store;
        const id = try store.collectionId(arena, collection.source, collection.remote_id);
        const source = try store.sourceId(arena, collection.source);
        const object_lock = try store.lock(arena, "objects.lock", .shared, false);
        defer object_lock.close(store.io);
        const db = try store.open(arena, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        for (observations) |observation| {
            try Io.checkCancel(store.io);
            _ = try applyMail(store, db, arena, id, source, .{ .handle = observation.handle, .flags = &.{} }, observation.flags, null, true);
        }
        try db.exec("COMMIT;");
    }

    /// The caller holds objects.lock in shared mode across all staging and
    /// the final rebuild. A failed fetch leaves only unreferenced objects.
    pub fn stageEpochMessage(self: Owner, arena: Allocator, scratch: Allocator, uid: u32, flags: []const []const u8, body: []const u8) !EpochMessage {
        if (uid == 0 or body.len > himalaya.mail.max_message_bytes) return error.InvalidMessage;
        const hash = himalaya.mail.hash(body);
        const in_scope = try self.store.scope.containsBody(scratch, body);
        const db = try self.store.open(scratch, true);
        defer db.close();
        const existing: ?i64 = blk: {
            const query = try db.prepare("SELECT id,size FROM objects WHERE hash=?1", &.{.{ .text = &hash }});
            defer query.close();
            if (!try query.next()) break :blk null;
            if (query.int(1) != body.len) return error.CorruptObject;
            break :blk query.int(0);
        };
        const object = blk: {
            if (existing) |id| {
                const producer: himalaya.Client = .{ .io = self.store.io, .root = self.store.root, .account = self.store.account };
                const bytes = producer.readObject(scratch, &hash) catch |err| switch (err) {
                    error.FileNotFound => break :blk try publishBody(self.store, db, scratch, body, &hash),
                    else => return err,
                };
                if (!mem.eql(u8, body, bytes)) return error.CorruptObject;
                break :blk id;
            }
            if (!in_scope) break :blk @as(i64, 0);
            break :blk try publishBody(self.store, db, scratch, body, &hash);
        };
        const link = (try himalaya.mail.linkId(scratch, body)) orelse try std.fmt.allocPrint(scratch, "hash:{s}", .{&hash});
        const encoded = try Flags.encode(scratch, flags);
        return .{
            .handle = try std.fmt.allocPrint(arena, "{d}", .{uid}),
            .hash = hash,
            .object = object,
            .link = try arena.dupe(u8, link),
            .flags = .{ .marks = encoded.marks, .keywords = try arena.dupe(u8, encoded.keywords) },
            .in_scope = in_scope,
        };
    }

    /// Atomically replace an invalid IMAP handle space after fetching the
    /// complete new listing. Only one-to-one, exact base body matches may
    /// inherit an old placement's UID-dependent local intent.
    pub fn recoverImapEpoch(self: Owner, gpa: Allocator, arena: Allocator, collection: Collection, validity: u32, messages: []const EpochMessage) !EpochReport {
        if (collection.kind != .mail or !mem.eql(u8, collection.source, "imap") or validity == 0) return error.InvalidUidValidity;
        const store = self.store;
        const id = try store.collectionId(arena, collection.source, collection.remote_id);
        const source = try store.sourceId(arena, collection.source);
        const params: []const Value = &.{ .{ .text = id }, .{ .text = source } };
        const db = try store.open(arena, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();

        // A producer may have queued another edit during the network scan.
        // Examine the current local state under the transaction that lands it.
        const Previous = struct { item: i64, object: i64, link: []const u8, pending: bool, hydrated: bool, in_scope: bool, rebound: bool = false };
        const Match = struct { index: usize, count: usize = 1 };
        var previous: std.ArrayList(Previous) = .empty;
        var old_objects: std.AutoHashMapUnmanaged(i64, Match) = .empty;
        var new_objects: std.AutoHashMapUnmanaged(i64, usize) = .empty;
        var new_links: std.StringHashMapUnmanaged(void) = .empty;
        var queued: std.AutoHashMapUnmanaged(i64, void) = .empty;
        {
            const query = try db.prepare("SELECT CASE WHEN json_valid(payload) THEN json_extract(payload,'$.seq') END FROM queue WHERE collection=?1", &.{params[0]});
            defer query.close();
            while (try query.next()) {
                const seq = query.int(0);
                if (seq > 0) try queued.put(arena, seq, {});
            }
        }
        for (messages) |message| {
            if (message.object != 0) {
                const entry = try new_objects.getOrPut(arena, message.object);
                if (!entry.found_existing) entry.value_ptr.* = 0;
                entry.value_ptr.* += 1;
            }
            try new_links.put(arena, message.link, {});
        }
        {
            const query = try db.prepare(
                "SELECT b.item,coalesce(b.base_object,0),i.link_id,b.owes OR (i.flags_known=1 AND b.base_flags_known=0),i.object IS NOT NULL,i.seq,s.date " ++
                    "FROM bindings b JOIN items i ON i.id=b.item LEFT JOIN summary s ON s.item=i.id WHERE b.collection=?1 AND b.source=?2 " ++
                    "AND b.base_present=1 AND (substr(b.handle,1,1)<>char(1) OR substr(b.handle,1,length(?3))=?3)",
                &.{ params[0], params[1], .{ .text = scoped_epoch_prefix } },
            );
            defer query.close();
            while (try query.next()) {
                try Io.checkCancel(store.io);
                const old: Previous = .{ .item = query.int(0), .object = query.int(1), .link = try query.text(arena, 2), .pending = query.int(3) != 0 or queued.contains(query.int(5)), .hydrated = query.int(4) != 0, .in_scope = store.scope.contains(try query.optionalText(arena, 6)) };
                if (old.object != 0) {
                    const entry = try old_objects.getOrPut(arena, old.object);
                    if (entry.found_existing) entry.value_ptr.count += 1 else entry.value_ptr.* = .{ .index = previous.items.len };
                }
                try previous.append(arena, old);
            }
        }

        // Vacate every old numeric handle before assigning any new one. This
        // temporary prefix is never committed as a live wire handle.
        try db.run("UPDATE bindings SET handle=char(2)||'imap-epoch:'||item WHERE collection=?1 AND source=?2 AND base_present=1 AND (substr(handle,1,1)<>char(1) OR substr(handle,1,length(?3))=?3)", &.{ params[0], params[1], .{ .text = scoped_epoch_prefix } });
        var report: EpochReport = .{};
        for (messages) |message| {
            try Io.checkCancel(store.io);
            const match = old_objects.get(message.object) orelse continue;
            if (match.count != 1 or new_objects.get(message.object).? != 1) continue;
            const old = &previous.items[match.index];
            try db.run("UPDATE bindings SET handle=?1 WHERE item=?2 AND source=?3", &.{ .{ .text = message.handle }, .{ .integer = old.item }, .{ .text = source } });
            old.rebound = true;
        }
        for (previous.items) |old| {
            try Io.checkCancel(store.io);
            if (old.rebound) continue;
            // A pending operation involving an ambiguous twin or a resource
            // with the same Message-ID but different content needs a hold.
            // Keep the old base and the local edit, with a non-wire handle.
            if (!old.in_scope) {
                // Keep an out-of-scope placement as it stands, but retire
                // the invalid wire UID. A later wider round can settle it.
                try db.run("UPDATE bindings SET handle=?3||item WHERE item=?1 AND source=?2", &.{ .{ .integer = old.item }, .{ .text = source }, .{ .text = scoped_epoch_prefix } });
            } else if (store.policy.rules(collection.source).capped or (old.pending and (new_objects.contains(old.object) or new_links.contains(old.link) or (old.object == 0 and messages.len != 0)))) {
                try holdEpochBinding(db, old.item, source);
            } else if (try dropBinding(db, old.item, source)) {
                report.removed += 1;
            } else {
                try holdEpochBinding(db, old.item, source);
            }
        }

        const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
        for (messages) |message| {
            try Io.checkCancel(store.io);
            // The complete epoch scan is required to establish safe handles,
            // but a newly discovered out-of-scope body is not a placement.
            // Existing exact matches have already been rebound above.
            if (!message.in_scope) continue;
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const match = old_objects.get(message.object);
            const hydrated = if (match) |old| previous.items[old.index].rebound and previous.items[old.index].hydrated else false;
            const body = if (hydrated) null else try producer.readObject(a, &message.hash);
            // An existing twin is not proof that a provisional create was
            // delivered. Permit identity landing only for an absent old base
            // and a single new member, as with a confirmed APPEND recovery.
            const land = match == null and new_objects.get(message.object).? == 1;
            const remote: RemoteMail = .{ .handle = message.handle, .flags = &.{}, .body = body };
            if (try applyMail(store, db, a, id, source, remote, message.flags, if (body != null) message.object else null, land)) {
                report.received += 1;
            } else report.updated += 1;
        }
        var checkpoint: [12]u8 = @splat(0);
        mem.writeInt(u32, checkpoint[0..4], validity, .little);
        try db.run("UPDATE collections SET generation=generation+1 WHERE id=?1", &.{params[0]});
        try db.run("UPDATE sources SET checkpoint=?3,covered_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),covered_since=?4,covered_until=NULL," ++
            "round_since=NULL,round_until=NULL,round_cursor=NULL,round_checkpoint=NULL,round_started_at=NULL,round_band=0 WHERE collection=?1 AND source=?2", &.{ params[0], params[1], .{ .blob = &checkpoint }, optional(store.scope.since) });
        if (db.changes() != 1) return error.CollectionNotDeclared;
        try db.exec("UPDATE store_meta SET sync_version='sync-v1' WHERE id=1 AND sync_version IS NULL; COMMIT;");
        return report;
    }

    fn applyMail(store: Store, db: Db, arena: Allocator, id: []const u8, source: []const u8, remote: RemoteMail, incoming: Flags, published: ?i64, land_provisional: bool) !bool {
        const params: []const Value = &.{ .{ .text = id }, .{ .text = source }, .{ .text = remote.handle } };
        const binding = try db.prepare(
            "SELECT i.id, i.flags_known, i.marks, i.keywords, b.base_flags_known, b.base_marks, b.base_keywords, " ++
                "i.object, b.base_object, b.shared_object, o.hash, i.conflicted, b.conflicted, b.conflict_object, " ++
                "EXISTS(SELECT 1 FROM bindings other WHERE other.item=i.id AND other.source<>b.source),i.deleted FROM bindings b JOIN items i ON i.id=b.item " ++
                "LEFT JOIN objects o ON o.id=b.base_object WHERE b.collection=?1 AND b.source=?2 AND b.handle=?3",
            params,
        );
        defer binding.close();
        if (try binding.next()) {
            const item = binding.int(0);
            const local = Flags{ .marks = binding.int(2), .keywords = try binding.text(arena, 3) };
            const base = Flags{ .marks = binding.int(5), .keywords = try binding.text(arena, 6) };
            const merged = if (binding.int(1) == 0) incoming else if (binding.int(4) == 0) local else try Flags.merge(arena, base, local, incoming);
            if (remote.body) |body| {
                const name = himalaya.mail.hash(body);
                if (try binding.optionalText(arena, 10)) |old| {
                    if (!mem.eql(u8, old, &name)) {
                        if (!remote.mutable_body) return error.RemoteBodyChanged;
                        const object = published orelse try publishBody(store, db, arena, body, &name);
                        if (try reconcileBody(db, item, source, .{
                            .current = binding.int(7),
                            .base = binding.int(8),
                            .shared = binding.int(9),
                            .conflict = binding.int(13),
                            .cross_source = binding.int(11) != 0 or binding.int(14) != 0,
                            .local_deleted = binding.int(15) != 0,
                        }, object, null)) try writeSummary(db, arena, item, body);
                    } else if (binding.int(7) == 0) {
                        // A previously de-hydrated placement has its verified
                        // base again. Pin the current body without changing
                        // the base or the shared ancestor.
                        const object = binding.int(8);
                        try db.run("UPDATE items SET object=?1,level=2 WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = item } });
                        try pin(db, object, 1);
                        try writeSummary(db, arena, item, body);
                    } else if (remote.mutable_body and binding.int(12) != 0 and binding.int(11) == 0 and binding.int(14) == 0) {
                        // The server returned to the base. Only the local edit
                        // remains, so the remote divergence has converged.
                        if (binding.int(13) != 0) try pin(db, binding.int(13), -1);
                        try db.run("UPDATE bindings SET conflicted=0,conflict_object=NULL,conflict_revision=NULL WHERE item=?1 AND source=?2", &.{ .{ .integer = item }, .{ .text = source } });
                    }
                } else {
                    // Fill the body of a metadata-only binding. Never replace
                    // a local body whose remote base is unknown.
                    if (binding.int(7) != 0 or binding.int(8) != 0 or binding.int(9) != 0) return error.RemoteBodyChanged;
                    const object = published orelse try publishBody(store, db, arena, body, &name);
                    try db.run("UPDATE items SET object=?1, level=2 WHERE id=?2", &.{ .{ .integer = object }, .{ .integer = item } });
                    try db.run("UPDATE bindings SET base_object=?1,shared_object=?1 WHERE item=?2 AND source=?3", &.{ .{ .integer = object }, .{ .integer = item }, .{ .text = source } });
                    try pin(db, object, 3);
                    try writeSummary(db, arena, item, body);
                }
            } else if (binding.int(7) == 0 or binding.int(8) == 0) return error.MessageBodyRequired;
            try db.run("UPDATE items SET flags_known=1,marks=?1,keywords=?2 WHERE id=?3", &.{ .{ .integer = merged.marks }, .{ .text = merged.keywords }, .{ .integer = item } });
            try db.run("UPDATE bindings SET base_present=1,base_flags_known=1,base_marks=?1,base_keywords=?2 WHERE item=?3 AND source=?4", &.{ .{ .integer = incoming.marks }, .{ .text = incoming.keywords }, .{ .integer = item }, .{ .text = source } });
            return false;
        }

        const body = remote.body orelse return error.MessageBodyRequired;
        const name = himalaya.mail.hash(body);
        const object = published orelse try publishBody(store, db, arena, body, &name);
        const link = (try himalaya.mail.linkId(arena, body)) orelse try std.fmt.allocPrint(arena, "hash:{s}", .{&name});
        if (land_provisional and try landByIdentity(db, id, source, remote.handle, link, object, incoming)) {
            return false;
        }
        const placement = try choosePlacement(db, arena, id, source, remote.handle, link, object);
        const item = if (placement.existing) |existing| existing else blk: {
            const seq = try nextSequence(db, placement.link, object);
            const date = (try himalaya.mail.dateInstant(arena, (try himalaya.mime.parseEmailHeaders(arena, body)).date)) orelse "";
            try db.run("INSERT INTO items(collection,link_id,seq,flags_known,marks,keywords,object,sort_key,level) VALUES(?1,?2,?3,1,?4,?5,?6,?7,2)", &.{ .{ .text = id }, .{ .text = placement.link }, .{ .integer = seq }, .{ .integer = incoming.marks }, .{ .text = incoming.keywords }, .{ .integer = object }, .{ .text = date } });
            const inserted = db.lastRow();
            try pin(db, object, 1);
            try writeSummary(db, arena, inserted, body);
            break :blk inserted;
        };
        try db.run("INSERT INTO bindings(item,collection,source,handle,base_flags_known,base_marks,base_keywords,base_present,base_object,shared_object) VALUES(?1,?2,?3,?4,1,?5,?6,1,?7,?7)", &.{ .{ .integer = item }, params[0], params[1], params[2], .{ .integer = incoming.marks }, .{ .text = incoming.keywords }, .{ .integer = object } });
        try pin(db, object, 2);
        return placement.existing == null;
    }

    /// Drop only bindings missing from a successful, complete listing.
    /// A queued producer action is never consumed by this pull. Bodies remain
    /// pinned on retained placements, and an edit to missing remote content
    /// is preserved as an unresolved item instead of silently re-created.
    pub fn completeSnapshot(self: Owner, arena: Allocator, collection: Collection, handles: []const []const u8) !usize {
        return self.completeListing(arena, collection, handles, &.{}, true, null, false);
    }

    pub fn completePimSnapshot(self: Owner, arena: Allocator, collection: Collection, handles: []const []const u8) !usize {
        return self.completeListing(arena, collection, handles, &.{}, true, null, true);
    }

    /// A closed checkpoint can cover the requested mail scope or a wider
    /// one. Widening beyond the saved coverage requires a complete listing;
    /// a moving date floor can keep using the existing delta.
    pub fn sourceCheckpoint(self: Owner, arena: Allocator, collection: Collection) !?[]const u8 {
        const store = self.store;
        const db = try store.open(arena, false);
        defer db.close();
        const query = try db.prepare(
            "SELECT checkpoint FROM sources WHERE collection=?1 AND source=?2 AND covered_at IS NOT NULL " ++
                "AND (covered_since IS NULL OR (?3 IS NOT NULL AND covered_since<=?3)) AND covered_until IS NULL AND round_started_at IS NULL",
            &.{ .{ .text = try store.collectionId(arena, collection.source, collection.remote_id) }, .{ .text = try store.sourceId(arena, collection.source) }, optional(store.scopeFor(collection).since) },
        );
        defer query.close();
        if (!try query.next()) return null;
        return query.optionalBlob(arena, 0);
    }

    /// Persist a completed remote delta and its removal decisions in one
    /// transaction. For a full round, handles are the live members; for an
    /// incremental round, handles are only the explicitly removed members.
    pub fn completeDelta(self: Owner, arena: Allocator, collection: Collection, handles: []const []const u8, full: bool, checkpoint: []const u8) !usize {
        return self.completeListing(arena, collection, handles, &.{}, full, checkpoint, true);
    }

    /// A full listing can also carry explicit deletion notices. They apply
    /// regardless of the date scope even when implicit absence does not.
    pub fn completeFullDelta(self: Owner, arena: Allocator, collection: Collection, live: []const []const u8, removed: []const []const u8, checkpoint: []const u8) !usize {
        return self.completeListing(arena, collection, live, removed, true, checkpoint, true);
    }

    fn completeListing(self: Owner, arena: Allocator, collection: Collection, handles: []const []const u8, explicit: []const []const u8, full: bool, checkpoint: ?[]const u8, reset_round: bool) !usize {
        const store = self.store;
        const scope = store.scopeFor(collection);
        const id = try store.collectionId(arena, collection.source, collection.remote_id);
        const source = try store.sourceId(arena, collection.source);
        const db = try store.open(arena, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();

        var absent: std.ArrayList(i64) = .empty;
        const capped = store.policy.rules(collection.source).capped;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        if (full) {
            try seen.ensureTotalCapacity(arena, @intCast(handles.len));
            for (handles) |handle| try seen.put(arena, handle, {});
        }
        if (full and (!capped or explicit.len > 0)) {
            var confirmed: std.StringHashMapUnmanaged(void) = .empty;
            try confirmed.ensureTotalCapacity(arena, @intCast(explicit.len));
            for (explicit) |handle| try confirmed.put(arena, handle, {});
            const query = try db.prepare("SELECT b.item,b.handle,s.date FROM bindings b LEFT JOIN summary s ON s.item=b.item WHERE b.collection=?1 AND b.source=?2 AND b.base_present=1 AND substr(b.handle,1,1)<>char(1)", &.{ .{ .text = id }, .{ .text = source } });
            defer query.close();
            while (try query.next()) {
                const handle = try query.text(arena, 1);
                if (confirmed.contains(handle) or (!capped and !seen.contains(handle) and scope.contains(try query.optionalText(arena, 2)))) try absent.append(arena, query.int(0));
            }
        } else if (!full) {
            for (handles) |handle| {
                try Io.checkCancel(store.io);
                const query = try db.prepare(
                    "SELECT item FROM bindings WHERE collection=?1 AND source=?2 AND handle=?3 AND base_present=1 AND substr(handle,1,1)<>char(1)",
                    &.{ .{ .text = id }, .{ .text = source }, .{ .text = handle } },
                );
                defer query.close();
                if (try query.next()) try absent.append(arena, query.int(0));
            }
        }
        var removed: usize = 0;
        for (absent.items) |item| {
            try Io.checkCancel(store.io);
            if (try dropBinding(db, item, source)) removed += 1;
        }
        if (full and mem.eql(u8, collection.source, "imap")) {
            removed += try settleImapDuplicateShadows(store, db, arena, id, source, seen);
        }
        if (reset_round) {
            try db.run(
                "UPDATE sources SET checkpoint=?3,covered_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),covered_since=?4,covered_until=NULL," ++
                    "round_since=NULL,round_until=NULL,round_cursor=NULL,round_checkpoint=NULL,round_started_at=NULL,round_band=0 WHERE collection=?1 AND source=?2",
                &.{ .{ .text = id }, .{ .text = source }, if (checkpoint) |cursor| .{ .blob = cursor } else .null_value, optional(scope.since) },
            );
            if (db.changes() != 1) return error.CollectionNotDeclared;
        } else {
            try db.run("UPDATE sources SET covered_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),covered_since=?3,covered_until=NULL WHERE collection=?1 AND source=?2", &.{ .{ .text = id }, .{ .text = source }, optional(scope.since) });
        }
        try db.exec("UPDATE store_meta SET sync_version='sync-v1' WHERE id=1 AND sync_version IS NULL;");
        try db.exec("COMMIT;");
        return removed;
    }
};

/// Legacy IMAP copies can leave a synthetic duplicate binding alongside the
/// actual placement. It has no wire UID and must never be sent back to the
/// server. Retire it only after the complete listing confirms exactly one
/// real peer with the same verified body and flags, and the shadow carries
/// no queued edit, conflict, or other remote binding.
fn settleImapDuplicateShadows(store: Store, db: Db, arena: Allocator, collection: []const u8, source: []const u8, live: std.StringHashMapUnmanaged(void)) !usize {
    const Shadow = struct { item: i64, object: i64, flags: Flags };
    var shadows: std.ArrayList(Shadow) = .empty;
    {
        const query = try db.prepare(
            "SELECT i.id,i.object,i.marks,i.keywords FROM items i JOIN bindings b ON b.item=i.id " ++
                "WHERE b.collection=?1 AND b.source=?2 AND substr(b.handle,1,5)=char(1)||'dup:' " ++
                "AND i.deleted=0 AND i.object IS NOT NULL AND i.flags_known=1 AND i.conflicted=0 AND i.conflict_object IS NULL " ++
                "AND b.base_present=1 AND b.base_object IS NULL AND b.shared_object=i.object AND b.base_flags_known=0 " ++
                "AND b.conflicted=0 AND b.conflict_object IS NULL AND b.refusal IS NULL " ++
                "AND NOT EXISTS(SELECT 1 FROM bindings other WHERE other.item=i.id AND other.source<>b.source) " ++
                "AND NOT EXISTS(SELECT 1 FROM queue q WHERE q.collection=i.collection AND (CASE WHEN json_valid(q.payload) THEN json_extract(q.payload,'$.seq')=i.seq ELSE 1 END))",
            &.{ .{ .text = collection }, .{ .text = source } },
        );
        defer query.close();
        while (try query.next()) try shadows.append(arena, .{
            .item = query.int(0),
            .object = query.int(1),
            .flags = .{ .marks = query.int(2), .keywords = try query.text(arena, 3) },
        });
    }
    var settled: usize = 0;
    for (shadows.items) |shadow| {
        try Io.checkCancel(store.io);
        const query = try db.prepare(
            "SELECT b.handle,i.marks,i.keywords," ++
                "i.flags_known=1 AND i.conflicted=0 AND b.conflicted=0 AND i.conflict_object IS NULL AND b.conflict_object IS NULL AND b.refusal IS NULL " ++
                "AND b.base_object=i.object AND b.shared_object=i.object " ++
                "FROM items i JOIN bindings b ON b.item=i.id WHERE i.collection=?1 AND b.source=?2 AND i.id<>?3 AND i.object=?4 " ++
                "AND i.deleted=0 AND b.base_present=1 AND substr(b.handle,1,1)<>char(1) LIMIT 2",
            &.{ .{ .text = collection }, .{ .text = source }, .{ .integer = shadow.item }, .{ .integer = shadow.object } },
        );
        defer query.close();
        if (!try query.next()) continue;
        const handle = try query.text(arena, 0);
        const flags: Flags = .{ .marks = query.int(1), .keywords = try query.text(arena, 2) };
        if (query.int(3) == 0 or !shadow.flags.eql(flags) or !live.contains(handle) or try query.next()) continue;
        if (try dropBinding(db, shadow.item, source)) settled += 1;
    }
    return settled;
}

pub const BodyBases = struct {
    current: i64,
    base: i64,
    shared: i64,
    conflict: i64,
    cross_source: bool,
    local_deleted: bool = false,
};

/// Reconcile a mutable resource with its source's base. Returns true when
/// the visible body agrees with the remote body and can be re-derived.
pub fn reconcileBody(db: Db, item: i64, source: []const u8, held: BodyBases, remote: i64, revision: ?[]const u8) !bool {
    const local_unchanged = (held.current == held.base or held.current == 0) and (held.shared == held.base or held.shared == 0);
    if (!held.cross_source and !held.local_deleted and (local_unchanged or held.current == remote)) {
        // Move all three references to the agreed body in one commit.
        for ([_]i64{ held.current, held.base, held.shared }) |old| {
            if (old == remote) continue;
            if (old != 0) try pin(db, old, -1);
            try pin(db, remote, 1);
        }
        if (held.conflict != 0) try pin(db, held.conflict, -1);
        try db.run("UPDATE items SET object=?1,level=2 WHERE id=?2", &.{ .{ .integer = remote }, .{ .integer = item } });
        try db.run(
            "UPDATE bindings SET base_present=1,base_object=?1,shared_object=?1,base_revision=?4,conflicted=0,conflict_object=NULL,conflict_revision=NULL WHERE item=?2 AND source=?3",
            &.{ .{ .integer = remote }, .{ .integer = item }, .{ .text = source }, optional(revision) },
        );
        return true;
    }

    // Independent edits are not an automatic merge. Preserve both bodies
    // and advance the connector cursor without overwriting the user's edit.
    if (held.conflict != remote) {
        if (held.conflict != 0) try pin(db, held.conflict, -1);
        try pin(db, remote, 1);
    }
    try db.run(
        "UPDATE bindings SET conflicted=1,conflict_object=?1,conflict_revision=?4 WHERE item=?2 AND source=?3",
        &.{ .{ .integer = remote }, .{ .integer = item }, .{ .text = source }, optional(revision) },
    );
    return false;
}

/// A delivered create can be discovered by a subsequent listing (for
/// example when a connection closed before its tagged APPEND response).
/// Bind it to the returned server id without allocating a second message.
fn landByIdentity(db: Db, collection: []const u8, source: []const u8, handle: []const u8, link: []const u8, object: i64, incoming: Flags) !bool {
    const query = try db.prepare(
        "SELECT i.id,coalesce(b.base_object,0),coalesce(b.shared_object,0) FROM items i JOIN bindings b ON b.item=i.id " ++
            "WHERE i.collection=?1 AND b.source=?2 AND (i.deleted=0 OR b.refusal LIKE 'unconfirmed:%') AND i.conflicted=0 AND b.conflicted=0 " ++
            "AND substr(b.handle,1,1)=char(1) AND i.object=?3 AND (i.link_id=?4 OR i.link_id='dup:'||?4||'#'||char(1)||?4) " ++
            "AND (b.base_object IS NULL OR b.base_object=?3) AND (b.shared_object IS NULL OR b.shared_object=?3) " ++
            "ORDER BY i.link_id<>?4,i.seq LIMIT 1",
        &.{ .{ .text = collection }, .{ .text = source }, .{ .integer = object }, .{ .text = link } },
    );
    defer query.close();
    if (!try query.next()) return false;
    const item = query.int(0);
    const base = query.int(1);
    const shared = query.int(2);
    try db.run("UPDATE bindings SET handle=?1,base_present=1,base_flags_known=1,base_marks=?2,base_keywords=?3,base_object=?4,shared_object=?4,refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?5 AND source=?6", &.{ .{ .text = handle }, .{ .integer = incoming.marks }, .{ .text = incoming.keywords }, .{ .integer = object }, .{ .integer = item }, .{ .text = source } });
    const delta: i64 = @as(i64, @intFromBool(base == 0)) + @as(i64, @intFromBool(shared == 0));
    if (delta != 0) try pin(db, object, delta);
    try db.run("UPDATE items SET flags_known=1,marks=?1,keywords=?2 WHERE id=?3 AND flags_known=0", &.{ .{ .integer = incoming.marks }, .{ .text = incoming.keywords }, .{ .integer = item } });
    return true;
}

pub fn dropBinding(db: Db, item: i64, source: []const u8) !bool {
    const query = try db.prepare("SELECT coalesce(i.object,0),i.deleted,i.conflicted,b.conflicted,coalesce(b.base_object,0),coalesce(b.shared_object,0),coalesce(b.conflict_object,0) FROM items i JOIN bindings b ON b.item=i.id WHERE i.id=?1 AND b.source=?2", &.{ .{ .integer = item }, .{ .text = source } });
    defer query.close();
    if (!try query.next()) return false;
    const object = query.int(0);
    const deleted = query.int(1) != 0;
    const conflict = query.int(2) != 0 or query.int(3) != 0;
    const base = query.int(4);
    const shared = query.int(5);
    const conflict_object = query.int(6);
    const local_edit = !deleted and object != 0 and base != 0 and object != base;
    if (!deleted and (conflict or local_edit)) {
        // Keep the binding and its base for diagnosis until the conflict can
        // be reconciled, rather than losing the remote identity evidence.
        try db.run("UPDATE items SET conflicted=1 WHERE id=?1", &.{.{ .integer = item }});
        try db.run("UPDATE bindings SET conflicted=1 WHERE item=?1 AND source=?2", &.{ .{ .integer = item }, .{ .text = source } });
        return false;
    }
    for ([_]i64{ base, shared, conflict_object }) |pinned| if (pinned != 0) try pin(db, pinned, -1);
    try db.run("DELETE FROM bindings WHERE item=?1 AND source=?2", &.{ .{ .integer = item }, .{ .text = source } });
    // When the user's requested removal and the server's absence agree,
    // the earlier divergence has no remaining placement to reconcile.
    const terminal = try db.prepare("SELECT coalesce(conflict_object,0) FROM items WHERE id=?1 AND NOT EXISTS(SELECT 1 FROM bindings WHERE item=?1)", &.{.{ .integer = item }});
    defer terminal.close();
    if (try terminal.next()) {
        if (terminal.int(0) != 0) try pin(db, terminal.int(0), -1);
        try db.run("UPDATE items SET deleted=1,retained_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),retained_by=?2,conflicted=0,conflict_object=NULL WHERE id=?1", &.{ .{ .integer = item }, .{ .text = source } });
    }
    return true;
}

fn holdEpochBinding(db: Db, item: i64, source: []const u8) !void {
    // A held old UID must never be selected for a push or considered absent
    // by a later ordinary listing. Preserve its base and existing conflict
    // evidence rather than transferring a destructive intent to a twin.
    try db.run("UPDATE bindings SET handle=char(1)||char(2)||'imap-epoch:'||item,conflicted=1," ++
        "refusal='IMAP UIDVALIDITY changed; message identity could not be confirmed',refused_key=lower(hex(randomblob(8)))," ++
        "refused_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE item=?1 AND source=?2", &.{ .{ .integer = item }, .{ .text = source } });
}

fn optional(value: ?[]const u8) Value {
    return if (value) |text| .{ .text = text } else .null_value;
}

pub const Flags = struct {
    marks: i64,
    keywords: []const u8,

    pub fn eql(self: Flags, other: Flags) bool {
        return self.marks == other.marks and mem.eql(u8, self.keywords, other.keywords);
    }

    pub fn encode(arena: Allocator, raw: []const []const u8) !Flags {
        const flags = try himalaya.mail.flagsSorted(arena, raw);
        const system = [_][]const u8{ "\\Seen", "\\Answered", "\\Flagged", "\\Draft", "\\Deleted" };
        var marks: i64 = 0;
        var keywords: std.ArrayList([]const u8) = .empty;
        for (flags) |flag| {
            for (system, 0..) |name, bit| {
                if (mem.eql(u8, name, flag)) {
                    marks |= @as(i64, 1) << @intCast(bit);
                    break;
                }
            } else {
                if (!std.ascii.eqlIgnoreCase(flag, "\\Recent")) try keywords.append(arena, flag);
            }
        }
        return .{ .marks = marks, .keywords = try mem.join(arena, " ", keywords.items) };
    }

    pub fn merge(arena: Allocator, base: Flags, local: Flags, remote: Flags) !Flags {
        const base_flags = try himalaya.mail.decodeFlags(arena, @intCast(base.marks), base.keywords);
        const local_flags = try himalaya.mail.decodeFlags(arena, @intCast(local.marks), local.keywords);
        const remote_flags = try himalaya.mail.decodeFlags(arena, @intCast(remote.marks), remote.keywords);
        var merged: std.ArrayList([]const u8) = .empty;
        // Keep remote additions unless changed locally, and retain local additions.
        for (remote_flags) |flag| {
            if (!himalaya.mail.hasFlag(base_flags, flag) or himalaya.mail.hasFlag(local_flags, flag)) try merged.append(arena, flag);
        }
        for (local_flags) |flag| {
            if (!himalaya.mail.hasFlag(base_flags, flag)) try merged.append(arena, flag);
        }
        return encode(arena, merged.items);
    }
};

pub fn imapCheckpoint(validity: u32, modseq: u64) [12]u8 {
    var checkpoint: [12]u8 = undefined;
    mem.writeInt(u32, checkpoint[0..4], validity, .little);
    mem.writeInt(u64, checkpoint[4..12], modseq, .little);
    return checkpoint;
}

pub fn publishBody(store: Store, db: Db, arena: Allocator, body: []const u8, name: []const u8) !i64 {
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    try producer.stageBody(db, arena, body, name);
    const query = try db.prepare("SELECT id FROM objects WHERE hash=?1", &.{.{ .text = name }});
    defer query.close();
    if (!try query.next()) return error.MissingObject;
    return query.int(0);
}

pub fn pin(db: Db, object: i64, count: i64) !void {
    try db.run("UPDATE objects SET refcount=refcount+?1 WHERE id=?2", &.{ .{ .integer = count }, .{ .integer = object } });
    if (db.changes() != 1) return error.MissingObject;
}

/// A new producer edit can change a previously refused operation. An
/// unconfirmed remote create may already exist and must retain its hold.
pub fn clearDefiniteRefusals(db: Db, item: i64) !void {
    try db.run("UPDATE bindings SET refusal=NULL,refused_key=NULL,refused_at=NULL WHERE item=?1 AND refusal NOT LIKE 'unconfirmed:%'", &.{.{ .integer = item }});
}

const Placement = struct { link: []const u8, existing: ?i64 = null };

fn choosePlacement(db: Db, arena: Allocator, collection: []const u8, source: []const u8, handle: []const u8, link: []const u8, object: i64) !Placement {
    const same_collection = try db.prepare("SELECT i.id,i.object,i.deleted,EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id AND b.source=?3) FROM items i WHERE i.collection=?1 AND i.link_id=?2", &.{ .{ .text = collection }, .{ .text = link }, .{ .text = source } });
    defer same_collection.close();
    if (try same_collection.next()) {
        if (same_collection.int(1) == object and same_collection.int(2) == 0 and same_collection.int(3) == 0) {
            return .{ .link = link, .existing = same_collection.int(0) };
        }
        return .{ .link = try mintDuplicate(db, arena, collection, handle, link) };
    }
    const other = try db.prepare("SELECT EXISTS(SELECT 1 FROM items WHERE link_id=?1),EXISTS(SELECT 1 FROM items WHERE link_id=?1 AND object=?2)", &.{ .{ .text = link }, .{ .integer = object } });
    defer other.close();
    if (!try other.next()) return error.StoreUnavailable;
    if (other.int(0) != 0 and other.int(1) == 0) {
        return .{ .link = try mintDuplicate(db, arena, collection, handle, link) };
    }
    return .{ .link = link };
}

fn mintDuplicate(db: Db, arena: Allocator, collection: []const u8, handle: []const u8, link: []const u8) ![]const u8 {
    const preferred = try std.fmt.allocPrint(arena, "dup:{s}#{s}/{s}", .{ link, collection, handle });
    var candidate = preferred;
    var suffix: usize = 2;
    while (true) : (suffix += 1) {
        const query = try db.prepare("SELECT 1 FROM items WHERE collection=?1 AND link_id=?2", &.{ .{ .text = collection }, .{ .text = candidate } });
        defer query.close();
        if (!try query.next()) return candidate;
        candidate = try std.fmt.allocPrint(arena, "{s}#{d}", .{ preferred, suffix });
    }
}

pub fn nextSequence(db: Db, link: []const u8, object: ?i64) !i64 {
    const existing = try db.prepare("SELECT seq FROM items WHERE link_id=?1 AND object IS ?2 ORDER BY seq LIMIT 1", &.{ .{ .text = link }, if (object) |id| .{ .integer = id } else .null_value });
    defer existing.close();
    if (try existing.next()) return existing.int(0);
    return allocateSequence(db);
}

pub fn allocateSequence(db: Db) !i64 {
    const query = try db.prepare("SELECT next_seq FROM store_meta WHERE id=1", &.{});
    defer query.close();
    if (!try query.next()) return error.StoreUnavailable;
    const seq = query.int(0);
    try db.exec("UPDATE store_meta SET next_seq=next_seq+1 WHERE id=1");
    return seq;
}

pub fn writeSummary(db: Db, arena: Allocator, item: i64, body: []const u8) !void {
    const email = try himalaya.mime.parseEmail(arena, body);
    const date = try himalaya.mail.dateInstant(arena, email.date);
    const uid = try himalaya.mail.messageId(arena, email.message_id);
    const from = himalaya.mail.addresses(arena, email.from) catch |err| switch (err) {
        error.InvalidAddress => &.{},
        else => return err,
    };
    const sender = if (from.len > 0) try std.ascii.allocLowerString(arena, from[0]) else null;
    const sender_name = if (mem.findScalar(u8, email.from, '<')) |start| blk: {
        const name = mem.trim(u8, email.from[0..start], " \t\"");
        break :blk if (name.len != 0) name else null;
    } else null;
    try db.run("INSERT INTO summary(item,component,uid,title,sender,sender_name,date,size,attachment) VALUES(?1,'mail',?2,?3,?4,?5,?6,?7,?8) " ++
        "ON CONFLICT(item) DO UPDATE SET uid=excluded.uid,title=excluded.title,sender=excluded.sender,sender_name=excluded.sender_name,date=excluded.date,size=excluded.size,attachment=excluded.attachment", &.{ .{ .integer = item }, optional(uid), .{ .text = email.subject }, optional(sender), optional(sender_name), optional(date), .{ .integer = @intCast(body.len) }, .{ .integer = @intFromBool(email.attachments.len != 0) } });
    try db.run("UPDATE items SET sort_key=?1 WHERE id=?2", &.{ .{ .text = date orelse "" }, .{ .integer = item } });
    try db.run("DELETE FROM summary_value WHERE item=?1", &.{.{ .integer = item }});
    for ([_]struct { role: []const u8, value: []const u8 }{
        .{ .role = "from", .value = email.from },
        .{ .role = "to", .value = email.to },
        .{ .role = "cc", .value = email.cc },
    }) |field| {
        const addresses = himalaya.mail.addresses(arena, field.value) catch |err| switch (err) {
            error.InvalidAddress => continue,
            else => return err,
        };
        for (addresses, 0..) |address, position| {
            try db.run("INSERT INTO summary_value(item,role,position,value) VALUES(?1,?2,?3,?4)", &.{ .{ .integer = item }, .{ .text = field.role }, .{ .integer = @intCast(position) }, .{ .text = try std.ascii.allocLowerString(arena, address) } });
        }
    }
}

test "native owner creates one private storage-v1 database shared with Himalaya" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ home, "store" });
    const document = try std.fmt.allocPrint(arena,
        \\[accounts.fixture]
        \\default = true
        \\pimdir.root = "{s}"
        \\mailbox.alias.inbox = "fixture/imap/INBOX"
        \\imap.server = "imap://localhost:1143"
        \\
    , .{root});
    const config: himalaya.config.Config = .{ .documents = &.{document}, .home = home };
    const owner = try Store.fromConfig(config, arena, io, "fixture");
    const producer = try config.client(arena, io, "fixture");
    try std.testing.expectEqualStrings(owner.root, producer.root);
    try std.testing.expectEqualStrings(owner.account, producer.account);

    const first = try owner.initialize(arena);
    const second = try owner.initialize(arena);
    try std.testing.expectEqualStrings(first.store_id, second.store_id);
    try std.testing.expectEqual(@as(i64, 1), second.incarnation);
    try owner.declare(arena, &.{
        .{ .source = "imap", .remote_id = "INBOX", .name = "Inbox", .role = "inbox" },
        .{ .source = "imap", .remote_id = "Drafts", .name = "Drafts", .role = "drafts" },
    });
    {
        const locked = try owner.acquireOwner(arena);
        defer locked.close();
        try locked.recordImapEpoch(arena, "INBOX", 42);
        try std.testing.expectError(error.UidValidityChanged, locked.recordImapEpoch(arena, "INBOX", 43));
    }
    try producer.check(arena);
    try std.testing.expectEqualStrings("fixture/imap/INBOX", try producer.resolveMailbox(arena, "inbox"));
    try owner.declare(arena, &.{.{ .source = "imap", .remote_id = "INBOX", .name = "Inbox", .role = "inbox" }});

    const db = try owner.open(arena, false);
    defer db.close();
    const check = try db.prepare("SELECT count(*) FROM sources WHERE source='fixture/imap'", &.{});
    defer check.close();
    try std.testing.expect(try check.next());
    try std.testing.expectEqual(@as(i64, 2), check.int(0));
    const version = try db.prepare("PRAGMA user_version", &.{});
    defer version.close();
    try std.testing.expect(try version.next());
    try std.testing.expectEqual(@as(i64, 1), version.int(0));
    const checkpoint = try db.prepare("SELECT checkpoint FROM sources WHERE collection='fixture/imap/INBOX'", &.{});
    defer checkpoint.close();
    try std.testing.expect(try checkpoint.next());
    const bytes = (try checkpoint.optionalBlob(arena, 0)).?;
    try std.testing.expectEqual(@as(usize, 12), bytes.len);
    try std.testing.expectEqual(@as(u32, 42), mem.readInt(u32, bytes[0..4], .little));
}

test "capped listings preserve missing members and filtering preserves excluded collections" {
    const io = std.testing.io;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ home, "store" });
    const original: Store = .{ .io = io, .root = root, .account = "fixture" };
    _ = try original.initialize(arena);
    const owner = try original.acquireOwner(arena);
    defer owner.close();
    const inbox: Collection = .{ .source = "imap", .remote_id = "INBOX", .name = "Inbox" };
    const excluded: Collection = .{ .source = "imap", .remote_id = "Excluded", .name = "Excluded" };
    try owner.declare(arena, &.{ inbox, excluded });
    const message = "From: fixture@example.invalid\r\nMessage-ID: <capped@example.invalid>\r\nSubject: Capped fixture\r\n\r\nbody\r\n";
    try std.testing.expect(try owner.importMail(arena, inbox, .{ .handle = "1", .flags = &.{}, .body = message }));
    try std.testing.expect(try owner.importMail(arena, excluded, .{ .handle = "1", .flags = &.{}, .body = message }));
    const config: himalaya.config.Config = .{ .home = home, .documents = &.{"[accounts.fixture]\nimap.collection.capped=true\nimap.collection.filter.include=['INBOX']\n"} };
    var restricted = owner;
    restricted.store.policy = try source_policy.Policy.parse(config, arena, "fixture");
    try std.testing.expectEqual(@as(usize, 0), try restricted.completeSnapshot(arena, inbox, &.{}));
    try std.testing.expectEqual(@as(usize, 0), (try restricted.retireCollections(arena, "imap", .mail, &.{inbox})).removed);
    try std.testing.expectEqual(@as(usize, 1), try restricted.completeDelta(arena, inbox, &.{"1"}, false, "explicit-removal"));
    const db = try original.open(arena, false);
    defer db.close();
    const query = try db.prepare("SELECT count(*) FROM items WHERE deleted=0 AND collection='fixture/imap/Excluded'", &.{});
    defer query.close();
    try std.testing.expect(try query.next());
    try std.testing.expectEqual(@as(i64, 1), query.int(0));
}

test "native init refuses a corrupt existing store and preserves its bytes" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDir(io, "private", private_dir);
    const root = try std.fs.path.join(arena, &.{ home, "private" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private/pimdir.db", .data = "existing data", .flags = .{ .permissions = private_file } });
    const owner: Store = .{ .io = io, .root = root, .account = "fixture" };
    if (owner.initialize(arena)) |_| return error.TestUnexpectedResult else |_| {}
    const original = try tmp.dir.readFileAlloc(io, "private/pimdir.db", arena, .limited(128));
    try std.testing.expectEqualStrings("existing data", original);
}

test "native flags preserve local additions and remote changes, and conflicting configured roots are rejected" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const base = try Flags.encode(arena, &.{ "\\Seen", "old" });
    const local = try Flags.encode(arena, &.{ "\\Seen", "\\Flagged" });
    const remote = try Flags.encode(arena, &.{ "old", "new" });
    const merged = try Flags.merge(arena, base, local, remote);
    try std.testing.expectEqual(@as(i64, 4), merged.marks);
    try std.testing.expectEqualStrings("new", merged.keywords);

    const config: himalaya.config.Config = .{ .documents = &.{"[accounts.fake]\npimdir.root=\"/one\"\nstore.root=\"/two\"\n"}, .home = "/home" };
    try std.testing.expectError(error.StoreConfigMismatch, config.storeRoot(arena, "fake"));
}
