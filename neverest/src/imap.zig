//! Native IMAP inbox pull. The authenticated transport is also used by the
//! IDLE watcher, and every local write is owned by the pimdir sync lock.
const std = @import("std");
const himalaya = @import("himalaya");
const carillon = @import("carillon");
const local = @import("store.zig");
const queue = @import("queue.zig");
const placements = @import("placements.zig");
const smtp = @import("smtp.zig");
const submit = @import("submit.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Session = carillon.imap.Session;

pub const Report = struct {
    received: usize = 0,
    updated: usize = 0,
    vanished: usize = 0,
    removed: usize = 0,

    pub fn merge(self: *Report, other: Report) void {
        self.received += other.received;
        self.updated += other.updated;
        self.vanished += other.vanished;
        self.removed += other.removed;
    }
};

pub const PushReport = struct {
    created: usize = 0,
    flags: usize = 0,
    removed: usize = 0,
    pending: usize = 0,
};

pub const FullReport = struct {
    queue: queue.Report = .{},
    send: submit.Report = .{},
    pull: Report = .{},
    push: PushReport = .{},
    pim: ?@import("pim_pull.zig").FullReport = null,

    pub fn merge(self: *FullReport, other: FullReport) void {
        self.queue.applied += other.queue.applied;
        self.queue.parked += other.queue.parked;
        self.queue.skipped = other.queue.skipped;
        self.send.merge(other.send);
        self.pull.merge(other.pull);
        self.push.created += other.push.created;
        self.push.flags += other.push.flags;
        self.push.removed += other.push.removed;
        self.push.pending += other.push.pending;
        if (other.pim) |report| {
            if (self.pim) |*current| current.merge(report) else self.pim = report;
        }
    }
};

/// Apply the producer queue, enumerate all selectable IMAP folders, then
/// deliver creates and flag changes before deleting remote source placements.
pub fn sync(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8) !FullReport {
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return syncOwned(gpa, arena, owner, config, name);
}

pub fn syncOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8) !FullReport {
    if (config.tableEnabled(arena, name, "msgraph.mail")) return error.GraphSyncUnavailable;
    const parsed: carillon.config.Config = .{ .documents = config.documents };
    const account = try parsed.account(arena, name);
    const store = owner.store;
    const io = store.io;
    // Submission runs before local queue application so a confirmed sent
    // copy is reconciled by the same full synchronization.
    const sent = try smtp.drain(gpa, arena, owner, config, name);
    var report: FullReport = .{ .send = sent, .queue = try queue.drain(gpa, arena, owner), .pull = .{}, .push = .{} };

    var session = try Session.open(arena, io, name, account.backend.imap, null, null);
    defer session.close();
    const collections = try store.policy.filter(arena, try listMailboxes(arena, &session, config, name, store));
    try owner.declare(arena, collections);
    for (collections) |collection| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.pull.merge(try pullMailbox(gpa, scratch.allocator(), io, owner, &session, collection));
    }
    report.push = try pushAll(gpa, io, owner, &session, collections);
    return report;
}

/// Authenticate and enumerate mailbox metadata without fetching messages or
/// touching the producer queue. Optionally declare those collections locally.
pub fn probe(arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, owner: ?local.Owner) !usize {
    const parsed: carillon.config.Config = .{ .documents = config.documents };
    const account = try parsed.account(arena, name);
    var session = try Session.open(arena, io, name, account.backend.imap, null, null);
    defer session.close();
    const store = if (owner) |held| held.store else try local.Store.fromConfig(config, arena, io, name);
    const collections = try store.policy.filter(arena, try listMailboxes(arena, &session, config, name, store));
    if (owner) |held| try held.declare(arena, collections);
    return collections.len;
}

pub fn pullInbox(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8) !Report {
    return pull(gpa, arena, io, config, name, true);
}

pub fn pullAll(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8) !Report {
    return pull(gpa, arena, io, config, name, false);
}

fn pull(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, inbox_only: bool) !Report {
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return pullOwned(gpa, arena, owner, config, name, inbox_only);
}

pub fn pullOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, inbox_only: bool) !Report {
    // Graph accounts use their Graph mail source even when they have a
    // separate IMAP credential for arrival notifications.
    if (config.tableEnabled(arena, name, "msgraph.mail")) return error.GraphSyncUnavailable;
    const parsed: carillon.config.Config = .{ .documents = config.documents };
    const account = try parsed.account(arena, name);
    const settings = account.backend.imap;
    const store = owner.store;
    const io = store.io;
    const inbox: local.Collection = .{ .source = "imap", .remote_id = settings.mailbox, .name = settings.mailbox, .role = "inbox" };
    if (inbox_only and !store.permits(inbox, .read)) return .{};
    var session = try Session.open(arena, io, name, settings, null, null);
    defer session.close();
    const listed: []const local.Collection = if (inbox_only) &.{inbox} else try listMailboxes(arena, &session, config, name, store);
    const collections = try store.policy.filter(arena, listed);
    try owner.declare(arena, collections);
    var report: Report = .{};
    for (collections) |collection| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.merge(try pullMailbox(gpa, scratch.allocator(), io, owner, &session, collection));
    }
    return report;
}

fn pullMailbox(gpa: Allocator, arena: Allocator, io: Io, owner: local.Owner, session: *Session, collection: local.Collection) !Report {
    const selected = if (session.supportsCondstore()) selectMailboxState(arena, session, collection.remote_id, true, true) catch |err| switch (err) {
        error.ImapCommandRejected => try selectMailboxState(arena, session, collection.remote_id, true, false),
        else => return err,
    } else try selectMailboxState(arena, session, collection.remote_id, true, false);
    const validity = selected.validity;
    owner.recordImapEpoch(arena, collection.remote_id, validity) catch |err| switch (err) {
        error.UidValidityChanged, error.MissingUidValidity, error.SyncRoundOpen, error.ImapScopeRebuild => return pullEpoch(gpa, arena, io, owner, session, collection, selected),
        else => return err,
    };
    const uids: []const u32 = if (selected.exists == 0) &.{} else search(arena, session, selected.exists != null) catch |err| {
        if (err != error.Canceled) std.log.warn("IMAP listing '{s}/{s}': {s}", .{ owner.store.account, collection.remote_id, @errorName(err) });
        return err;
    };
    const handles = try arena.alloc([]const u8, uids.len);
    const scope = owner.store.scope;
    const candidates = if (scope.since != null and uids.len != 0) try scopedCandidates(arena, session, scope) else null;
    const states = try owner.mailStates(arena, collection);
    var known: std.ArrayList(KnownUid) = .empty;
    var needs_flags: std.ArrayList(KnownUid) = .empty;

    // The high-water mark is measured when EXAMINE selects the mailbox.
    // Persist it only after all bodies, flags and removals have committed.
    var modseq = selected.modseq orelse 0;
    const previous = try owner.sourceCheckpoint(arena, collection);
    const previous_modseq = if (previous) |cursor| mem.readInt(u64, cursor[4..12], .little) else 0;
    if (modseq < previous_modseq) modseq = 0;

    var report: Report = .{};
    for (uids, handles) |uid, *seen| {
        try Io.checkCancel(io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const handle = try std.fmt.allocPrint(arena, "{d}", .{uid});
        seen.* = handle;
        const state = states.get(handle) orelse local.MailState{};
        if (scope.since != null) {
            if (state.found) {
                if (!scope.contains(state.date)) continue;
            } else if (candidates) |listed| {
                if (!listed.contains(uid)) continue;
            }
            if (!state.hydrated) {
                const header = (try fetchContent(a, session, uid, .date)) orelse {
                    report.vanished += 1;
                    continue;
                };
                if (!try scope.containsBody(a, header.body.?)) continue;
            }
        }
        if (state.hydrated) {
            const entry: KnownUid = .{ .uid = uid, .handle = handle, .base = state.base_flags };
            try (if (state.base_flags == null) &needs_flags else &known).append(arena, entry);
            continue;
        }
        const fetched = try fetch(a, session, uid, true) orelse {
            report.vanished += 1;
            continue;
        };
        if (fetched.body) |body| if (!try scope.containsBody(a, body)) continue;
        const added = try owner.importMail(a, collection, .{ .handle = handle, .flags = fetched.flags, .body = fetched.body });
        if (added) report.received += 1 else report.updated += 1;
    }
    if (previous_modseq != 0 and modseq >= previous_modseq) {
        if (modseq > previous_modseq and known.items.len != 0) {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            // CONDSTORE returns only UIDs changed since the compatible
            // completed checkpoint, including updates from other devices.
            const observed: ?FlagSet = fetchFlagSet(a, session, "1:*", previous_modseq) catch |err| switch (err) {
                error.ImapCommandRejected => null,
                else => return err,
            };
            if (observed) |flags| {
                try applyKnownFlags(gpa, owner, collection, known.items, flags, true, &report);
            } else modseq = 0;
        }
        if (modseq == 0) try pullFlagBatches(gpa, owner, session, collection, known.items, &report);
    } else try pullFlagBatches(gpa, owner, session, collection, known.items, &report);
    try pullFlagBatches(gpa, owner, session, collection, needs_flags.items, &report);
    const checkpoint = local.imapCheckpoint(validity, modseq);
    report.removed = try owner.completeDelta(arena, collection, handles, true, &checkpoint);
    return report;
}

const KnownUid = struct { uid: u32, handle: []const u8, base: ?local.Flags };
const FlagSet = std.AutoHashMapUnmanaged(u32, []const []const u8);
const flag_batch_size = 256;

fn fetchFlagSet(arena: Allocator, session: *Session, set: []const u8, since: ?u64) !FlagSet {
    var tag: [24]u8 = undefined;
    const modifier = if (since) |value| try std.fmt.allocPrint(arena, " (CHANGEDSINCE {d})", .{value}) else "";
    const command = try std.fmt.allocPrint(arena, "UID FETCH {s} (UID FLAGS){s}", .{ set, modifier });
    const id = try session.beginCommand(&tag, command);
    var flags: FlagSet = .empty;
    while (try session.readResponse(id)) |line| {
        if (!std.ascii.startsWithIgnoreCase(line, "* ") or std.ascii.findIgnoreCase(line, " FETCH (") == null) continue;
        if (try literalLength(line) != null or line[line.len - 1] != ')') return error.UnexpectedFetchResponse;
        var fetched: Fetched = .{};
        try parseFetchAttributes(arena, &fetched, line);
        const uid = fetched.uid orelse continue; // Unsolicited sequence-number-only flag update.
        if (uid == 0) return error.InvalidUid;
        try flags.put(arena, uid, fetched.flags orelse return error.MissingFlags);
    }
    return flags;
}

fn applyKnownFlags(gpa: Allocator, owner: local.Owner, collection: local.Collection, known: []const KnownUid, observed: FlagSet, incremental: bool, report: *Report) !void {
    var remaining = known;
    while (remaining.len != 0) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var changes: std.ArrayList(local.FlagObservation) = .empty;
        const count = @min(flag_batch_size, remaining.len);
        for (remaining[0..count]) |entry| {
            try Io.checkCancel(owner.store.io);
            const flags = observed.get(entry.uid) orelse {
                if (!incremental) report.vanished += 1;
                continue;
            };
            const incoming = try local.Flags.encode(a, flags);
            if (entry.base == null or !entry.base.?.eql(incoming)) try changes.append(a, .{ .handle = entry.handle, .flags = incoming });
            report.updated += 1;
        }
        try owner.importFlags(a, collection, changes.items);
        remaining = remaining[count..];
    }
}

/// Without CONDSTORE, a UID set amortizes the server round trip across
/// hundreds of known messages instead of issuing one command per message.
fn pullFlagBatches(gpa: Allocator, owner: local.Owner, session: *Session, collection: local.Collection, known: []const KnownUid, report: *Report) !void {
    var remaining = known;
    while (remaining.len != 0) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const count = @min(flag_batch_size, remaining.len);
        const batch = remaining[0..count];
        const handles = try a.alloc([]const u8, count);
        for (batch, handles) |entry, *handle| handle.* = entry.handle;
        const observed = try fetchFlagSet(a, session, try mem.join(a, ",", handles), null);
        try applyKnownFlags(gpa, owner, collection, batch, observed, false, report);
        remaining = remaining[count..];
    }
}

fn pullEpoch(gpa: Allocator, arena: Allocator, io: Io, owner: local.Owner, session: *Session, collection: local.Collection, selected: SelectedMailbox) !Report {
    const lock = try owner.store.lock(arena, "objects.lock", .shared, false);
    defer lock.close(io);
    const uids: []const u32 = if (selected.exists == 0) &.{} else try search(arena, session, selected.exists != null);
    const messages = try arena.alloc(local.EpochMessage, uids.len);
    for (uids, messages) |uid, *message| {
        try Io.checkCancel(io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const fetched = (try fetch(scratch.allocator(), session, uid, true)) orelse return error.ImapEpochListingChanged;
        message.* = try owner.stageEpochMessage(arena, scratch.allocator(), uid, fetched.flags, fetched.body.?);
    }
    // Recheck after the scan. An epoch change during recovery cannot commit
    // a partial mapping from different handle spaces.
    if (try selectMailbox(arena, session, collection.remote_id, true) != selected.validity) return error.UidValidityChanged;
    const rebuilt = try owner.recoverImapEpoch(gpa, arena, collection, selected.validity, messages);
    return .{ .received = rebuilt.received, .updated = rebuilt.updated, .removed = rebuilt.removed };
}

/// LIST names are kept in the server's wire representation, as upstream
/// Neverest does, so existing collection ids remain stable.
fn listMailboxes(arena: Allocator, session: *Session, config: himalaya.config.Config, name: []const u8, store: local.Store) ![]local.Collection {
    var tag: [24]u8 = undefined;
    const id = try session.beginCommand(&tag, "LIST \"\" \"*\"");
    var result: std.ArrayList(local.Collection) = .empty;
    const prefix = try mem.concat(arena, u8, &.{ try store.sourceId(arena, "imap"), "/" });
    while (try session.readResponse(id)) |line| {
        if (!std.ascii.startsWithIgnoreCase(line, "* LIST (")) continue;
        const end = mem.findScalarPos(u8, line, "* LIST (".len, ')') orelse return error.InvalidMailboxList;
        const attributes = line["* LIST (".len..end];
        var words = mem.tokenizeScalar(u8, attributes, ' ');
        var selectable = true;
        var role: ?[]const u8 = null;
        while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "\\Noselect") or std.ascii.eqlIgnoreCase(word, "\\NonExistent")) selectable = false;
            for ([_][]const u8{ "sent", "drafts", "trash", "junk", "all", "archive", "flagged" }) |candidate| {
                if (word.len == candidate.len + 1 and word[0] == '\\' and std.ascii.eqlIgnoreCase(word[1..], candidate)) role = candidate;
            }
        }
        // First token after the attributes is the hierarchy delimiter.
        const delimiter = try mailboxToken(arena, line[end + 1 ..]);
        const rest = mem.trimStart(u8, delimiter.rest, " ");
        var mailbox: []const u8 = undefined;
        if (rest.len > 0 and rest[0] == '{') {
            const length = (try literalLength(rest)) orelse return error.InvalidMailboxList;
            if (length == 0 or length > 64 * 1024) return error.InvalidMailboxList;
            const bytes = try arena.alloc(u8, length);
            try session.readLiteral(bytes);
            const trailer = (try session.readResponse(id)) orelse return error.InvalidMailboxList;
            if (trailer.len != 0) return error.InvalidMailboxList;
            mailbox = bytes;
        } else {
            const token = try mailboxToken(arena, rest);
            if (mem.trim(u8, token.rest, " ").len != 0) return error.InvalidMailboxList;
            mailbox = token.value;
        }
        if (!selectable) continue;
        if (mailbox.len == 0 or mem.findAny(u8, mailbox, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(mailbox)) return error.InvalidMailboxList;
        if (std.ascii.eqlIgnoreCase(mailbox, "INBOX")) {
            mailbox = "INBOX";
            role = "inbox";
        }
        if (role == null) {
            for ([_][]const u8{ "inbox", "sent", "drafts", "trash", "junk", "archive" }) |candidate| {
                const key = try std.fmt.allocPrint(arena, "mailbox.alias.{s}", .{candidate});
                const configured = config.string(arena, name, key) orelse continue;
                const wire = if (mem.startsWith(u8, configured, prefix)) configured[prefix.len..] else configured;
                if (mem.eql(u8, wire, mailbox)) {
                    role = candidate;
                    break;
                }
            }
        }
        for (result.items) |existing| if (mem.eql(u8, existing.remote_id, mailbox)) return error.DuplicateMailbox;
        try result.append(arena, .{ .source = "imap", .remote_id = mailbox, .name = mailbox, .role = role });
    }
    if (result.items.len == 0) return error.NoSelectableMailboxes;
    return result.toOwnedSlice(arena);
}

const Token = struct { value: []const u8, rest: []const u8 };

fn mailboxToken(arena: Allocator, input: []const u8) !Token {
    const text = mem.trimStart(u8, input, " ");
    if (text.len == 0) return error.InvalidMailboxList;
    if (text[0] != '"') {
        const end = mem.findScalar(u8, text, ' ') orelse text.len;
        return .{ .value = try arena.dupe(u8, text[0..end]), .rest = text[end..] };
    }
    var decoded: std.ArrayList(u8) = .empty;
    var index: usize = 1;
    while (index < text.len) : (index += 1) {
        if (text[index] == '"') return .{ .value = try decoded.toOwnedSlice(arena), .rest = text[index + 1 ..] };
        if (text[index] == '\\') {
            index += 1;
            if (index == text.len or (text[index] != '\\' and text[index] != '"')) return error.InvalidMailboxList;
        }
        try decoded.append(arena, text[index]);
    }
    return error.InvalidMailboxList;
}

const SelectedMailbox = struct { validity: u32, modseq: ?u64, exists: ?u32 };

fn selectMailbox(arena: Allocator, session: *Session, mailbox: []const u8, readonly: bool) !u32 {
    return (try selectMailboxState(arena, session, mailbox, readonly, false)).validity;
}

fn selectMailboxState(arena: Allocator, session: *Session, mailbox: []const u8, readonly: bool, condstore: bool) !SelectedMailbox {
    var tag: [24]u8 = undefined;
    const command = try std.fmt.allocPrint(arena, "{s} {s}{s}", .{ if (readonly) "EXAMINE" else "SELECT", try carillon.imap.quote(arena, mailbox), if (condstore) " (CONDSTORE)" else "" });
    const id = try session.beginCommand(&tag, command);
    var validity: ?u32 = null;
    var modseq: ?u64 = null;
    var exists: ?u32 = null;
    var no_modseq = false;
    while (true) {
        const reply = try session.readReply(id);
        const line = switch (reply) {
            .data => |value| value,
            .complete => |value| value,
        };
        if (std.ascii.findIgnoreCase(line, "[UIDVALIDITY ")) |start| {
            const rest = line[start + "[UIDVALIDITY ".len ..];
            const end = mem.findScalar(u8, rest, ']') orelse return error.InvalidUidValidity;
            validity = try std.fmt.parseInt(u32, rest[0..end], 10);
        }
        if (std.ascii.startsWithIgnoreCase(line, "* ")) {
            var words = mem.tokenizeAny(u8, line[2..], " \t");
            if (words.next()) |count| if (words.next()) |kind| {
                if (std.ascii.eqlIgnoreCase(kind, "EXISTS")) exists = std.fmt.parseInt(u32, count, 10) catch return error.InvalidImapExists;
            };
        }
        if (condstore) {
            if (std.ascii.findIgnoreCase(line, "[NOMODSEQ]") != null) no_modseq = true;
            if (std.ascii.findIgnoreCase(line, "[HIGHESTMODSEQ ")) |start| {
                const rest = line[start + "[HIGHESTMODSEQ ".len ..];
                const end = mem.findScalar(u8, rest, ']') orelse return error.InvalidImapModseq;
                const value = std.fmt.parseInt(u64, rest[0..end], 10) catch return error.InvalidImapModseq;
                if (value == 0) return error.InvalidImapModseq;
                modseq = value;
            }
        }
        if (!readonly and std.ascii.findIgnoreCase(line, "[READ-ONLY]") != null) return error.ImapMailboxReadOnly;
        if (reply == .complete) break;
    }
    const result = validity orelse return error.MissingUidValidity;
    if (result == 0) return error.InvalidUidValidity;
    return .{ .validity = result, .modseq = if (no_modseq) null else modseq, .exists = exists };
}

fn search(arena: Allocator, session: *Session, count_known: bool) ![]u32 {
    return searchCriteria(arena, session, "ALL") catch |err| switch (err) {
        error.MissingSearchResponse, error.InvalidSearchResponse => if (count_known) try enumerateUids(arena, session) else return err,
        else => return err,
    };
}

fn searchCriteria(arena: Allocator, session: *Session, criteria: []const u8) ![]u32 {
    var tag: [24]u8 = undefined;
    const id = try session.beginCommand(&tag, try std.fmt.allocPrint(arena, "UID SEARCH {s}", .{criteria}));
    var uids: std.ArrayList(u32) = .empty;
    var received = false;
    while (try session.readResponse(id)) |line| {
        if (try parseSearchResponse(arena, &uids, line, id, session.observedMessageCount())) received = true;
    }
    if (!received) return error.MissingSearchResponse;
    return finishSearch(try uids.toOwnedSlice(arena));
}

/// A successful command with no SEARCH result is not proof that a nonempty
/// folder is empty. Ask for all wire UIDs and require the observed count to
/// agree before the result can authorize remote-absence reconciliation.
fn enumerateUids(arena: Allocator, session: *Session) ![]u32 {
    var tag: [24]u8 = undefined;
    const id = try session.beginCommand(&tag, "UID FETCH 1:* (UID)");
    var found: std.AutoHashMapUnmanaged(u32, void) = .empty;
    while (try session.readResponse(id)) |line| {
        if (!std.ascii.startsWithIgnoreCase(line, "* ") or std.ascii.findIgnoreCase(line, " FETCH (") == null) continue;
        if (try literalLength(line) != null or line[line.len - 1] != ')') return error.UnexpectedFetchResponse;
        var fetched: Fetched = .{};
        try parseFetchAttributes(arena, &fetched, line);
        if (fetched.uid) |uid| {
            if (uid == 0) return error.InvalidUid;
            try found.put(arena, uid, {});
        }
    }
    if (session.observedMessageCount() != @as(?u64, found.count())) return error.MissingSearchResponse;
    const uids = try arena.alloc(u32, found.count());
    var keys = found.keyIterator();
    for (uids) |*uid| uid.* = keys.next().?.*;
    return finishSearch(uids);
}

fn finishSearch(result: []u32) ![]u32 {
    mem.sortUnstable(u32, result, {}, struct {
        fn descending(_: void, a: u32, b: u32) bool {
            return a > b;
        }
    }.descending);
    if (result.len > 1) {
        for (result[1..], result[0 .. result.len - 1]) |current, previous| {
            if (current == previous) return error.DuplicateUid;
        }
    }
    return result;
}

fn parseSearchResponse(arena: Allocator, uids: *std.ArrayList(u32), raw: []const u8, tag: []const u8, mailbox_count: ?u64) !bool {
    var words = mem.tokenizeAny(u8, raw, " \t");
    if (!mem.eql(u8, words.next() orelse return false, "*")) return false;
    const kind = words.next() orelse return false;
    if (std.ascii.eqlIgnoreCase(kind, "SEARCH")) {
        while (words.next()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "(MODSEQ")) {
                const value = words.next() orelse return error.InvalidSearchResponse;
                if (!mem.endsWith(u8, value, ")") or words.next() != null) return error.InvalidSearchResponse;
                _ = std.fmt.parseInt(u64, value[0 .. value.len - 1], 10) catch return error.InvalidSearchResponse;
                break;
            }
            const uid = std.fmt.parseInt(u32, word, 10) catch return error.InvalidSearchResponse;
            if (uid == 0) return error.InvalidUid;
            try uids.append(arena, uid);
        }
        return true;
    }
    if (!std.ascii.eqlIgnoreCase(kind, "ESEARCH")) return false;
    var indicator = words.next() orelse return error.InvalidSearchResponse;
    if (std.ascii.eqlIgnoreCase(indicator, "(TAG")) {
        const correlated = words.next() orelse return error.InvalidSearchResponse;
        if (correlated.len < 3 or correlated[0] != '"' or !mem.endsWith(u8, correlated, "\")")) return error.InvalidSearchResponse;
        if (!mem.eql(u8, correlated[1 .. correlated.len - 2], tag)) return false;
        indicator = words.next() orelse return error.InvalidSearchResponse;
    }
    if (!std.ascii.eqlIgnoreCase(indicator, "UID")) return error.InvalidSearchResponse;
    var count: ?u64 = null;
    var all: ?[]const u8 = null;
    var nonempty = false;
    while (words.next()) |item| {
        const value = words.next() orelse return error.InvalidSearchResponse;
        if (std.ascii.eqlIgnoreCase(item, "ALL")) {
            if (all != null) return error.InvalidSearchResponse;
            all = value;
        } else if (std.ascii.eqlIgnoreCase(item, "COUNT")) {
            if (count != null) return error.InvalidSearchResponse;
            count = std.fmt.parseInt(u64, value, 10) catch return error.InvalidSearchResponse;
        } else if (std.ascii.eqlIgnoreCase(item, "MIN") or std.ascii.eqlIgnoreCase(item, "MAX")) {
            nonempty = true;
            if ((std.fmt.parseInt(u32, value, 10) catch return error.InvalidSearchResponse) == 0) return error.InvalidSearchResponse;
        } else if (std.ascii.eqlIgnoreCase(item, "MODSEQ")) {
            _ = std.fmt.parseInt(u64, value, 10) catch return error.InvalidSearchResponse;
        } else return error.InvalidSearchResponse;
    }
    if (all) |set| {
        const before = uids.items.len;
        // A compressed UID set cannot contain more entries than the selected
        // mailbox (or its own declared COUNT).
        const limit = @min(count orelse std.math.maxInt(u64), mailbox_count orelse std.math.maxInt(u64));
        if (limit == std.math.maxInt(u64)) return error.InvalidSearchResponse;
        try appendSearchUidSet(arena, uids, set, limit);
        if (count) |expected| if (uids.items.len - before != expected) return error.InvalidSearchResponse;
    } else if (nonempty or (count orelse 0) != 0) return error.MissingSearchResponse;
    return true;
}

fn appendSearchUidSet(arena: Allocator, uids: *std.ArrayList(u32), set: []const u8, limit: u64) !void {
    var parts = mem.splitScalar(u8, set, ',');
    var total: u64 = 0;
    while (parts.next()) |part| {
        const colon = mem.findScalar(u8, part, ':');
        const first = std.fmt.parseInt(u32, if (colon) |i| part[0..i] else part, 10) catch return error.InvalidSearchResponse;
        const last = if (colon) |i| std.fmt.parseInt(u32, part[i + 1 ..], 10) catch return error.InvalidSearchResponse else first;
        if (first == 0 or last == 0) return error.InvalidUid;
        const size = @as(u64, @max(first, last)) - @min(first, last) + 1;
        total = std.math.add(u64, total, size) catch return error.InvalidSearchResponse;
        if (total > limit) return error.InvalidSearchResponse;
        try uids.ensureUnusedCapacity(arena, @intCast(size));
        var uid = @min(first, last);
        while (true) {
            uids.appendAssumeCapacity(uid);
            if (uid == @max(first, last)) break;
            uid += 1;
        }
    }
}

/// Enumerate all UIDs independently for absence reconciliation. These search
/// results narrow only hydration. A server rejecting either date search is
/// handled by inspecting Date headers of the full enumeration instead.
fn scopedCandidates(arena: Allocator, session: *Session, scope: local.mail_scope.Scope) !?std.AutoHashMapUnmanaged(u32, void) {
    const dated = searchCriteria(arena, session, try std.fmt.allocPrint(arena, "SENTSINCE {s}", .{try scope.imapDay(arena)})) catch |err| switch (err) {
        error.ImapCommandRejected, error.MissingSearchResponse, error.InvalidSearchResponse => return null,
        else => return err,
    };
    const undated = searchCriteria(arena, session, "NOT HEADER Date \"\"") catch |err| switch (err) {
        error.ImapCommandRejected, error.MissingSearchResponse, error.InvalidSearchResponse => return null,
        else => return err,
    };
    var result: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (dated) |uid| try result.put(arena, uid, {});
    for (undated) |uid| try result.put(arena, uid, {});
    return result;
}

const Fetched = struct {
    uid: ?u32 = null,
    flags: ?[]const []const u8 = null,
    body: ?[]const u8 = null,
};

const FetchResult = struct { flags: []const []const u8, body: ?[]const u8 };
const FetchContent = enum { flags, body, date };

fn fetch(arena: Allocator, session: *Session, uid: u32, include_body: bool) !?FetchResult {
    return fetchContent(arena, session, uid, if (include_body) .body else .flags);
}

fn fetchContent(arena: Allocator, session: *Session, uid: u32, content: FetchContent) !?FetchResult {
    var tag: [24]u8 = undefined;
    const section = switch (content) {
        .flags => "",
        .body => " BODY.PEEK[]",
        .date => " BODY.PEEK[HEADER.FIELDS (DATE)]",
    };
    const command = try std.fmt.allocPrint(arena, "UID FETCH {d} (UID FLAGS{s})", .{ uid, section });
    const id = try session.beginCommand(&tag, command);
    var result: Fetched = .{};
    var reading_fetch = false;
    var saw_fetch = false;
    while (try session.readResponse(id)) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "* ") and std.ascii.findIgnoreCase(line, " FETCH (") != null) {
            if (saw_fetch) return error.UnexpectedFetchResponse;
            reading_fetch = true;
            saw_fetch = true;
        }
        if (!reading_fetch) continue;
        try parseFetchAttributes(arena, &result, line);
        if (try literalLength(line)) |length| {
            if (content == .flags or result.body != null or length > himalaya.mail.max_message_bytes) return error.UnexpectedLiteral;
            const bytes = try arena.alloc(u8, length);
            try session.readLiteral(bytes);
            result.body = bytes;
            continue;
        }
        if (line.len > 0 and line[line.len - 1] == ')') reading_fetch = false;
    }
    if (!saw_fetch) return null; // The UID disappeared between SEARCH and FETCH.
    if (reading_fetch or result.uid == null or result.uid.? != uid) return error.UnexpectedFetchResponse;
    if (content != .flags and result.body == null) return error.MessageBodyRequired;
    return .{ .flags = result.flags orelse return error.MissingFlags, .body = result.body };
}

fn parseFetchAttributes(arena: Allocator, fetched: *Fetched, line: []const u8) !void {
    // FETCH attributes can occur in either order, including after a literal.
    var flag_range: ?struct { start: usize, end: usize } = null;
    if (std.ascii.findIgnoreCase(line, "FLAGS (")) |start| {
        const contents = line[start + "FLAGS (".len ..];
        const end = mem.findScalar(u8, contents, ')') orelse return error.MissingFlags;
        flag_range = .{ .start = start, .end = start + "FLAGS (".len + end };
        var entries: std.ArrayList([]const u8) = .empty;
        var flags = mem.tokenizeScalar(u8, contents[0..end], ' ');
        while (flags.next()) |flag| try entries.append(arena, try arena.dupe(u8, flag));
        fetched.flags = try entries.toOwnedSlice(arena);
    }
    var offset: usize = 0;
    while (std.ascii.findIgnoreCasePos(line, offset, "UID ")) |start| {
        offset = start + "UID ".len;
        if (start > 0 and line[start - 1] != ' ' and line[start - 1] != '(') continue;
        if (flag_range) |range| if (start >= range.start and start <= range.end) continue;
        var words = mem.tokenizeAny(u8, line[offset..], " ()\t");
        const uid = try std.fmt.parseInt(u32, words.next() orelse return error.InvalidUid, 10);
        if (fetched.uid != null and fetched.uid.? != uid) return error.UnexpectedFetchResponse;
        fetched.uid = uid;
    }
}

fn literalLength(line: []const u8) !?usize {
    if (line.len == 0 or line[line.len - 1] != '}') return null;
    const start = mem.findScalarLast(u8, line, '{') orelse return error.InvalidLiteral;
    var raw = line[start + 1 .. line.len - 1];
    if (raw.len > 0 and raw[raw.len - 1] == '+') raw = raw[0 .. raw.len - 1];
    if (raw.len == 0) return error.InvalidLiteral;
    return std.fmt.parseInt(usize, raw, 10) catch return error.InvalidLiteral;
}

test "IMAP FETCH parses flags and UID around a body literal" {
    const arena = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(arena);
    defer state.deinit();
    const a = state.allocator();
    var fetched: Fetched = .{};
    try parseFetchAttributes(a, &fetched, "* 2 FETCH (FLAGS (\\Seen keyword UID) BODY[] {100}");
    try std.testing.expectEqual(@as(?usize, 100), try literalLength("* 2 FETCH (FLAGS (\\Seen keyword) BODY[] {100}"));
    try parseFetchAttributes(a, &fetched, " UID 99)");
    try std.testing.expectEqual(@as(?u32, 99), fetched.uid);
    try std.testing.expectEqualStrings("\\Seen", fetched.flags.?[0]);
    try std.testing.expectEqualStrings("keyword", fetched.flags.?[1]);
}

test "IMAP SEARCH accepts empty and extended UID result formats without guessing incomplete listings" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var uids: std.ArrayList(u32) = .empty;
    try std.testing.expect(try parseSearchResponse(arena, &uids, "* SEARCH  \t", "C2", 0));
    try std.testing.expect(try parseSearchResponse(arena, &uids, "* ESEARCH (TAG \"C2\") UID COUNT 0", "C2", 12));
    try std.testing.expect(!try parseSearchResponse(arena, &uids, "* ESEARCH (TAG \"C1\") UID ALL 3:8", "C2", 12));
    try std.testing.expect(try parseSearchResponse(arena, &uids, "* ESEARCH (TAG \"C2\") UID COUNT 4 ALL 8:6,10 MODSEQ 23", "C2", 12));
    try std.testing.expectEqualSlices(u32, &.{ 10, 8, 7, 6 }, try finishSearch(uids.items));
    var invalid: std.ArrayList(u32) = .empty;
    try std.testing.expectError(error.InvalidSearchResponse, parseSearchResponse(arena, &invalid, "* ESEARCH UID COUNT 2 ALL 1:5", "C2", 12));
    try std.testing.expectError(error.MissingSearchResponse, parseSearchResponse(arena, &invalid, "* ESEARCH UID COUNT 2", "C2", 12));
    try std.testing.expectError(error.InvalidSearchResponse, parseSearchResponse(arena, &invalid, "* ESEARCH ALL 1:2", "C2", 12));
}

fn pushAll(gpa: Allocator, io: Io, owner: local.Owner, session: *Session, collections: []const local.Collection) !PushReport {
    var report: PushReport = .{};
    for (collections) |collection| {
        if (!owner.store.permits(collection, .create)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        try placements.stageLacking(owner, scratch.allocator(), collection);
    }
    // A relocation is safe only after its destination has a real UID.
    for (collections) |collection| {
        if (!owner.store.permits(collection, .create)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        for (try placements.pending(owner, scratch.allocator(), collection)) |item| {
            if (item.deleted or item.conflicted or item.base_present or item.refusal != null) continue;
            try Io.checkCancel(io);
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try createRemote(operation.allocator(), owner, session, collection, item)) report.created += 1;
        }
    }
    for (collections) |collection| {
        if (!owner.store.permits(collection, .flags)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var selected = false;
        for (try placements.pending(owner, arena, collection)) |item| {
            if (item.deleted or item.conflicted or !item.base_present or item.refusal != null or !item.known) continue;
            if (item.base_known and sameFlags(item.flags, item.base_flags)) continue;
            const uid = std.fmt.parseInt(u32, item.handle, 10) catch continue;
            if (uid == 0) continue;
            if (!selected) {
                const validity = try selectMailbox(arena, session, collection.remote_id, false);
                try owner.recordImapEpoch(arena, collection.remote_id, validity);
                selected = true;
            }
            var operation = std.heap.ArenaAllocator.init(gpa);
            defer operation.deinit();
            if (try pushFlags(operation.allocator(), owner, session, collection, item, uid)) report.flags += 1;
        }
    }
    for (collections) |collection| {
        if (!owner.store.permits(collection, .delete)) continue;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var selected = false;
        for (try placements.pending(owner, arena, collection)) |item| {
            if (!item.deleted or item.conflicted or !item.base_present or item.refusal != null) continue;
            if (!session.supportsUidPlus()) continue; // Never globally EXPUNGE unrelated messages.
            const uid = std.fmt.parseInt(u32, item.handle, 10) catch continue;
            if (uid == 0 or try placements.hasPendingDestination(owner, arena, collection, item)) continue;
            if (!selected) {
                const validity = try selectMailbox(arena, session, collection.remote_id, false);
                try owner.recordImapEpoch(arena, collection.remote_id, validity);
                selected = true;
            }
            try session.command(try std.fmt.allocPrint(arena, "UID STORE {d} +FLAGS.SILENT (\\Deleted)", .{uid}));
            try session.command(try std.fmt.allocPrint(arena, "UID EXPUNGE {d}", .{uid}));
            try placements.removed(owner, arena, collection, item);
            report.removed += 1;
        }
    }
    for (collections) |collection| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        report.pending += (try placements.pending(owner, scratch.allocator(), collection)).len;
    }
    return report;
}

fn sameFlags(a: local.Flags, b: local.Flags) bool {
    return a.marks == b.marks and mem.eql(u8, a.keywords, b.keywords);
}

fn pushFlags(arena: Allocator, owner: local.Owner, session: *Session, collection: local.Collection, item: placements.Pending, uid: u32) !bool {
    const hydrated = try owner.hasBody(arena, collection, item.handle);
    const current = (try fetch(arena, session, uid, !hydrated)) orelse {
        try placements.removed(owner, arena, collection, item);
        return false;
    };
    const remote = try local.Flags.encode(arena, current.flags);
    const desired = if (item.base_known) try local.Flags.merge(arena, item.base_flags, item.flags, remote) else item.flags;
    _ = try owner.importMail(arena, collection, .{ .handle = item.handle, .body = current.body, .flags = current.flags });
    if (sameFlags(remote, desired)) return false;

    const old = try himalaya.mail.decodeFlags(arena, @intCast(remote.marks), remote.keywords);
    const next = try himalaya.mail.decodeFlags(arena, @intCast(desired.marks), desired.keywords);
    var add: std.ArrayList([]const u8) = .empty;
    var remove: std.ArrayList([]const u8) = .empty;
    for (next) |flag| if (!himalaya.mail.hasFlag(old, flag)) try add.append(arena, flag);
    for (old) |flag| if (!himalaya.mail.hasFlag(next, flag)) try remove.append(arena, flag);
    if (add.items.len > 0) {
        try session.command(try std.fmt.allocPrint(arena, "UID STORE {d} +FLAGS.SILENT {s}", .{ uid, try flagList(arena, add.items) }));
    }
    if (remove.items.len > 0) {
        try session.command(try std.fmt.allocPrint(arena, "UID STORE {d} -FLAGS.SILENT {s}", .{ uid, try flagList(arena, remove.items) }));
    }
    const observed = (try fetch(arena, session, uid, false)) orelse {
        try placements.removed(owner, arena, collection, item);
        return false;
    };
    _ = try owner.importMail(arena, collection, .{ .handle = item.handle, .flags = observed.flags });
    return true;
}

fn flagList(arena: Allocator, flags: []const []const u8) ![]const u8 {
    for (flags) |flag| {
        if (flag.len == 0) return error.InvalidImapFlag;
        if (flag[0] == '\\') {
            if (!himalaya.mail.hasFlag(&.{ "\\Seen", "\\Answered", "\\Flagged", "\\Draft", "\\Deleted" }, flag)) return error.InvalidImapFlag;
        } else {
            for (flag) |byte| if (byte <= 0x20 or byte >= 0x7f or mem.findScalar(u8, "(){}%*\"\\\\]", byte) != null) {
                return error.InvalidImapFlag;
            };
        }
    }
    return std.fmt.allocPrint(arena, "({s})", .{try mem.join(arena, " ", flags)});
}

fn createRemote(arena: Allocator, owner: local.Owner, session: *Session, collection: local.Collection, item: placements.Pending) !bool {
    const store = owner.store;
    if (try placements.origin(owner, arena, collection, item)) |origin| {
        const prefix = try mem.concat(arena, u8, &.{ try store.sourceId(arena, "imap"), "/" });
        if (!mem.startsWith(u8, origin.collection, prefix)) return error.InvalidImapSource;
        const mailbox = origin.collection[prefix.len..];
        if (!store.policy.rules(collection.source).includes(mailbox)) return false;
        const uid = try std.fmt.parseInt(u32, origin.handle, 10);
        if (uid == 0) return error.InvalidUid;
        const validity = try selectMailbox(arena, session, mailbox, false);
        try owner.recordImapEpoch(arena, mailbox, validity);
        if (try fetch(arena, session, uid, false)) |current| {
            const command = try std.fmt.allocPrint(arena, "UID COPY {d} {s}", .{ uid, try carillon.imap.quote(arena, collection.remote_id) });
            try placements.beginDelivery(owner, arena, collection, item);
            const reply = execute(session, command) catch |err| switch (err) {
                error.ImapCommandRejected => {
                    try placements.rejectDelivery(owner, arena, collection, item);
                    return false;
                },
                else => return err,
            };
            const assigned = (try assignedUid(reply, uid)) orelse return false;
            try owner.recordImapEpoch(arena, collection.remote_id, assigned.validity);
            try placements.land(owner, arena, collection, item, try std.fmt.allocPrint(arena, "{d}", .{assigned.uid}), try local.Flags.encode(arena, current.flags));
            return true;
        }
    }

    if (!store.scope.contains(item.date)) return false;
    const hash = item.hash orelse return false;
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    const body = producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject => return false,
        else => return err,
    };
    const flags = if (item.known) try himalaya.mail.decodeFlags(arena, @intCast(item.flags.marks), item.flags.keywords) else &.{};
    const command = try std.fmt.allocPrint(arena, "APPEND {s} {s} {{{d}}}", .{ try carillon.imap.quote(arena, collection.remote_id), try flagList(arena, flags), body.len });
    try placements.beginDelivery(owner, arena, collection, item);
    var tag_buffer: [24]u8 = undefined;
    const tag = try session.beginCommand(&tag_buffer, command);
    session.writeLiteral(tag, body) catch |err| switch (err) {
        error.ImapCommandRejected => {
            try placements.rejectDelivery(owner, arena, collection, item);
            return false;
        },
        else => return err,
    };
    const reply = finishCommand(session, tag) catch |err| switch (err) {
        error.ImapCommandRejected => {
            try placements.rejectDelivery(owner, arena, collection, item);
            return false;
        },
        else => return err,
    };
    const assigned = (try assignedUid(reply, null)) orelse return false;
    try owner.recordImapEpoch(arena, collection.remote_id, assigned.validity);
    try placements.land(owner, arena, collection, item, try std.fmt.allocPrint(arena, "{d}", .{assigned.uid}), if (item.known) item.flags else null);
    return true;
}

fn execute(session: *Session, command: []const u8) ![]const u8 {
    var tag_buffer: [24]u8 = undefined;
    return finishCommand(session, try session.beginCommand(&tag_buffer, command));
}

fn finishCommand(session: *Session, tag: []const u8) ![]const u8 {
    while (true) {
        switch (try session.readReply(tag)) {
            .data => |line| if (try literalLength(line) != null) return error.UnexpectedLiteral,
            .complete => |line| return line,
        }
    }
}

const Assigned = struct { validity: u32, uid: u32 };

fn assignedUid(line: []const u8, copied: ?u32) !?Assigned {
    const code = if (copied != null) "[COPYUID " else "[APPENDUID ";
    const start = std.ascii.findIgnoreCase(line, code) orelse return null;
    const rest = line[start + code.len ..];
    const end = mem.findScalar(u8, rest, ']') orelse return error.InvalidUidResponse;
    var words = mem.tokenizeScalar(u8, rest[0..end], ' ');
    const validity = try singleUid(words.next() orelse return error.InvalidUidResponse);
    if (copied) |source| {
        if (try singleUid(words.next() orelse return error.InvalidUidResponse) != source) return error.InvalidUidResponse;
    }
    const uid = try singleUid(words.next() orelse return error.InvalidUidResponse);
    if (words.next() != null) return error.InvalidUidResponse;
    return .{ .validity = validity, .uid = uid };
}

fn singleUid(text: []const u8) !u32 {
    var parts = mem.splitScalar(u8, text, ':');
    const first = try std.fmt.parseInt(u32, parts.first(), 10);
    if (first == 0) return error.InvalidUidResponse;
    if (parts.next()) |last| {
        if (try std.fmt.parseInt(u32, last, 10) != first or parts.next() != null) return error.InvalidUidResponse;
    }
    return first;
}

test "UIDPLUS response codes assign exactly one UID and flags reject command injection" {
    const arena = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    const a = scratch.allocator();
    try std.testing.expectEqual(@as(?Assigned, .{ .validity = 42, .uid = 5 }), try assignedUid("C1 OK [APPENDUID 42 5] Stored", null));
    try std.testing.expectEqual(@as(?Assigned, .{ .validity = 42, .uid = 9 }), try assignedUid("C2 OK [COPYUID 42 5 9:9] Copied", 5));
    try std.testing.expectError(error.InvalidUidResponse, assignedUid("C2 OK [COPYUID 42 5 9:10] Bad", 5));
    try std.testing.expectEqualStrings("(\\Seen keyword)", try flagList(a, &.{ "\\Seen", "keyword" }));
    try std.testing.expectError(error.InvalidImapFlag, flagList(a, &.{"bad)"}));
}
