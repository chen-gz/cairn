const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const mime = @import("mime.zig");
const account_config = @import("account_config.zig");
const himalaya = @import("himalaya");
pub const native = @import("neverest_sync");
const network_timeout = @import("carillon").timeout;
const sync_result = @import("sync_result.zig");
pub const sqlite = @import("sqlite.zig");
const rfc5322 = @import("rfc5322.zig");
const toml_util = @import("toml_util.zig");

pub const SendEmailRequest = rfc5322.SendEmailRequest;
pub const sanitizeHeaderValue = rfc5322.sanitizeHeaderValue;
pub const buildRfc5322 = rfc5322.buildRfc5322;
pub const buildRfc5322Draft = rfc5322.buildRfc5322Draft;
pub const accountConfigValue = toml_util.accountConfigValue;
pub const parseFromFromToml = toml_util.parseFromFromToml;

pub const max_sqlite_output = sqlite.max_sqlite_output;
pub const max_object_bytes: usize = 64 * 1024 * 1024; // 64 MiB

pub const AccountInfo = struct {
    name: []const u8,
    email: ?[]const u8 = null,
    mailboxes: usize,
    total: usize,
    unread: usize,
    is_default: bool,
};

pub const MailboxInfo = struct {
    name: []const u8,
    id: []const u8 = "",
    display_name: ?[]const u8 = null,
    source: ?[]const u8 = null,
    total: usize,
    unread: usize,
    role: ?[]const u8 = null,
};

pub const SyncMode = enum { full, queue_only, intents_only, pull_only };

/// Serializes sync and account setup, and wakes callers when the owner
/// releases the store. The callback is set once before the server starts.
pub const SyncGate = struct {
    running: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    completion: ?Completion = null,

    pub const Completion = struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque, Io) void,
    };

    pub fn acquire(self: *SyncGate) StoreError!void {
        if (self.running.swap(true, .acq_rel)) return error.SyncInProgress;
    }

    pub fn isRunning(self: *const SyncGate) bool {
        return self.running.load(.acquire);
    }

    pub fn release(self: *SyncGate, io: Io) void {
        self.mutex.lockUncancelable(io);
        self.running.store(false, .release);
        self.changed.broadcast(io);
        self.mutex.unlock(io);
        if (self.completion) |completion| completion.notify(completion.context, io);
    }

    pub fn waitUntilIdle(self: *SyncGate, io: Io, timeout: Io.Timeout) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const deadline = timeout.toDeadline(io);
        while (self.isRunning()) try self.changed.waitTimeout(io, &self.mutex, deadline);
    }
};

pub const SearchScope = enum {
    mailbox,
    account,
    all,
    inboxes,
};

pub const EmailSummary = struct {
    id: u64,
    account: []const u8,
    mailbox: []const u8,
    message_id: []const u8,
    subject: []const u8,
    from: []const u8,
    from_name: []const u8,
    date: []const u8,
    size: u64,
    has_attachment: bool,
    flags: []const []const u8,
};

pub const EmailResponse = struct {
    account: []const u8,
    mailbox: []const u8,
    id: u64,
    flags: []const []const u8,
    subject: []const u8,
    from: []const u8,
    to: []const u8,
    cc: []const u8,
    date: []const u8,
    message_id: []const u8,
    text_body: ?[]const u8,
    html_body: ?[]const u8,
    attachments: []const mime.Attachment,
    headers: []const mime.Header,
};

pub const ListResult = struct {
    account: []const u8,
    mailbox: []const u8,
    scope: []const u8,
    query: ?[]const u8 = null,
    total: usize,
    unread: usize,
    offset: usize,
    limit: usize,
    emails: []const EmailSummary,
};

pub const StoreError = error{
    AccountNotFound,
    AmbiguousEmailId,
    AmbiguousMailbox,
    InvalidObjectHash,
    BodyNotHydrated,
    SqliteFailed,
    InvalidSqlInput,
    InvalidArg,
    SyncFailed,
    HimalayaFailed,
    SendConfigMissing,
    StoreConfigMismatch,
    SyncInProgress,
};

pub const QueueEmailResponse = struct {
    account: []const u8,
    row: u64,
    kind: []const u8,
    collection: []const u8,
    subject: []const u8,
    from: []const u8,
    to: []const u8,
    cc: []const u8,
    date: []const u8,
    message_id: []const u8,
    text_body: ?[]const u8,
    html_body: ?[]const u8,
    attachments: []const mime.Attachment,
    headers: []const mime.Header,
};

/// SQL predicate hiding items that already have a pending (non-parked) `move` or `remove`
/// queued for their `(collection, seq)` so refreshes stay consistent before Sync.
const not_pending_removal_sql =
    \\NOT EXISTS (
    \\  SELECT 1 FROM queue qr
    \\  WHERE qr.error IS NULL
    \\    AND qr.action IN ('move', 'remove')
    \\    AND qr.collection = i.collection
    \\    AND json_extract(qr.payload, '$.seq') = i.seq
    \\)
;

/// SQL predicate hiding Neverest `\x01dup:` shadow rows created when moving an item
/// into a collection (e.g. Gmail `[Gmail]/All Mail`) that already holds the same message.
const not_dup_shadow_sql =
    \\NOT EXISTS (
    \\  SELECT 1 FROM bindings bd
    \\  WHERE bd.item = i.id
    \\    AND bd.handle LIKE char(1) || 'dup:%'
    \\)
;

const visible_item_sql = not_pending_removal_sql ++ " AND " ++ not_dup_shadow_sql;

// A mailbox name is a convenient route key while unique in its account.
// Named sources can expose the same folder name; use the storage identity
// for those folders so their local sequences cannot be confused.
const mailbox_route_sql = "CASE WHEN EXISTS (SELECT 1 FROM collections other WHERE other.account=c.account AND other.kind=c.kind AND other.name=c.name AND other.id<>c.id) THEN c.id ELSE c.name END";

// Latest non-parked queued flags take precedence over the stored marks.
const pending_flags_sql =
    "(SELECT json_extract(q.payload, '$.flags') FROM queue q " ++
    "WHERE q.collection = i.collection AND q.action = 'set-flags' AND q.error IS NULL " ++
    "AND json_extract(q.payload, '$.seq') = i.seq " ++
    "AND json_type(q.payload, '$.flags') = 'array' ORDER BY q.id DESC LIMIT 1)";
const effective_unread_sql =
    "coalesce((SELECT NOT EXISTS (SELECT 1 FROM json_each(p.flags) WHERE value = char(92) || 'Seen') " ++
    "FROM (SELECT " ++ pending_flags_sql ++ " AS flags) p WHERE p.flags IS NOT NULL), (i.marks & 1) = 0)";

/// SQL predicate hiding Gmail's redundant Important mailbox across accounts, mailboxes, and listings.
const visible_collection_sql =
    "NOT (lower(coalesce(c.name, '')) = '[gmail]/important' OR (lower(coalesce(c.account, '')) = 'gmail' AND lower(coalesce(c.name, '')) = 'important'))";

pub fn isHiddenMailbox(mailbox: []const u8, account: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(mailbox, "[Gmail]/Important")) return true;
    return std.ascii.eqlIgnoreCase(account, "gmail") and std.ascii.eqlIgnoreCase(mailbox, "Important");
}

pub const Store = struct {
    io: Io,
    store_root: []const u8,
    default_account: ?[]const u8 = null,
    xdg_config_home: []const u8 = "",
    home_dir: []const u8 = "",
    gpa: Allocator = std.heap.page_allocator,
    sync_options: native.graph.Options = .{},
    write_mutex: ?*Io.Mutex = null,
    sync_gate: ?*SyncGate = null,
    db_pool: ?*sqlite.Pool = null,

    pub fn beginSync(self: Store) StoreError!void {
        if (self.sync_gate) |gate| try gate.acquire();
    }

    pub fn endSync(self: Store) void {
        if (self.sync_gate) |gate| gate.release(self.io);
    }

    pub fn waitUntilIdle(self: Store, timeout: Io.Timeout) !void {
        if (self.sync_gate) |gate| try gate.waitUntilIdle(self.io, timeout);
    }

    pub fn dbPath(self: Store, arena: Allocator) ![]u8 {
        return std.fmt.allocPrint(arena, "{s}/pimdir.db", .{self.store_root});
    }

    pub fn objectPath(self: Store, arena: Allocator, hash: []const u8) ![]u8 {
        if (!isValidObjectHash(hash)) return StoreError.InvalidObjectHash;
        return std.fmt.allocPrint(arena, "{s}/objects/{s}/{s}", .{ self.store_root, hash[0..2], hash });
    }

    pub fn queryJson(self: Store, arena: Allocator, sql: []const u8) ![]u8 {
        const db = try self.dbPath(arena);
        return sqlite.queryJson(self.db_pool, self.io, arena, db, sql) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {
                std.log.err("in-process SQLite failed: {s}", .{@errorName(err)});
                return StoreError.SqliteFailed;
            },
        };
    }

    const RawAccountRow = struct {
        account: []const u8,
        mailboxes: usize,
        total: usize,
        unread: usize,
    };

    pub fn listAccounts(self: Store, arena: Allocator) ![]AccountInfo {
        const path = try self.dbPath(arena);
        _ = Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        const sql =
            \\SELECT c.account AS account,
            \\       count(DISTINCT c.id) AS mailboxes,
            \\       coalesce(sum((SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND 
        ++ visible_item_sql ++
            \\)), 0) AS total,
            \\       coalesce(sum((SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND
        ++ " " ++ effective_unread_sql ++ " AND " ++ visible_item_sql ++
            \\)), 0) AS unread
            \\FROM collections c
            \\WHERE c.kind = 'message/rfc822' AND c.account IS NOT NULL AND 
        ++ visible_collection_sql ++
            \\
            \\GROUP BY c.account
            \\ORDER BY c.account;
        ;
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawAccountRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const def = self.default_account orelse if (rows.len > 0) rows[0].account else "";
        const out = try arena.alloc(AccountInfo, rows.len);
        for (rows, 0..) |r, i| {
            out[i] = .{
                .name = r.account,
                .mailboxes = r.mailboxes,
                .total = r.total,
                .unread = r.unread,
                .is_default = mem.eql(u8, r.account, def),
            };
        }
        return out;
    }

    const AccountName = struct { account: []const u8 };

    fn listAccountNames(self: Store, arena: Allocator) ![]AccountName {
        const sql = "SELECT DISTINCT c.account AS account FROM collections c WHERE c.kind = 'message/rfc822' AND c.account IS NOT NULL AND " ++ visible_collection_sql ++ " ORDER BY c.account";
        const json = try self.queryJson(arena, sql);
        return std.json.parseFromSliceLeaky([]AccountName, arena, json, .{ .allocate = .alloc_always });
    }

    pub fn resolveAccount(self: Store, arena: Allocator, maybe_name: ?[]const u8) ![]const u8 {
        const accounts = try self.listAccountNames(arena);
        const target = maybe_name orelse self.default_account orelse {
            if (accounts.len == 0) return StoreError.AccountNotFound;
            return accounts[0].account;
        };
        for (accounts) |a| {
            if (mem.eql(u8, a.account, target)) return a.account;
        }
        return StoreError.AccountNotFound;
    }

    const RawMailboxRow = struct {
        id: []const u8,
        name: []const u8,
        route: []const u8,
        total: usize,
        unread: usize,
        role: ?[]const u8 = null,
    };

    pub fn listMailboxes(self: Store, arena: Allocator, account_name: ?[]const u8) !struct {
        account: []const u8,
        mailboxes: []MailboxInfo,
    } {
        const account = try self.resolveAccount(arena, account_name);
        const q_acc = try sqlQuote(arena, account);
        const role_column: []const u8 = if (try self.hasCollectionRoles(arena)) "c.role" else "NULL";
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT c.id AS id,
            \\       c.name AS name,
            \\       {s} AS route,
            \\       {s} AS role,
            \\       (SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND {s}) AS total,
            \\       (SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND {s} AND {s}) AS unread
            \\FROM collections c
            \\WHERE c.kind = 'message/rfc822' AND c.account = {s} AND {s}
            \\ORDER BY c.name;
        ,
            .{ mailbox_route_sql, role_column, visible_item_sql, effective_unread_sql, visible_item_sql, q_acc, visible_collection_sql },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawMailboxRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const out = try arena.alloc(MailboxInfo, rows.len);
        const files = self.configFiles(arena, "himalaya") catch null;
        const roles = [_][]const u8{ "inbox", "sent", "drafts", "trash", "archive", "junk" };
        var aliases: [roles.len]?[]const u8 = @splat(null);
        if (files) |cfg| {
            for (roles, 0..) |role, i| aliases[i] = self.configValue(arena, cfg, account, "mailbox.alias", role) catch null;
        }
        for (rows, 0..) |r, i| {
            const source = if (mem.startsWith(u8, r.id, account) and r.id.len > account.len + 1 and r.id[account.len] == '/') blk: {
                const rest = r.id[account.len + 1 ..];
                const slash = mem.findScalar(u8, rest, '/') orelse break :blk null;
                break :blk rest[0..slash];
            } else null;
            out[i] = .{
                .name = r.route,
                .id = r.id,
                .display_name = if (mem.eql(u8, r.route, r.name)) null else r.name,
                .source = source,
                .total = r.total,
                .unread = r.unread,
                .role = r.role,
            };
            if (r.role != null) continue;
            for (roles, aliases) |role, alias| {
                if (alias) |value| {
                    if (mem.eql(u8, r.id, value) or std.ascii.eqlIgnoreCase(r.name, value)) {
                        out[i].role = role;
                        break;
                    }
                }
            }
        }
        return .{ .account = account, .mailboxes = out };
    }

    const RawCountsRow = struct {
        total: usize,
        unread: usize,
    };

    const RawEmailRow = struct {
        id: u64,
        collection_id: []const u8 = "",
        account: []const u8,
        mailbox: []const u8,
        message_id: []const u8 = "",
        subject: []const u8 = "",
        from: []const u8 = "",
        from_name: []const u8 = "",
        date: []const u8 = "",
        size: u64 = 0,
        attachment: i64 = 0,
        marks: u8 = 0,
        keywords: []const u8 = "",
        pending_flags: ?[]const u8 = null,
    };

    fn hasCollectionRoles(self: Store, arena: Allocator) !bool {
        const json = try self.queryJson(arena, "SELECT name FROM pragma_table_info('collections') WHERE name = 'role'");
        const columns = try std.json.parseFromSliceLeaky([]struct { name: []const u8 }, arena, json, .{});
        return columns.len != 0;
    }

    fn inboxPredicate(self: Store, arena: Allocator) ![]u8 {
        var predicate: std.ArrayList(u8) = .empty;
        try predicate.appendSlice(arena, "(upper(c.name) = 'INBOX'");
        if (try self.hasCollectionRoles(arena)) try predicate.appendSlice(arena, " OR c.role = 'inbox'");
        const files = self.configFiles(arena, "himalaya") catch null;
        if (files) |cfg| {
            const accounts = try self.listAccountNames(arena);
            for (accounts) |row| {
                const alias = (try self.configValue(arena, cfg, row.account, "mailbox.alias", "inbox")) orelse continue;
                const quoted_alias = try sqlQuote(arena, alias);
                try predicate.appendSlice(arena, try std.fmt.allocPrint(arena, " OR (c.account = {s} AND (c.id = {s} OR c.name = {s}))", .{
                    try sqlQuote(arena, row.account), quoted_alias, quoted_alias,
                }));
            }
        }
        try predicate.append(arena, ')');
        return predicate.items;
    }

    pub fn listEmails(
        self: Store,
        arena: Allocator,
        account_name: ?[]const u8,
        mailbox: []const u8,
        limit: usize,
        offset: usize,
        query: ?[]const u8,
        scope: SearchScope,
    ) !ListResult {
        const account_label: []const u8 = if (scope == .all or scope == .inboxes)
            "all"
        else
            try self.resolveAccount(arena, account_name);

        const mailbox_label: []const u8 = switch (scope) {
            .mailbox => mailbox,
            .inboxes => "INBOX",
            .account, .all => "*",
        };

        var where: std.ArrayList(u8) = .empty;
        try where.appendSlice(arena, "c.kind = 'message/rfc822' AND i.deleted = 0 AND ");
        try where.appendSlice(arena, visible_collection_sql);
        try where.appendSlice(arena, " AND ");
        try where.appendSlice(arena, visible_item_sql);

        if (scope == .inboxes) {
            try where.appendSlice(arena, " AND ");
            try where.appendSlice(arena, try self.inboxPredicate(arena));
        } else if (scope != .all) {
            const q_acc = try sqlQuote(arena, account_label);
            const clause = try std.fmt.allocPrint(arena, " AND c.account = {s}", .{q_acc});
            try where.appendSlice(arena, clause);
        }

        if (scope == .mailbox) {
            const q_mb = try sqlQuote(arena, mailbox);
            const clause = try std.fmt.allocPrint(arena, " AND (c.id = {s} OR (c.name = {s} AND NOT EXISTS (SELECT 1 FROM collections exact WHERE exact.id={s} AND exact.account=c.account AND exact.kind=c.kind)))", .{ q_mb, q_mb, q_mb });
            try where.appendSlice(arena, clause);
        }

        const clean_q: ?[]const u8 = if (query) |raw_q| blk: {
            const t = mem.trim(u8, raw_q, " \t\r\n");
            break :blk if (t.len > 0) t else null;
        } else null;

        if (clean_q) |q_text| {
            const pat = try sqlLikePattern(arena, q_text);
            const clause = try std.fmt.allocPrint(
                arena,
                \\ AND (
                \\   coalesce(s.title, '') LIKE {s} ESCAPE '\'
                \\   OR coalesce(s.sender, '') LIKE {s} ESCAPE '\'
                \\   OR coalesce(s.sender_name, '') LIKE {s} ESCAPE '\'
                \\   OR coalesce(s.uid, '') LIKE {s} ESCAPE '\'
                \\   OR EXISTS (
                \\     SELECT 1 FROM summary_value sv
                \\     WHERE sv.item = i.id
                \\       AND (sv.value LIKE {s} ESCAPE '\' OR coalesce(sv.name, '') LIKE {s} ESCAPE '\')
                \\   )
                \\ )
            ,
                .{ pat, pat, pat, pat, pat, pat },
            );
            try where.appendSlice(arena, clause);
        }

        const count_sql = try std.fmt.allocPrint(
            arena,
            \\SELECT count(*) AS total,
            \\       coalesce(sum(CASE WHEN {s} THEN 1 ELSE 0 END), 0) AS unread
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN summary s ON s.item = i.id
            \\WHERE {s};
        ,
            .{ effective_unread_sql, where.items },
        );
        const list_sql = try std.fmt.allocPrint(
            arena,
            \\SELECT i.seq AS id,
            \\       c.id AS collection_id,
            \\       c.account AS account,
            \\       {s} AS mailbox,
            \\       coalesce(s.uid, '') AS message_id,
            \\       coalesce(s.title, '') AS subject,
            \\       coalesce(s.sender, '') AS "from",
            \\       coalesce(s.sender_name, '') AS from_name,
            \\       coalesce(s.date, '') AS date,
            \\       coalesce(s.size, o.size, 0) AS size,
            \\       coalesce(s.attachment, 0) AS attachment,
            \\       i.marks AS marks,
            \\       i.keywords AS keywords,
            \\       {s} AS pending_flags
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN summary s ON s.item = i.id
            \\LEFT JOIN objects o ON o.id = i.object
            \\WHERE {s}
            \\ORDER BY coalesce(s.date, '') DESC, i.seq DESC, c.id
            \\LIMIT {d} OFFSET {d};
        ,
            .{ mailbox_route_sql, pending_flags_sql, where.items, limit, offset },
        );
        const results = try sqlite.queryPairJson(self.db_pool, self.io, arena, try self.dbPath(arena), count_sql, list_sql);
        const count_json = results[0];
        const count_rows = try std.json.parseFromSliceLeaky([]RawCountsRow, arena, count_json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const total = if (count_rows.len > 0) count_rows[0].total else 0;
        const unread = if (count_rows.len > 0) count_rows[0].unread else 0;

        const list_json = results[1];
        const rows = try std.json.parseFromSliceLeaky([]RawEmailRow, arena, list_json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const emails = try arena.alloc(EmailSummary, rows.len);
        for (rows, 0..) |r, idx| {
            const effective_flags = if (r.pending_flags) |flags|
                try std.json.parseFromSliceLeaky([]const []const u8, arena, flags, .{ .allocate = .alloc_always })
            else
                try decodeFlags(arena, r.marks, r.keywords);
            emails[idx] = .{
                .id = r.id,
                .account = r.account,
                .mailbox = r.mailbox,
                .message_id = r.message_id,
                .subject = r.subject,
                .from = r.from,
                .from_name = r.from_name,
                .date = r.date,
                .size = r.size,
                .has_attachment = r.attachment != 0,
                .flags = effective_flags,
            };
        }

        return .{
            .account = account_label,
            .mailbox = mailbox_label,
            .scope = @tagName(scope),
            .query = clean_q,
            .total = total,
            .unread = unread,
            .offset = offset,
            .limit = limit,
            .emails = emails,
        };
    }

    const RawObjectRow = struct {
        id: u64,
        collection_id: []const u8 = "",
        account: []const u8,
        mailbox: []const u8,
        marks: u8 = 0,
        keywords: []const u8 = "",
        hash: ?[]const u8 = null,
        pending_flags: ?[]const u8 = null,
    };

    pub fn getEmail(
        self: Store,
        arena: Allocator,
        account_name: ?[]const u8,
        mailbox_filter: ?[]const u8,
        seq: u64,
    ) !?EmailResponse {
        const account_clause = if (account_name) |a| blk: {
            const resolved = try self.resolveAccount(arena, a);
            const q = try sqlQuote(arena, resolved);
            break :blk try std.fmt.allocPrint(arena, "AND c.account = {s}", .{q});
        } else "";

        const mailbox_clause = if (mailbox_filter) |mb| blk: {
            const q = try sqlQuote(arena, mb);
            break :blk try std.fmt.allocPrint(arena, "AND (c.id = {s} OR (c.name = {s} AND NOT EXISTS (SELECT 1 FROM collections exact WHERE exact.id={s} AND exact.account=c.account AND exact.kind=c.kind)))", .{ q, q, q });
        } else "";

        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT i.seq AS id,
            \\       c.id AS collection_id,
            \\       c.account AS account,
            \\       {s} AS mailbox,
            \\       i.marks AS marks,
            \\       i.keywords AS keywords,
            \\       o.hash AS hash,
            \\       {s} AS pending_flags
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN objects o ON o.id = i.object
            \\WHERE c.kind = 'message/rfc822' AND i.seq = {d} AND i.deleted = 0 AND {s} AND {s} {s} {s}
            \\LIMIT 2;
        ,
            .{ mailbox_route_sql, pending_flags_sql, seq, visible_collection_sql, visible_item_sql, account_clause, mailbox_clause },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawObjectRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (rows.len == 0) return null;
        if (rows.len > 1) return StoreError.AmbiguousEmailId;

        const row = rows[0];
        const hash = row.hash orelse return StoreError.BodyNotHydrated;
        const path = try self.objectPath(arena, hash);
        const raw_bytes = Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_object_bytes)) catch |err| switch (err) {
            error.FileNotFound => return StoreError.BodyNotHydrated,
            else => return err,
        };
        const parsed = try mime.parseEmail(arena, raw_bytes);
        const effective_flags = if (row.pending_flags) |flags|
            try std.json.parseFromSliceLeaky([]const []const u8, arena, flags, .{ .allocate = .alloc_always })
        else
            try decodeFlags(arena, row.marks, row.keywords);

        return .{
            .account = row.account,
            .mailbox = row.mailbox,
            .id = row.id,
            .flags = effective_flags,
            .subject = parsed.subject,
            .from = parsed.from,
            .to = parsed.to,
            .cc = parsed.cc,
            .date = parsed.date,
            .message_id = parsed.message_id,
            .text_body = parsed.text_body,
            .html_body = parsed.html_body,
            .attachments = parsed.attachments,
            .headers = parsed.headers,
        };
    }

    const CmdResult = struct {
        stdout: []u8,
        exit_code: u8,
    };

    pub fn configFiles(self: Store, arena: Allocator, tool: []const u8) !account_config.Files {
        return account_config.locate(arena, self.io, self.home_dir, self.xdg_config_home, tool) catch return StoreError.StoreConfigMismatch;
    }

    pub fn configValue(self: Store, arena: Allocator, files: account_config.Files, account: []const u8, table: []const u8, key: []const u8) !?[]const u8 {
        const paths = files.paths();
        var i = paths.len;
        while (i != 0) {
            i -= 1;
            const path = paths[i];
            if (path) |value| {
                const toml = Io.Dir.cwd().readFileAlloc(self.io, value, arena, .limited(account_config.max_config_bytes)) catch return StoreError.StoreConfigMismatch;
                if (accountConfigValue(arena, toml, account, table, key)) |found| return found;
            }
        }
        return null;
    }

    pub fn validateStoreConfig(self: Store, arena: Allocator, config: account_config.Files, account: []const u8, _: []const u8) !void {
        const shared = try self.himalayaConfig(arena, config);
        try self.validateSharedStore(arena, shared, account);
    }

    fn validateSharedStore(self: Store, arena: Allocator, config: native.Config, account: []const u8) !void {
        const root = config.storeRoot(arena, account) catch return StoreError.StoreConfigMismatch;
        const configured = config.storeAccount(arena, account) catch return StoreError.StoreConfigMismatch;
        if (!mem.eql(u8, configured, account)) return StoreError.StoreConfigMismatch;
        const actual = Io.Dir.cwd().realPathFileAlloc(self.io, root, arena) catch return StoreError.StoreConfigMismatch;
        const expected = Io.Dir.cwd().realPathFileAlloc(self.io, self.store_root, arena) catch return StoreError.StoreConfigMismatch;
        if (!mem.eql(u8, actual, expected)) return StoreError.StoreConfigMismatch;
    }

    pub fn checkAccount(self: Store, arena: Allocator, files: account_config.Files, account: []const u8) !void {
        const config = try self.himalayaConfig(arena, files);
        const root = config.storeRoot(arena, account) catch return StoreError.StoreConfigMismatch;
        const configured = config.storeAccount(arena, account) catch return StoreError.StoreConfigMismatch;
        if (!mem.eql(u8, configured, account)) return StoreError.StoreConfigMismatch;
        // Connection checks can run before a new account's store exists.
        if (!mem.eql(u8, root, self.store_root)) try self.validateSharedStore(arena, config, account);
        _ = try network_timeout.run(usize, self.io, 90, native.checkAccount, .{ self.gpa, arena, self.io, config, account, self.sync_options });
    }

    pub fn declareAccount(self: Store, arena: Allocator, files: account_config.Files, account: []const u8) !void {
        const config = try self.himalayaConfig(arena, files);
        try self.validateSharedStore(arena, config, account);
        _ = try network_timeout.run(usize, self.io, 90, native.declareAccount, .{ self.gpa, arena, self.io, config, account, self.sync_options });
    }

    pub fn sync(self: Store, arena: Allocator, account_name: ?[]const u8, mode: SyncMode) ![]u8 {
        return self.syncInternal(arena, account_name, mode, false);
    }

    /// Explicitly synchronize a configured account, including one that has
    /// only calendar or contact sources and has not been initialized yet.
    pub fn syncPimAccount(self: Store, arena: Allocator, account: []const u8) ![]u8 {
        if (account.len == 0) return StoreError.InvalidArg;
        return self.syncInternal(arena, account, .full, true);
    }

    fn syncInternal(self: Store, arena: Allocator, account_name: ?[]const u8, mode: SyncMode, initialize: bool) ![]u8 {
        if (mode == .pull_only and (account_name == null or initialize)) return StoreError.InvalidArg;
        try self.beginSync();
        defer self.endSync();
        if (self.write_mutex) |m| try m.lock(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const files = try self.configFiles(arena, "himalaya");
        const config = try self.himalayaConfig(arena, files);
        if (initialize) _ = try Io.Dir.cwd().createDirPathStatus(self.io, self.store_root, .fromMode(0o700));
        const accounts = if (account_name) |acc| blk: {
            const resolved = if (initialize) acc else try self.resolveAccount(arena, acc);
            break :blk try arena.dupe([]const u8, &.{resolved});
        } else blk: {
            const rows = try self.listAccountNames(arena);
            const names = try arena.alloc([]const u8, rows.len);
            for (rows, 0..) |row, i| names[i] = row.account;
            break :blk names;
        };
        if (accounts.len == 0) return StoreError.AccountNotFound;
        for (accounts) |account| try self.validateSharedStore(arena, config, account);
        const outcomes = try arena.alloc(sync_result.NativeOutcome, accounts.len);
        for (accounts, outcomes) |account, *outcome| {
            outcome.* = .{ .account = account };
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            outcome.report = network_timeout.run(native.imap.FullReport, self.io, 120, syncOne, .{ self, scratch.allocator(), config, account, mode }) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => {
                    outcome.failure = @errorName(err);
                    continue;
                },
            };
            // Pull-only must never report unrelated pending local changes as
            // a receiving failure. Manual runs report the actual outstanding
            // conflicts and refusals in this account's durable store.
            if (mode == .full) {
                const quoted = try sqlQuote(scratch.allocator(), account);
                const query = try std.fmt.allocPrint(scratch.allocator(), "SELECT " ++
                    "(SELECT count(*) FROM queue q JOIN collections c ON c.id=q.collection WHERE c.account={s} AND q.error IS NOT NULL) AS parked," ++
                    "(SELECT count(*) FROM bindings b JOIN collections c ON c.id=b.collection WHERE c.account={s} AND b.refusal IS NOT NULL) AS refused," ++
                    "(SELECT count(*) FROM items i JOIN collections c ON c.id=i.collection WHERE c.account={s} AND (i.conflicted=1 OR EXISTS(SELECT 1 FROM bindings b WHERE b.item=i.id AND b.conflicted=1))) AS conflicts", .{ quoted, quoted, quoted });
                const counts = try std.json.parseFromSliceLeaky([]sync_result.NativeOutstanding, scratch.allocator(), try self.queryJson(scratch.allocator(), query), .{});
                outcome.outstanding = counts[0];
            }
        }
        return sync_result.encodeNative(arena, outcomes);
    }

    fn syncOne(self: Store, arena: Allocator, config: native.Config, account: []const u8, mode: SyncMode) !native.imap.FullReport {
        return switch (mode) {
            .full => native.sync(self.gpa, arena, self.io, config, account, self.sync_options),
            .queue_only => .{ .queue = try native.queue.drainAccount(self.gpa, arena, self.io, config, account) },
            .intents_only => .{ .send = try native.drainIntents(self.gpa, arena, self.io, config, account, self.sync_options) },
            .pull_only => .{ .pull = try native.pullMail(self.gpa, arena, self.io, config, account, self.sync_options, true) },
        };
    }

    pub fn himalayaConfig(self: Store, arena: Allocator, files: account_config.Files) !himalaya.config.Config {
        var paths: std.ArrayList([]const u8) = .empty;
        for (files.paths()) |path| if (path) |value| try paths.append(arena, value);
        if (paths.items.len == 0) return .{ .documents = &.{}, .home = self.home_dir };
        return himalaya.config.Config.load(arena, self.io, paths.items, self.home_dir, self.xdg_config_home);
    }

    pub fn himalayaClient(self: Store, arena: Allocator, account: []const u8) !himalaya.Client {
        const files = try self.configFiles(arena, "himalaya");
        try self.validateStoreConfig(arena, files, account, "himalaya");
        var client = try (try self.himalayaConfig(arena, files)).client(arena, self.io, account);
        client.producer = "cairn";
        return client;
    }

    const RawCollectionIdRow = struct {
        id: []const u8,
    };

    /// Resolves a logical mailbox name (e.g. `[Gmail]/All Mail`) to its pimdir `collections.id`
    /// (e.g. `gmail/imap/[Gmail]/All Mail`), which `himalaya` requires.
    /// Falls back to `mailbox` verbatim if no row matches (so role aliases still work).
    pub fn resolveCollectionId(self: Store, arena: Allocator, account: []const u8, mailbox: []const u8) ![]const u8 {
        const q_acc = try sqlQuote(arena, account);
        const q_mb = try sqlQuote(arena, mailbox);
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT id FROM collections
            \\WHERE kind = 'message/rfc822' AND account = {s} AND (id = {s} OR name = {s})
            \\ORDER BY CASE WHEN id = {s} THEN 0 ELSE 1 END, id LIMIT 2;
        ,
            .{ q_acc, q_mb, q_mb, q_mb },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawCollectionIdRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (rows.len > 0 and mem.eql(u8, rows[0].id, mailbox)) return rows[0].id;
        if (rows.len > 1) {
            const files = try self.configFiles(arena, "himalaya");
            const role = try std.ascii.allocLowerString(arena, mailbox);
            if (try self.configValue(arena, files, account, "mailbox.alias", role)) |alias| {
                const match_sql = try std.fmt.allocPrint(arena, "SELECT id FROM collections WHERE account={s} AND kind='message/rfc822' AND id={s}", .{ q_acc, try sqlQuote(arena, alias) });
                const matches = try std.json.parseFromSliceLeaky([]RawCollectionIdRow, arena, try self.queryJson(arena, match_sql), .{});
                if (matches.len == 1) return matches[0].id;
            }
            return StoreError.AmbiguousMailbox;
        }
        if (rows.len == 1) return rows[0].id;
        // Standard roles are also valid destinations when a provider gives
        // its folders localized display names.
        const role = try std.ascii.allocLowerString(arena, mailbox);
        const files = self.configFiles(arena, "himalaya") catch return mailbox;
        if (try self.configValue(arena, files, account, "mailbox.alias", role)) |alias| return alias;
        return mailbox;
    }

    const SeenPeer = struct {
        collection: []const u8,
        seq: u64,
        unread: u8,
    };

    /// Gmail exposes the same message under different IMAP UIDs in INBOX and
    /// All Mail. Match the local message identity, never the mailbox's UID.
    fn findGmailSeenPeer(self: Store, arena: Allocator, account: []const u8, collection: []const u8, id: u64) !?SeenPeer {
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT i.collection AS collection, i.seq AS seq, {s} AS unread
            \\FROM items src
            \\JOIN collections sc ON sc.id = src.collection
            \\JOIN items i ON i.link_id = src.link_id AND i.collection != src.collection
            \\JOIN collections c ON c.id = i.collection AND c.account = sc.account
            \\WHERE src.collection = {s} AND src.seq = {d} AND src.deleted = 0
            \\  AND sc.account = {s} AND sc.kind = 'message/rfc822' AND c.kind = sc.kind
            \\  AND (instr(substr(sc.id,length(sc.account)+2),'/')=0 OR instr(substr(c.id,length(c.account)+2),'/')=0
            \\       OR substr(sc.id,1,length(sc.account)+1+instr(substr(sc.id,length(sc.account)+2),'/')) = substr(c.id,1,length(c.account)+1+instr(substr(c.id,length(c.account)+2),'/')))
            \\  AND src.link_id IS NOT NULL AND src.link_id != ''
            \\  AND (src.object IS NULL OR i.object IS NULL OR src.object = i.object)
            \\  AND i.deleted = 0 AND {s}
            \\  AND (
            \\    (lower(sc.name) = 'inbox' AND (lower(c.name) = '[gmail]/all mail'
            \\      OR (lower(sc.account) = 'gmail' AND lower(c.name) = 'all mail')))
            \\    OR (lower(c.name) = 'inbox' AND (lower(sc.name) = '[gmail]/all mail'
            \\      OR (lower(sc.account) = 'gmail' AND lower(sc.name) = 'all mail')))
            \\  )
            \\LIMIT 2;
        ,
            .{ effective_unread_sql, try sqlQuote(arena, collection), id, try sqlQuote(arena, account), visible_item_sql },
        );
        const json = try self.queryJson(arena, sql);
        const peers = try std.json.parseFromSliceLeaky([]SeenPeer, arena, json, .{ .allocate = .alloc_always });
        // Multiple candidates may be different messages with the same Message-ID.
        return if (peers.len == 1) peers[0] else null;
    }

    fn queueFlagChange(self: Store, arena: Allocator, account: []const u8, collection: []const u8, id: u64, action: []const u8, flags: []const []const u8) !CmdResult {
        const seq = std.math.cast(i64, id) orelse return StoreError.InvalidArg;
        const client = try self.himalayaClient(arena, account);
        const op = std.meta.stringToEnum(himalaya.store.FlagOp, action) orelse return StoreError.InvalidArg;
        const result = client.flag(arena, collection, &.{seq}, flags, op) catch |err| return mapHimalayaError(err);
        return .{ .stdout = try std.json.Stringify.valueAlloc(arena, result, .{}), .exit_code = if (result.errors.len == 0) 0 else 3 };
    }

    pub fn updateFlags(
        self: Store,
        arena: Allocator,
        account_name: ?[]const u8,
        mailbox: []const u8,
        id: u64,
        add_flags: []const []const u8,
        remove_flags: []const []const u8,
    ) ![]u8 {
        if (self.write_mutex) |m| try m.lock(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(mailbox);
        for (add_flags) |f| try validateSafeArg(f);
        for (remove_flags) |f| try validateSafeArg(f);
        const col_id = try self.resolveCollectionId(arena, account, mailbox);

        var add_out: []const u8 = "null";
        var rem_out: []const u8 = "null";
        var exit_code: u8 = 0;
        var mirrored = false;

        if (add_flags.len > 0) {
            const r = try self.queueFlagChange(arena, account, col_id, id, "add", add_flags);
            add_out = r.stdout;
            if (r.exit_code != 0) exit_code = r.exit_code;
        }

        if (remove_flags.len > 0) {
            const r = try self.queueFlagChange(arena, account, col_id, id, "remove", remove_flags);
            rem_out = r.stdout;
            if (r.exit_code != 0) exit_code = r.exit_code;
        }

        if (exit_code == 0 and (hasSeenFlag(add_flags) or hasSeenFlag(remove_flags))) {
            const desired = !hasSeenFlag(remove_flags);
            mirrored = self.mirrorGmailSeen(arena, account, col_id, id, desired) catch |err| blk: {
                std.log.warn("Gmail read-state mirror failed: {s}", .{@errorName(err)});
                exit_code = 3;
                break :blk false;
            };
        }

        const acc_json = try std.json.Stringify.valueAlloc(arena, account, .{});
        return std.fmt.allocPrint(arena, "{{\"ok\":{},\"exit_code\":{d},\"account\":{s},\"id\":{d},\"added\":{s},\"removed\":{s},\"mirrored\":{}}}", .{
            exit_code == 0,
            exit_code,
            acc_json,
            id,
            add_out,
            rem_out,
            mirrored,
        });
    }

    fn mirrorGmailSeen(self: Store, arena: Allocator, account: []const u8, collection: []const u8, id: u64, seen: bool) !bool {
        const peer = (try self.findGmailSeenPeer(arena, account, collection, id)) orelse return false;
        const peer_seen = peer.unread == 0;
        if (peer_seen == seen) return false;
        const result = try self.queueFlagChange(arena, account, peer.collection, peer.seq, if (seen) "add" else "remove", &.{"\\Seen"});
        if (result.exit_code != 0) return StoreError.HimalayaFailed;
        return true;
    }

    pub fn moveEmail(
        self: Store,
        arena: Allocator,
        account_name: ?[]const u8,
        from_mailbox: []const u8,
        to_mailbox: []const u8,
        id: u64,
    ) ![]u8 {
        if (self.write_mutex) |m| try m.lock(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(from_mailbox);
        try validateSafeArg(to_mailbox);
        const from_id = try self.resolveCollectionId(arena, account, from_mailbox);
        const seq = std.math.cast(i64, id) orelse return StoreError.InvalidArg;
        const client = try self.himalayaClient(arena, account);
        const result = client.refile(arena, from_id, to_mailbox, &.{seq}, false) catch |err| return mapHimalayaError(err);
        if (result.errors.len != 0) return StoreError.HimalayaFailed;
        return std.json.Stringify.valueAlloc(arena, result, .{});
    }

    pub fn deleteEmail(
        self: Store,
        arena: Allocator,
        account_name: ?[]const u8,
        mailbox: []const u8,
        id: u64,
    ) ![]u8 {
        if (self.write_mutex) |m| try m.lock(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(mailbox);
        const col_id = try self.resolveCollectionId(arena, account, mailbox);
        const seq = std.math.cast(i64, id) orelse return StoreError.InvalidArg;
        const client = try self.himalayaClient(arena, account);
        const result = client.delete(arena, col_id, &.{seq}) catch |err| return mapHimalayaError(err);
        if (result.errors.len != 0) return StoreError.HimalayaFailed;
        return std.json.Stringify.valueAlloc(arena, result, .{});
    }

    const QueueDetailRow = struct {
        id: u64,
        collection: []const u8 = "",
        action: []const u8 = "",
        payload: []const u8 = "",
        target_collection: ?[]const u8 = null,
        has_object: i64 = 0,
    };

    const SubmitPayload = struct {
        rcpts: []const []const u8 = &.{},
    };

    const FlagPayload = struct {
        base: []const []const u8 = &.{},
        flags: []const []const u8 = &.{},
    };

    pub fn formatFlagDiff(arena: Allocator, base: []const []const u8, next: []const []const u8) ![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        for (next) |f| {
            if (!containsFlagExact(base, f)) {
                try parts.append(arena, try std.fmt.allocPrint(arena, "+{s}", .{f}));
            }
        }
        for (base) |f| {
            if (!containsFlagExact(next, f)) {
                try parts.append(arena, try std.fmt.allocPrint(arena, "-{s}", .{f}));
            }
        }
        if (parts.items.len == 0) return "no flag change";
        return mem.join(arena, " ", parts.items);
    }

    fn shortCollectionName(col: []const u8) []const u8 {
        if (mem.find(u8, col, "/imap/")) |idx| return col[idx + "/imap/".len ..];
        return col;
    }

    fn buildQueueDetail(arena: Allocator, row: QueueDetailRow) ![]const u8 {
        if (mem.eql(u8, row.action, "set-flags")) {
            const parsed = std.json.parseFromSliceLeaky(FlagPayload, arena, row.payload, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch return "set-flags";
            return formatFlagDiff(arena, parsed.base, parsed.flags);
        }
        if (mem.eql(u8, row.action, "move")) {
            const from_name = shortCollectionName(row.collection);
            const to_name = if (row.target_collection) |tc| shortCollectionName(tc) else "?";
            return std.fmt.allocPrint(arena, "{s} -> {s}", .{ from_name, to_name });
        }
        if (mem.eql(u8, row.action, "remove")) {
            return std.fmt.allocPrint(arena, "Delete from {s}", .{shortCollectionName(row.collection)});
        }
        if (mem.eql(u8, row.action, "submit")) {
            const parsed = std.json.parseFromSliceLeaky(SubmitPayload, arena, row.payload, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch return "Send email";
            if (parsed.rcpts.len > 0) {
                const rcpts = try mem.join(arena, ", ", parsed.rcpts);
                return std.fmt.allocPrint(arena, "To: {s}", .{rcpts});
            }
            return "Send email";
        }
        if (mem.eql(u8, row.action, "append") or mem.eql(u8, row.action, "add")) {
            return std.fmt.allocPrint(arena, "Save to {s}", .{shortCollectionName(row.collection)});
        }
        return row.action;
    }

    const QueueEnrich = struct {
        detail: []const u8,
        has_body: bool,
    };

    fn enrichQueueRows(arena: Allocator, arr: *std.json.Array, details: std.AutoHashMapUnmanaged(u64, QueueEnrich)) !void {
        for (arr.items) |*item| {
            if (item.* != .object) continue;
            const row_val = item.object.get("row") orelse continue;
            if (row_val != .integer or row_val.integer < 0) continue;
            const row_id: u64 = @intCast(row_val.integer);
            if (details.get(row_id)) |info| {
                try item.object.put(arena, "detail", .{ .string = info.detail });
                try item.object.put(arena, "has_body", .{ .bool = info.has_body });
            }
        }
    }

    const UnpushedRow = struct {
        collection: []const u8 = "",
        seq: u64 = 0,
        loc_del: i64 = 0,
        rem_pres: i64 = 0,
        loc_marks: u8 = 0,
        rem_marks: u8 = 0,
        loc_kw: []const u8 = "",
        rem_kw: []const u8 = "",
        subject: []const u8 = "",
    };

    fn loadUnpushedArray(self: Store, arena: Allocator, q_acc: []const u8) !std.json.Array {
        var arr = std.json.Array.init(arena);
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT i.collection AS collection,
            \\       i.seq AS seq,
            \\       i.deleted AS loc_del,
            \\       coalesce(b.base_present, 0) AS rem_pres,
            \\       i.marks AS loc_marks,
            \\       coalesce(b.base_marks, 0) AS rem_marks,
            \\       i.keywords AS loc_kw,
            \\       coalesce(b.base_keywords, '') AS rem_kw,
            \\       coalesce(s.title, '') AS subject
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN bindings b ON b.item = i.id
            \\LEFT JOIN summary s ON s.item = i.id
            \\WHERE c.kind = 'message/rfc822'
            \\  AND c.account = {s}
            \\  AND 
        ++ not_dup_shadow_sql ++
            \\
            \\  AND (
            \\    (i.deleted = 1 AND coalesce(b.base_present, 0) = 1 AND i.retained_by IS NULL)
            \\    OR (i.deleted = 0 AND (b.item IS NULL OR coalesce(b.base_present, 0) = 0))
            \\    OR (i.deleted = 0 AND coalesce(b.base_present, 0) = 1 AND coalesce(b.base_flags_known, 0) = 1 AND (i.marks != coalesce(b.base_marks, 0) OR i.keywords != coalesce(b.base_keywords, '')))
            \\  )
            \\ORDER BY i.changed DESC, i.seq DESC
            \\LIMIT 200;
        ,
            .{q_acc},
        );
        const json = self.queryJson(arena, sql) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return arr,
        };
        const rows = std.json.parseFromSliceLeaky([]UnpushedRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return arr;

        for (rows) |r| {
            const mb_name = shortCollectionName(r.collection);
            var kind: []const u8 = "set-flags";
            var detail: []const u8 = "";
            if (r.loc_del != 0 and r.rem_pres != 0) {
                kind = "remove";
                detail = try std.fmt.allocPrint(arena, "Delete from {s} (pending push)", .{mb_name});
            } else if (r.loc_del == 0 and r.rem_pres == 0) {
                kind = "add";
                detail = try std.fmt.allocPrint(arena, "Add to {s} (pending push)", .{mb_name});
            } else {
                const base_flags = try decodeFlags(arena, r.rem_marks, r.rem_kw);
                const local_flags = try decodeFlags(arena, r.loc_marks, r.loc_kw);
                detail = try formatFlagDiff(arena, base_flags, local_flags);
            }
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "kind", .{ .string = kind });
            try obj.put(arena, "collection", .{ .string = r.collection });
            try obj.put(arena, "itemId", .{ .integer = @intCast(r.seq) });
            try obj.put(arena, "subject", .{ .string = r.subject });
            try obj.put(arena, "detail", .{ .string = detail });
            try obj.put(arena, "applied", .{ .bool = true });
            try arr.append(.{ .object = obj });
        }
        return arr;
    }

    pub fn listQueue(self: Store, arena: Allocator, account_name: ?[]const u8) ![]u8 {
        const account = try self.resolveAccount(arena, account_name);
        const client = try self.himalayaClient(arena, account);
        const result = client.queueList(arena, null) catch |err| return mapHimalayaError(err);
        const raw = try std.json.Stringify.valueAlloc(arena, result, .{});

        // Enrich rows with exact flag diffs / move targets / recipients and object availability from pimdir.db.
        const q_acc = try sqlQuote(arena, account);
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT q.id AS id,
            \\       q.collection AS collection,
            \\       q.action AS action,
            \\       q.payload AS payload,
            \\       q.target_collection AS target_collection,
            \\       CASE WHEN q.object IS NOT NULL THEN 1 ELSE 0 END AS has_object
            \\FROM queue q
            \\LEFT JOIN collections c ON c.id = q.collection
            \\WHERE c.account = {s}
            \\ORDER BY q.id ASC;
        ,
            .{q_acc},
        );
        const det_json = self.queryJson(arena, sql) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return raw,
        };
        const det_rows = std.json.parseFromSliceLeaky([]QueueDetailRow, arena, det_json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return raw;

        var details: std.AutoHashMapUnmanaged(u64, QueueEnrich) = .empty;
        for (det_rows) |dr| {
            const detail = buildQueueDetail(arena, dr) catch continue;
            try details.put(arena, dr.id, .{
                .detail = detail,
                .has_body = dr.has_object != 0,
            });
        }

        var root = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{
            .allocate = .alloc_always,
        }) catch return raw;
        if (root == .object) {
            if (root.object.getPtr("actions")) |v| if (v.* == .array) try enrichQueueRows(arena, &v.array, details);
            if (root.object.getPtr("parked")) |v| if (v.* == .array) try enrichQueueRows(arena, &v.array, details);
            const unpushed = try self.loadUnpushedArray(arena, q_acc);
            try root.object.put(arena, "unpushed", .{ .array = unpushed });
        }
        return std.json.Stringify.valueAlloc(arena, root, .{});
    }

    pub fn getQueueEmail(self: Store, arena: Allocator, account_name: ?[]const u8, row_str: []const u8) !?QueueEmailResponse {
        const account = try self.resolveAccount(arena, account_name);
        const client = try self.himalayaClient(arena, account);
        const row = (client.queueMessage(arena, row_str) catch |err| return mapHimalayaError(err)) orelse return null;
        const parsed = try mime.parseEmail(arena, row.body);
        return QueueEmailResponse{
            .account = account,
            .row = @intCast(row.row),
            .kind = row.kind,
            .collection = shortCollectionName(row.collection),
            .subject = parsed.subject,
            .from = parsed.from,
            .to = parsed.to,
            .cc = parsed.cc,
            .date = parsed.date,
            .message_id = parsed.message_id,
            .text_body = parsed.text_body,
            .html_body = parsed.html_body,
            .attachments = parsed.attachments,
            .headers = parsed.headers,
        };
    }

    pub fn resolveDraftsCollectionId(self: Store, arena: Allocator, account: []const u8) ![]const u8 {
        const q_acc = try sqlQuote(arena, account);
        const role = if (try self.hasCollectionRoles(arena)) "role = 'drafts'" else "0";
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT id FROM collections
            \\WHERE kind = 'message/rfc822'
            \\  AND account = {s}
            \\  AND ({s} OR lower(name) = 'drafts' OR lower(name) LIKE '%/drafts')
            \\ORDER BY CASE WHEN {s} THEN 0 WHEN lower(name) = 'drafts' THEN 1 ELSE 2 END
            \\LIMIT 1;
        ,
            .{ q_acc, role, role },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawCollectionIdRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (rows.len > 0) return rows[0].id;
        return self.resolveCollectionId(arena, account, "Drafts");
    }

    pub fn cancelQueue(self: Store, arena: Allocator, account_name: ?[]const u8, row: []const u8) ![]u8 {
        if (self.write_mutex) |m| try m.lock(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(row);
        const client = try self.himalayaClient(arena, account);
        const result = client.cancel(arena, row) catch |err| return mapHimalayaError(err);
        return std.json.Stringify.valueAlloc(arena, result, .{});
    }

    pub fn extractBareEmail(raw: []const u8) []const u8 {
        const trimmed = mem.trim(u8, raw, " \t\r\n");
        if (mem.findScalar(u8, trimmed, '<')) |lt| {
            if (mem.findScalarPos(u8, trimmed, lt + 1, '>')) |gt| {
                const inside = mem.trim(u8, trimmed[lt + 1 .. gt], " \t");
                if (inside.len > 0) return inside;
            }
        }
        return trimmed;
    }

    pub fn readFromHeader(self: Store, arena: Allocator, home: []const u8, account: []const u8) ![]u8 {
        const files = account_config.locate(arena, self.io, home, self.xdg_config_home, "himalaya") catch return StoreError.SendConfigMissing;
        const paths = files.paths();
        var i = paths.len;
        while (i != 0) {
            i -= 1;
            const path = paths[i];
            if (path) |value| {
                const toml = Io.Dir.cwd().readFileAlloc(self.io, value, arena, .limited(account_config.max_config_bytes)) catch return StoreError.SendConfigMissing;
                if (parseFromFromToml(arena, toml, account)) |sender| return sender;
            }
        }
        return StoreError.SendConfigMissing;
    }

    /// Stages an outbound email through the native Himalaya library.
    /// The message is sent over SMTP on the next `neverest sync`.
    pub fn sendEmail(
        self: Store,
        arena: Allocator,
        home: []const u8,
        account_name: ?[]const u8,
        req: SendEmailRequest,
    ) ![]u8 {
        if (self.write_mutex) |m| try m.lock(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        const from = try self.readFromHeader(arena, home, account);
        const client = try self.himalayaClient(arena, account);
        const raw_msg = try buildRfc5322(arena, from, req);
        const result = client.send(arena, raw_msg) catch |err| return mapHimalayaError(err);
        return std.json.Stringify.valueAlloc(arena, result, .{});
    }

    /// Stages a draft email in the account's Drafts mailbox.
    pub fn saveDraft(
        self: Store,
        arena: Allocator,
        home: []const u8,
        account_name: ?[]const u8,
        req: SendEmailRequest,
    ) ![]u8 {
        if (self.write_mutex) |m| try m.lock(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        const drafts_col = try self.resolveDraftsCollectionId(arena, account);
        const from = try self.readFromHeader(arena, home, account);
        const client = try self.himalayaClient(arena, account);
        const raw_msg = try buildRfc5322Draft(arena, from, req);
        const config = try self.himalayaConfig(arena, try self.configFiles(arena, "himalaya"));
        const resolved = try client.resolveMailbox(arena, drafts_col);
        const native_store = try native.Store.fromConfig(config, arena, self.io, account);
        const db = try native_store.open(arena, false);
        defer db.close();
        const sources = try db.prepare("SELECT source FROM sources WHERE collection=?1", &.{.{ .text = resolved }});
        defer sources.close();
        var gmail_draft = false;
        while (try sources.next()) {
            if (native_store.isGmailSource(try sources.text(arena, 0))) gmail_draft = true;
        }
        const draft_flags: []const []const u8 = if (gmail_draft) &.{} else &.{"draft"};
        const result = client.add(arena, resolved, draft_flags, raw_msg) catch |err| return mapHimalayaError(err);
        return std.json.Stringify.valueAlloc(arena, result, .{});
    }
};

fn mapHimalayaError(err: anyerror) anyerror {
    return switch (err) {
        error.StoreBusy => StoreError.SyncInProgress,
        error.InvalidConfig, error.StoreVersion, error.ExposedStore => StoreError.StoreConfigMismatch,
        error.AmbiguousMailbox => StoreError.AmbiguousMailbox,
        error.InvalidId, error.InvalidQueueHandle, error.InvalidFlag, error.InvalidAddress, error.MissingRecipient, error.MissingSender => StoreError.InvalidArg,
        else => err,
    };
}

/// Parses a queue row ID from either a numeric string ("87") or a himalaya handle ("uuid.1.87").
pub fn parseQueueRowId(row_str: []const u8) !u64 {
    const trimmed = mem.trim(u8, row_str, " \t");
    if (trimmed.len == 0) return error.InvalidRow;
    const id_part = if (mem.findScalarLast(u8, trimmed, '.')) |dot| trimmed[dot + 1 ..] else trimmed;
    const id = try std.fmt.parseInt(u64, id_part, 10);
    if (id == 0) return error.InvalidRow;
    return id;
}

pub fn validateSafeArg(arg: []const u8) StoreError!void {
    if (arg.len == 0) return StoreError.InvalidArg;
    if (arg[0] == '-') return StoreError.InvalidArg;
    for (arg) |c| {
        if (c == 0) return StoreError.InvalidArg;
    }
}

pub fn isValidObjectHash(hash: []const u8) bool {
    if (hash.len != 52) return false;
    for (hash) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '2' and c <= '7');
        if (!ok) return false;
    }
    return true;
}

pub fn containsFlagExact(flags: []const []const u8, target: []const u8) bool {
    for (flags) |f| {
        if (mem.eql(u8, f, target)) return true;
    }
    return false;
}

pub fn hasSeenFlag(flags: []const []const u8) bool {
    for (flags) |f| {
        if (std.ascii.eqlIgnoreCase(f, "\\Seen")) return true;
    }
    return false;
}

/// Converts a pimdir `marks` bitmask and space-separated `keywords` string into IMAP-style flag strings.
pub fn decodeFlags(arena: Allocator, marks: u8, keywords: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if ((marks & 1) != 0) try list.append(arena, "\\Seen");
    if ((marks & 2) != 0) try list.append(arena, "\\Answered");
    if ((marks & 4) != 0) try list.append(arena, "\\Flagged");
    if ((marks & 8) != 0) try list.append(arena, "\\Draft");
    if ((marks & 16) != 0) try list.append(arena, "\\Deleted");

    var it = mem.tokenizeScalar(u8, keywords, ' ');
    while (it.next()) |kw| {
        try list.append(arena, try arena.dupe(u8, kw));
    }
    return list.toOwnedSlice(arena);
}

/// Escapes a string as a single-quoted SQLite string literal.
pub fn sqlQuote(arena: Allocator, input: []const u8) ![]u8 {
    for (input) |c| {
        if (c == 0) return StoreError.InvalidSqlInput;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (input) |c| {
        if (c == '\'') {
            try out.appendSlice(arena, "''");
        } else {
            try out.append(arena, c);
        }
    }
    try out.append(arena, '\'');
    return out.toOwnedSlice(arena);
}

/// Builds a quoted SQLite substring LIKE pattern with `\`, `%`, and `_` escaped.
pub fn sqlLikePattern(arena: Allocator, query: []const u8) ![]u8 {
    for (query) |c| {
        if (c == 0) return StoreError.InvalidSqlInput;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "'%");
    for (query) |c| {
        switch (c) {
            '\'' => try out.appendSlice(arena, "''"),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '%' => try out.appendSlice(arena, "\\%"),
            '_' => try out.appendSlice(arena, "\\_"),
            else => try out.append(arena, c),
        }
    }
    try out.appendSlice(arena, "%'");
    return out.toOwnedSlice(arena);
}

test "sqlQuote and sqlLikePattern escape quotes and LIKE wildcards" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("'INBOX'", try sqlQuote(arena, "INBOX"));
    try std.testing.expectEqualStrings("'Bob''s Mail'", try sqlQuote(arena, "Bob's Mail"));
    try std.testing.expectError(StoreError.InvalidSqlInput, sqlQuote(arena, "bad\x00name"));

    try std.testing.expectEqualStrings("'%100\\%\\_a''b%'", try sqlLikePattern(arena, "100%_a'b"));
}

test "isValidObjectHash validates 52-char lowercase base32 blake3 hash" {
    try std.testing.expect(isValidObjectHash("abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrst"));
    try std.testing.expect(!isValidObjectHash("../etc/passwd"));
    try std.testing.expect(!isValidObjectHash("short"));
    try std.testing.expect(!isValidObjectHash("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567ABCDEFGHIJKLMNOPQRST"));
}

test "validateSafeArg rejects empty, leading dash, and NUL" {
    try std.testing.expectError(StoreError.InvalidArg, validateSafeArg(""));
    try std.testing.expectError(StoreError.InvalidArg, validateSafeArg("--evil"));
    try std.testing.expectError(StoreError.InvalidArg, validateSafeArg("bad\x00arg"));
    try validateSafeArg("\\Seen");
    try validateSafeArg("[Gmail]/All Mail");
}

test "decodeFlags and hasSeenFlag map pimdir marks bitmask and keywords" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const flags = try decodeFlags(arena, 1 | 4, "$label1 custom");
    try std.testing.expectEqual(@as(usize, 4), flags.len);
    try std.testing.expectEqualStrings("\\Seen", flags[0]);
    try std.testing.expectEqualStrings("\\Flagged", flags[1]);
    try std.testing.expectEqualStrings("$label1", flags[2]);
    try std.testing.expectEqualStrings("custom", flags[3]);
    try std.testing.expect(hasSeenFlag(flags));
    try std.testing.expect(!hasSeenFlag(&.{"\\Flagged"}));
    try std.testing.expectEqualStrings("+\\Seen", try Store.formatFlagDiff(arena, &.{}, &.{"\\Seen"}));
    try std.testing.expectEqualStrings("+\\Flagged -\\Seen", try Store.formatFlagDiff(arena, &.{"\\Seen"}, &.{"\\Flagged"}));
    try std.testing.expectEqualStrings("no flag change", try Store.formatFlagDiff(arena, &.{"\\Seen"}, &.{"\\Seen"}));
}

test "parseQueueRowId and queue details for submit and append" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(u64, 87), try parseQueueRowId("87"));
    try std.testing.expectEqual(@as(u64, 87), try parseQueueRowId("e7ca6a2589d4dc5991e8f9a5b479d11e.1.87"));
    try std.testing.expectError(error.InvalidRow, parseQueueRowId(""));
    try std.testing.expectError(error.InvalidRow, parseQueueRowId("0"));

    const sub_detail = try Store.buildQueueDetail(arena, .{
        .id = 87,
        .collection = "gmail/imap/[Gmail]/Sent Mail",
        .action = "submit",
        .payload = "{\"rcpts\":[\"a@example.com\",\"b@example.com\"]}",
    });
    try std.testing.expectEqualStrings("To: a@example.com, b@example.com", sub_detail);

    const app_detail = try Store.buildQueueDetail(arena, .{
        .id = 88,
        .collection = "icloud/imap/Drafts",
        .action = "append",
        .payload = "{}",
    });
    try std.testing.expectEqualStrings("Save to Drafts", app_detail);
}

test "readFromHeader guards empty paths and honors xdg_config_home precedence" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Both empty -> SendConfigMissing without probing "/.config/himalaya/config.toml".
    const empty_store: Store = .{
        .io = io,
        .store_root = "/nonexistent",
        .xdg_config_home = "",
    };
    try std.testing.expectError(StoreError.SendConfigMissing, empty_store.readFromHeader(arena, "", "gmail"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try tmp.dir.createDirPath(io, "home/.config/himalaya");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.config/himalaya/config.toml",
        .data =
        \\[accounts.gmail]
        \\email = "home@gmail.com"
        \\display-name = "Home User"
        ,
    });

    const home_dir = try std.fmt.allocPrint(arena, "{s}/home", .{tmp_path});
    const missing_xdg = try std.fmt.allocPrint(arena, "{s}/missing-xdg", .{tmp_path});

    // Missing xdg_config_home file falls back to $HOME/.config/himalaya/config.toml.
    const fallback_store: Store = .{
        .io = io,
        .store_root = tmp_path,
        .xdg_config_home = missing_xdg,
    };
    try std.testing.expectEqualStrings("Home User <home@gmail.com>", try fallback_store.readFromHeader(arena, home_dir, "gmail"));

    // Existing xdg_config_home file takes precedence over $HOME.
    try tmp.dir.createDirPath(io, "xdg/himalaya");
    try tmp.dir.writeFile(io, .{
        .sub_path = "xdg/himalaya/config.toml",
        .data =
        \\[accounts."me@example.com"] # xdg override
        \\email = "xdg@example.com"
        \\display-name = "XDG, User"
        ,
    });
    const xdg_dir = try std.fmt.allocPrint(arena, "{s}/xdg", .{tmp_path});
    const xdg_store: Store = .{
        .io = io,
        .store_root = tmp_path,
        .xdg_config_home = xdg_dir,
    };
    try std.testing.expectEqualStrings("\"XDG, User\" <xdg@example.com>", try xdg_store.readFromHeader(arena, home_dir, "me@example.com"));
    // When XDG config exists, missing account there does not silently fall back to $HOME.
    try std.testing.expectError(StoreError.SendConfigMissing, xdg_store.readFromHeader(arena, home_dir, "gmail"));
}

test "getEmail enforces not_dup_shadow_sql and maps missing object to BodyNotHydrated; listEmails inboxes uses collection name" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fmt.allocPrint(arena, "{s}/pimdir.db", .{tmp_path});

    const hash_missing = "abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrst";
    const hash_dup = "bcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrsta";

    const schema_and_seed = try std.fmt.allocPrint(
        arena,
        \\CREATE TABLE collections (id TEXT PRIMARY KEY, kind TEXT, account TEXT, name TEXT);
        \\CREATE TABLE objects (id INTEGER PRIMARY KEY, hash TEXT, size INTEGER);
        \\CREATE TABLE items (id INTEGER PRIMARY KEY, collection TEXT, seq INTEGER, deleted INTEGER, marks INTEGER, keywords TEXT, object INTEGER, changed INTEGER, retained_by INTEGER, link_id TEXT);
        \\CREATE TABLE bindings (item INTEGER, handle TEXT, base_present INTEGER, base_marks INTEGER, base_flags_known INTEGER, base_keywords TEXT);
        \\CREATE TABLE summary (item INTEGER, uid TEXT, title TEXT, sender TEXT, sender_name TEXT, date TEXT, size INTEGER, attachment INTEGER);
        \\CREATE TABLE summary_value (item INTEGER, name TEXT, value TEXT);
        \\CREATE TABLE queue (id INTEGER PRIMARY KEY, collection TEXT, action TEXT, payload TEXT, target_collection TEXT, object INTEGER, error TEXT);
        \\INSERT INTO collections (id, kind, account, name) VALUES ('work:custom:in', 'message/rfc822', 'work', 'INBOX');
        \\INSERT INTO collections (id, kind, account, name) VALUES ('work:custom:all', 'message/rfc822', 'work', 'All Mail');
        \\INSERT INTO objects (id, hash, size) VALUES (1, '{s}', 128);
        \\INSERT INTO objects (id, hash, size) VALUES (2, '{s}', 128);
        \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES (1, 'work:custom:in', 10, 0, 0, '', 1, 1);
        \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES (2, 'work:custom:all', 10, 0, 0, '', 2, 1);
        \\INSERT INTO bindings (item, handle, base_present, base_marks, base_flags_known, base_keywords) VALUES (1, '10', 1, 0, 1, '');
        \\INSERT INTO bindings (item, handle, base_present, base_marks, base_flags_known, base_keywords) VALUES (2, char(1) || 'dup:10', 1, 0, 1, '');
        \\INSERT INTO summary (item, uid, title, sender, sender_name, date, size, attachment) VALUES (1, '<m1@ex>', 'Subj', 'a@ex', 'A', '2026-01-01T00:00:00Z', 128, 0);
        \\INSERT INTO queue (id, collection, action, payload, error) VALUES (1, 'work:custom:in', 'set-flags', '{{"seq":10,"flags":["\\Seen"]}}', NULL);
    ,
        .{ hash_missing, hash_dup },
    );

    try sqlite.seedTestDatabase(arena, db_path, schema_and_seed);

    const store: Store = .{
        .io = io,
        .store_root = tmp_path,
    };

    // Item 2 has a \x01dup: binding, so getEmail must ignore it instead of returning AmbiguousEmailId;
    // Item 1's object file does not exist on disk, so FileNotFound maps to BodyNotHydrated.
    try std.testing.expectError(StoreError.BodyNotHydrated, store.getEmail(arena, "work", null, 10));

    // Pending set-flags on non-/imap/ collection ID ("work:custom:in") with name "INBOX" adjusts .inboxes unread count.
    const res = try store.listEmails(arena, null, "INBOX", 20, 0, null, .inboxes);
    try std.testing.expectEqual(@as(usize, 1), res.total);
    try std.testing.expectEqual(@as(usize, 0), res.unread);

    // Graph folders can have localized names. The configured inbox alias
    // identifies the same collection and preserves the pending unread count.
    try sqlite.seedTestDatabase(arena, db_path, "UPDATE collections SET name = '收件箱' WHERE id = 'work:custom:in';");
    try tmp.dir.createDirPath(io, "himalaya");
    try tmp.dir.writeFile(io, .{
        .sub_path = "himalaya/config.toml",
        .data = "[accounts.work]\nmailbox.alias.inbox = \"work:custom:in\"\n",
    });
    var localized_store = store;
    localized_store.xdg_config_home = tmp_path;
    const localized = try localized_store.listEmails(arena, null, "INBOX", 20, 0, null, .inboxes);
    try std.testing.expectEqual(@as(usize, 1), localized.total);
    try std.testing.expectEqual(@as(usize, 0), localized.unread);
}

test "Gmail Important mailbox is hidden across accounts, mailboxes, listEmails, and getEmail" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fmt.allocPrint(arena, "{s}/pimdir.db", .{tmp_path});

    const schema_and_seed =
        \\CREATE TABLE collections (id TEXT PRIMARY KEY, kind TEXT, account TEXT, name TEXT);
        \\CREATE TABLE objects (id INTEGER PRIMARY KEY, hash TEXT, size INTEGER);
        \\CREATE TABLE items (id INTEGER PRIMARY KEY, collection TEXT, seq INTEGER, deleted INTEGER, marks INTEGER, keywords TEXT, object INTEGER, changed INTEGER, retained_by INTEGER, link_id TEXT);
        \\CREATE TABLE bindings (item INTEGER, handle TEXT, base_present INTEGER, base_marks INTEGER, base_flags_known INTEGER, base_keywords TEXT);
        \\CREATE TABLE summary (item INTEGER, uid TEXT, title TEXT, sender TEXT, sender_name TEXT, date TEXT, size INTEGER, attachment INTEGER);
        \\CREATE TABLE summary_value (item INTEGER, name TEXT, value TEXT);
        \\CREATE TABLE queue (id INTEGER PRIMARY KEY, collection TEXT, action TEXT, payload TEXT, target_collection TEXT, object INTEGER, error TEXT);
        \\INSERT INTO collections (id, kind, account, name) VALUES ('gmail/imap/INBOX', 'message/rfc822', 'gmail', 'INBOX');
        \\INSERT INTO collections (id, kind, account, name) VALUES ('gmail/imap/[Gmail]/Important', 'message/rfc822', 'gmail', '[Gmail]/Important');
        \\INSERT INTO collections (id, kind, account, name) VALUES ('gmail/imap/Important', 'message/rfc822', 'gmail', 'Important');
        \\INSERT INTO collections (id, kind, account, name) VALUES ('icloud/imap/INBOX', 'message/rfc822', 'icloud', 'INBOX');
        \\INSERT INTO collections (id, kind, account, name) VALUES ('icloud/imap/Important', 'message/rfc822', 'icloud', 'Important');
        \\INSERT INTO objects (id, hash, size) VALUES (1, 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 100);
        \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES (1, 'gmail/imap/INBOX', 1, 0, 0, '', 1, 1);
        \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES (2, 'gmail/imap/[Gmail]/Important', 2, 0, 0, '', 1, 1);
        \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES (3, 'gmail/imap/Important', 3, 0, 0, '', 1, 1);
        \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES (4, 'icloud/imap/Important', 4, 0, 0, '', 1, 1);
        \\INSERT INTO summary (item, uid, title, sender, sender_name, date, size, attachment) VALUES (1, '<1@ex>', 'Inbox Msg', 'a@ex', 'A', '2026-01-01T00:00:00Z', 100, 0);
        \\INSERT INTO summary (item, uid, title, sender, sender_name, date, size, attachment) VALUES (2, '<2@ex>', 'Imp1', 'a@ex', 'A', '2026-01-02T00:00:00Z', 100, 0);
        \\INSERT INTO summary (item, uid, title, sender, sender_name, date, size, attachment) VALUES (3, '<3@ex>', 'Imp2', 'a@ex', 'A', '2026-01-03T00:00:00Z', 100, 0);
        \\INSERT INTO summary (item, uid, title, sender, sender_name, date, size, attachment) VALUES (4, '<4@ex>', 'iCloud Imp', 'a@ex', 'A', '2026-01-04T00:00:00Z', 100, 0);
        \\INSERT INTO queue (id, collection, action, payload, error) VALUES (1, 'gmail/imap/[Gmail]/Important', 'set-flags', '{"seq":2,"flags":["\\Seen"]}', NULL);
    ;

    try sqlite.seedTestDatabase(arena, db_path, schema_and_seed);

    const store: Store = .{
        .io = io,
        .store_root = tmp_path,
    };

    try std.testing.expect(isHiddenMailbox("[Gmail]/Important", "personal"));
    try std.testing.expect(isHiddenMailbox("[gmail]/important", "gmail"));
    try std.testing.expect(isHiddenMailbox("Important", "gmail"));
    try std.testing.expect(!isHiddenMailbox("Important", "icloud"));
    try std.testing.expect(!isHiddenMailbox("INBOX", "gmail"));

    const accounts = try store.listAccounts(arena);
    try std.testing.expectEqual(@as(usize, 2), accounts.len);
    for (accounts) |a| {
        if (mem.eql(u8, a.name, "gmail")) {
            try std.testing.expectEqual(@as(usize, 1), a.mailboxes);
            try std.testing.expectEqual(@as(usize, 1), a.total);
            try std.testing.expectEqual(@as(usize, 1), a.unread);
        } else if (mem.eql(u8, a.name, "icloud")) {
            try std.testing.expectEqual(@as(usize, 2), a.mailboxes);
            try std.testing.expectEqual(@as(usize, 1), a.total);
            try std.testing.expectEqual(@as(usize, 1), a.unread);
        }
    }

    const gm_mb = try store.listMailboxes(arena, "gmail");
    try std.testing.expectEqual(@as(usize, 1), gm_mb.mailboxes.len);
    try std.testing.expectEqualStrings("INBOX", gm_mb.mailboxes[0].name);

    const ic_mb = try store.listMailboxes(arena, "icloud");
    try std.testing.expectEqual(@as(usize, 2), ic_mb.mailboxes.len);

    const gm_all = try store.listEmails(arena, "gmail", "*", 20, 0, null, .account);
    try std.testing.expectEqual(@as(usize, 1), gm_all.total);
    try std.testing.expectEqual(@as(usize, 1), gm_all.unread);
    try std.testing.expectEqualStrings("INBOX", gm_all.emails[0].mailbox);

    const all_acc = try store.listEmails(arena, null, "*", 20, 0, null, .all);
    try std.testing.expectEqual(@as(usize, 2), all_acc.total);
    try std.testing.expectEqual(@as(usize, 2), all_acc.unread);

    const gm_imp = try store.listEmails(arena, "gmail", "[Gmail]/Important", 20, 0, null, .mailbox);
    try std.testing.expectEqual(@as(usize, 0), gm_imp.total);

    try std.testing.expectEqual(@as(?EmailResponse, null), try store.getEmail(arena, "gmail", null, 2));
    try std.testing.expectEqual(@as(?EmailResponse, null), try store.getEmail(arena, "gmail", null, 3));
    try std.testing.expectError(StoreError.BodyNotHydrated, store.getEmail(arena, "icloud", null, 4));
}

test "canceling a sync waiting for the write mutex releases the sync gate" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var gate: SyncGate = .{};
    var write_mutex: Io.Mutex = .init;
    const store: Store = .{
        .io = io,
        .store_root = root,
        .sync_gate = &gate,
        .write_mutex = &write_mutex,
    };
    try write_mutex.lock(io);
    defer write_mutex.unlock(io);

    var task = try Io.concurrent(io, Store.sync, .{ store, arena, "fake-account", .full });
    defer _ = task.cancel(io) catch {};
    const start = Io.Timestamp.now(io, .awake);
    while (!gate.isRunning()) {
        try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }

    try std.testing.expectError(error.Canceled, task.cancel(io));
    try std.testing.expect(!gate.isRunning());
    try gate.acquire();
    gate.release(io);
}
