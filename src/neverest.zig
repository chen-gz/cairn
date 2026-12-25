const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const mime = @import("mime.zig");

pub const max_sqlite_output: usize = 64 * 1024 * 1024; // 64 MiB
pub const max_object_bytes: usize = 64 * 1024 * 1024; // 64 MiB
pub const max_sync_output: usize = 16 * 1024 * 1024; // 16 MiB

pub const AccountInfo = struct {
    name: []const u8,
    mailboxes: usize,
    total: usize,
    unread: usize,
    is_default: bool,
};

pub const MailboxInfo = struct {
    name: []const u8,
    total: usize,
    unread: usize,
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
    InvalidObjectHash,
    BodyNotHydrated,
    SqliteFailed,
    InvalidSqlInput,
    InvalidArg,
    SyncFailed,
    HimalayaFailed,
    SendConfigMissing,
};

pub const SendEmailRequest = struct {
    to: []const u8 = "",
    cc: []const u8 = "",
    subject: []const u8 = "",
    body: []const u8 = "",
    in_reply_to: []const u8 = "",
    references: []const u8 = "",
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

/// Removes CR/LF characters from header values to prevent RFC 5322 header injection.
pub fn sanitizeHeaderValue(arena: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (c == '\r' or c == '\n' or c == 0) continue;
        try out.append(arena, c);
    }
    const slice = try out.toOwnedSlice(arena);
    return arena.dupe(u8, mem.trim(u8, slice, " \t"));
}

fn normalizeCrlf(arena: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\r') {
            try out.appendSlice(arena, "\r\n");
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
        } else if (text[i] == '\n') {
            try out.appendSlice(arena, "\r\n");
        } else {
            try out.append(arena, text[i]);
        }
    }
    return out.toOwnedSlice(arena);
}

/// Builds a standards-compliant RFC 5322 UTF-8 plain-text message ready for `himalaya pimdir message send`.
pub fn buildRfc5322(arena: Allocator, from: []const u8, req: SendEmailRequest) ![]u8 {
    return buildRfc5322Impl(arena, from, req, true);
}

/// Builds an RFC 5322 draft message where `To` is optional.
pub fn buildRfc5322Draft(arena: Allocator, from: []const u8, req: SendEmailRequest) ![]u8 {
    return buildRfc5322Impl(arena, from, req, false);
}

fn buildRfc5322Impl(arena: Allocator, from: []const u8, req: SendEmailRequest, require_to: bool) ![]u8 {
    const s_from = try sanitizeHeaderValue(arena, from);
    const s_to = try sanitizeHeaderValue(arena, req.to);
    const s_cc = try sanitizeHeaderValue(arena, req.cc);
    const s_subj = try sanitizeHeaderValue(arena, req.subject);
    const s_irt = try sanitizeHeaderValue(arena, req.in_reply_to);
    const s_refs = try sanitizeHeaderValue(arena, req.references);
    if (require_to and s_to.len == 0) return StoreError.InvalidArg;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "From: {s}\r\n", .{s_from}));
    if (s_to.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "To: {s}\r\n", .{s_to}));
    }
    if (s_cc.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "Cc: {s}\r\n", .{s_cc}));
    }
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "Subject: {s}\r\n", .{s_subj}));
    if (s_irt.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "In-Reply-To: {s}\r\n", .{s_irt}));
    }
    if (s_refs.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "References: {s}\r\n", .{s_refs}));
    }
    try out.appendSlice(arena, "MIME-Version: 1.0\r\n");
    try out.appendSlice(arena, "Content-Type: text/plain; charset=utf-8\r\n");
    try out.appendSlice(arena, "\r\n");
    const body = try normalizeCrlf(arena, req.body);
    try out.appendSlice(arena, body);
    if (body.len == 0 or !mem.endsWith(u8, body, "\r\n")) {
        try out.appendSlice(arena, "\r\n");
    }
    return out.toOwnedSlice(arena);
}

fn parseTomlStringValue(raw: []const u8) ?[]const u8 {
    const t = mem.trim(u8, raw, " \t\r");
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') {
        return t[1 .. t.len - 1];
    }
    if (t.len >= 2 and t[0] == '\'' and t[t.len - 1] == '\'') {
        return t[1 .. t.len - 1];
    }
    return null;
}

/// Parses `email` and `display-name` for `[accounts.<account>]` from `~/.config/himalaya/config.toml`.
pub fn parseFromFromToml(arena: Allocator, toml: []const u8, account: []const u8) ?[]u8 {
    const section_header = std.fmt.allocPrint(arena, "[accounts.{s}]", .{account}) catch return null;
    var in_section = false;
    var email: ?[]const u8 = null;
    var display_name: ?[]const u8 = null;

    var lines = mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_section = mem.eql(u8, line, section_header);
            continue;
        }
        if (!in_section) continue;
        const eq = mem.findScalar(u8, line, '=') orelse continue;
        const key = mem.trim(u8, line[0..eq], " \t");
        const val = parseTomlStringValue(line[eq + 1 ..]) orelse continue;
        if (mem.eql(u8, key, "email")) {
            email = val;
        } else if (mem.eql(u8, key, "display-name")) {
            display_name = val;
        }
    }

    const addr = email orelse return null;
    if (display_name) |dn| {
        if (dn.len > 0) {
            return std.fmt.allocPrint(arena, "{s} <{s}>", .{ dn, addr }) catch return null;
        }
    }
    return arena.dupe(u8, addr) catch return null;
}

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

pub const Store = struct {
    io: Io,
    store_root: []const u8,
    default_account: ?[]const u8 = null,
    neverest_bin: []const u8 = "neverest",
    himalaya_bin: []const u8 = "himalaya",
    sqlite_bin: []const u8 = "sqlite3",
    write_mutex: ?*Io.Mutex = null,

    pub fn dbPath(self: Store, arena: Allocator) ![]u8 {
        return std.fmt.allocPrint(arena, "{s}/pimdir.db", .{self.store_root});
    }

    pub fn objectPath(self: Store, arena: Allocator, hash: []const u8) ![]u8 {
        if (!isValidObjectHash(hash)) return StoreError.InvalidObjectHash;
        return std.fmt.allocPrint(arena, "{s}/objects/{s}/{s}", .{ self.store_root, hash[0..2], hash });
    }

    fn queryJson(self: Store, arena: Allocator, sql: []const u8) ![]u8 {
        const db = try self.dbPath(arena);
        const res = try std.process.run(arena, self.io, .{
            .argv = &.{ self.sqlite_bin, "-cmd", ".timeout 5000", "-cmd", "PRAGMA query_only = ON;", "-json", db, sql },
            .stdout_limit = .limited(max_sqlite_output),
            .stderr_limit = .limited(1024 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
        });
        if (!res.term.success()) {
            std.log.err("sqlite3 failed: {s}", .{res.stderr});
            return StoreError.SqliteFailed;
        }
        // sqlite3 -json prints empty stdout when a query returns zero rows.
        const trimmed = mem.trim(u8, res.stdout, " \t\r\n");
        if (trimmed.len == 0) return try arena.dupe(u8, "[]");
        return res.stdout;
    }

    const PendingFlagRow = struct {
        collection: []const u8,
        account: []const u8 = "",
        seq: ?u64 = null,
        flags_json: ?[]const u8 = null,
        base_marks: ?u8 = null,
    };

    const PendingFlagEntry = struct {
        collection: []const u8,
        account: []const u8,
        seq: u64,
        flags: []const []const u8,
        base_marks: ?u8,
    };

    const PendingFlagsMap = std.StringHashMapUnmanaged(PendingFlagEntry);

    /// Reads pending (non-parked) `set-flags` actions from the Neverest `queue` table
    /// in append order so the latest queued flag set wins across page reloads.
    fn loadPendingFlags(self: Store, arena: Allocator) !PendingFlagsMap {
        const sql =
            \\SELECT q.collection AS collection,
            \\       coalesce(c.account, '') AS account,
            \\       json_extract(q.payload, '$.seq') AS seq,
            \\       json_extract(q.payload, '$.flags') AS flags_json,
            \\       i.marks AS base_marks
            \\FROM queue q
            \\LEFT JOIN collections c ON c.id = q.collection
            \\LEFT JOIN items i ON i.collection = q.collection AND i.seq = json_extract(q.payload, '$.seq') AND i.deleted = 0
            \\WHERE q.action = 'set-flags' AND q.error IS NULL
            \\  AND json_extract(q.payload, '$.seq') IS NOT NULL
            \\  AND json_extract(q.payload, '$.flags') IS NOT NULL
            \\  AND NOT EXISTS (
            \\    SELECT 1 FROM queue qr
            \\    WHERE qr.error IS NULL
            \\      AND qr.action IN ('move', 'remove')
            \\      AND qr.collection = q.collection
            \\      AND json_extract(qr.payload, '$.seq') = json_extract(q.payload, '$.seq')
            \\  )
            \\ORDER BY q.id ASC;
        ;
        const json = try self.queryJson(arena, sql);
        const rows = std.json.parseFromSliceLeaky([]PendingFlagRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| {
            std.log.warn("failed to parse pending flags json: {s}", .{@errorName(err)});
            return .empty;
        };
        var map: PendingFlagsMap = .empty;
        for (rows) |r| {
            const seq = r.seq orelse continue;
            const flags_json = r.flags_json orelse continue;
            const parsed_flags = std.json.parseFromSliceLeaky([]const []const u8, arena, flags_json, .{
                .allocate = .alloc_always,
            }) catch continue;
            const key = try std.fmt.allocPrint(arena, "{s}:{d}", .{ r.collection, seq });
            try map.put(arena, key, .{
                .collection = r.collection,
                .account = r.account,
                .seq = seq,
                .flags = parsed_flags,
                .base_marks = r.base_marks,
            });
        }
        return map;
    }

    fn applyUnreadDelta(base_unread: usize, delta: i64) usize {
        const signed: i64 = @as(i64, @intCast(base_unread)) + delta;
        return if (signed <= 0) 0 else @intCast(signed);
    }

    const RawAccountRow = struct {
        account: []const u8,
        mailboxes: usize,
        total: usize,
        unread: usize,
    };

    pub fn listAccounts(self: Store, arena: Allocator) ![]AccountInfo {
        const sql =
            \\SELECT c.account AS account,
            \\       count(DISTINCT c.id) AS mailboxes,
            \\       coalesce(sum((SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND 
        ++ visible_item_sql ++
            \\)), 0) AS total,
            \\       coalesce(sum((SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND (i.marks & 1) = 0 AND 
        ++ visible_item_sql ++
            \\)), 0) AS unread
            \\FROM collections c
            \\WHERE c.kind = 'message/rfc822' AND c.account IS NOT NULL
            \\GROUP BY c.account
            \\ORDER BY c.account;
        ;
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawAccountRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const pending = try self.loadPendingFlags(arena);
        const def = self.default_account orelse if (rows.len > 0) rows[0].account else "";
        const out = try arena.alloc(AccountInfo, rows.len);
        for (rows, 0..) |r, i| {
            var delta: i64 = 0;
            var pit = pending.valueIterator();
            while (pit.next()) |entry| {
                if (!mem.eql(u8, entry.account, r.account)) continue;
                const bm = entry.base_marks orelse continue;
                const was_seen = (bm & 1) != 0;
                const now_seen = hasSeenFlag(entry.flags);
                if (!was_seen and now_seen) delta -= 1 else if (was_seen and !now_seen) delta += 1;
            }
            out[i] = .{
                .name = r.account,
                .mailboxes = r.mailboxes,
                .total = r.total,
                .unread = applyUnreadDelta(r.unread, delta),
                .is_default = mem.eql(u8, r.account, def),
            };
        }
        return out;
    }

    pub fn resolveAccount(self: Store, arena: Allocator, maybe_name: ?[]const u8) ![]const u8 {
        const accounts = try self.listAccounts(arena);
        const target = maybe_name orelse self.default_account orelse {
            if (accounts.len == 0) return StoreError.AccountNotFound;
            return accounts[0].name;
        };
        for (accounts) |a| {
            if (mem.eql(u8, a.name, target)) return a.name;
        }
        return StoreError.AccountNotFound;
    }

    const RawMailboxRow = struct {
        id: []const u8,
        name: []const u8,
        total: usize,
        unread: usize,
    };

    pub fn listMailboxes(self: Store, arena: Allocator, account_name: ?[]const u8) !struct {
        account: []const u8,
        mailboxes: []MailboxInfo,
    } {
        const account = try self.resolveAccount(arena, account_name);
        const q_acc = try sqlQuote(arena, account);
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT c.id AS id,
            \\       c.name AS name,
            \\       (SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND {s}) AS total,
            \\       (SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND (i.marks & 1) = 0 AND {s}) AS unread
            \\FROM collections c
            \\WHERE c.kind = 'message/rfc822' AND c.account = {s}
            \\ORDER BY c.name;
            ,
            .{ visible_item_sql, visible_item_sql, q_acc },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawMailboxRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const pending = try self.loadPendingFlags(arena);
        const out = try arena.alloc(MailboxInfo, rows.len);
        for (rows, 0..) |r, i| {
            var delta: i64 = 0;
            var pit = pending.valueIterator();
            while (pit.next()) |entry| {
                if (!mem.eql(u8, entry.collection, r.id)) continue;
                const bm = entry.base_marks orelse continue;
                const was_seen = (bm & 1) != 0;
                const now_seen = hasSeenFlag(entry.flags);
                if (!was_seen and now_seen) delta -= 1 else if (was_seen and !now_seen) delta += 1;
            }
            out[i] = .{
                .name = r.name,
                .total = r.total,
                .unread = applyUnreadDelta(r.unread, delta),
            };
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
    };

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
        try where.appendSlice(arena, visible_item_sql);

        if (scope == .inboxes) {
            try where.appendSlice(arena, " AND upper(c.name) = 'INBOX'");
        } else if (scope != .all) {
            const q_acc = try sqlQuote(arena, account_label);
            const clause = try std.fmt.allocPrint(arena, " AND c.account = {s}", .{q_acc});
            try where.appendSlice(arena, clause);
        }

        if (scope == .mailbox) {
            const q_mb = try sqlQuote(arena, mailbox);
            const clause = try std.fmt.allocPrint(arena, " AND c.name = {s}", .{q_mb});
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
            \\       coalesce(sum(CASE WHEN (i.marks & 1) = 0 THEN 1 ELSE 0 END), 0) AS unread
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN summary s ON s.item = i.id
            \\WHERE {s};
            ,
            .{where.items},
        );
        const count_json = try self.queryJson(arena, count_sql);
        const count_rows = try std.json.parseFromSliceLeaky([]RawCountsRow, arena, count_json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const total = if (count_rows.len > 0) count_rows[0].total else 0;
        const unread = if (count_rows.len > 0) count_rows[0].unread else 0;

        const list_sql = try std.fmt.allocPrint(
            arena,
            \\SELECT i.seq AS id,
            \\       c.id AS collection_id,
            \\       c.account AS account,
            \\       c.name AS mailbox,
            \\       coalesce(s.uid, '') AS message_id,
            \\       coalesce(s.title, '') AS subject,
            \\       coalesce(s.sender, '') AS "from",
            \\       coalesce(s.sender_name, '') AS from_name,
            \\       coalesce(s.date, '') AS date,
            \\       coalesce(s.size, o.size, 0) AS size,
            \\       coalesce(s.attachment, 0) AS attachment,
            \\       i.marks AS marks,
            \\       i.keywords AS keywords
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN summary s ON s.item = i.id
            \\LEFT JOIN objects o ON o.id = i.object
            \\WHERE {s}
            \\ORDER BY coalesce(s.date, '') DESC, i.seq DESC
            \\LIMIT {d} OFFSET {d};
            ,
            .{ where.items, limit, offset },
        );
        const list_json = try self.queryJson(arena, list_sql);
        const rows = try std.json.parseFromSliceLeaky([]RawEmailRow, arena, list_json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const pending = try self.loadPendingFlags(arena);

        const emails = try arena.alloc(EmailSummary, rows.len);
        for (rows, 0..) |r, idx| {
            const pkey = try std.fmt.allocPrint(arena, "{s}:{d}", .{ r.collection_id, r.id });
            const effective_flags = if (pending.get(pkey)) |entry|
                entry.flags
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

        const target_col_id: ?[]const u8 = if (scope == .mailbox)
            try self.resolveCollectionId(arena, account_label, mailbox)
        else
            null;

        var unread_delta: i64 = 0;
        if (clean_q == null) {
            var pit = pending.valueIterator();
            while (pit.next()) |entry| {
                if (scope == .inboxes) {
                    if (!std.ascii.eqlIgnoreCase(shortCollectionName(entry.collection), "INBOX")) continue;
                } else {
                    if (scope != .all and !mem.eql(u8, entry.account, account_label)) continue;
                    if (target_col_id) |cid| {
                        if (!mem.eql(u8, entry.collection, cid)) continue;
                    }
                }
                const bm = entry.base_marks orelse continue;
                const was_seen = (bm & 1) != 0;
                const now_seen = hasSeenFlag(entry.flags);
                if (!was_seen and now_seen) unread_delta -= 1 else if (was_seen and !now_seen) unread_delta += 1;
            }
        } else {
            // In search mode, adjust unread count only for matching rows on the current page
            // (exact when all matches fit on one page; avoids skewing with unrelated queued items).
            for (rows, 0..) |r, idx| {
                const base_seen = (r.marks & 1) != 0;
                const eff_seen = hasSeenFlag(emails[idx].flags);
                if (!base_seen and eff_seen) unread_delta -= 1 else if (base_seen and !eff_seen) unread_delta += 1;
            }
        }

        return .{
            .account = account_label,
            .mailbox = mailbox_label,
            .scope = @tagName(scope),
            .query = clean_q,
            .total = total,
            .unread = applyUnreadDelta(unread, unread_delta),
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
            break :blk try std.fmt.allocPrint(arena, "AND (c.id = {s} OR c.name = {s})", .{ q, q });
        } else "";

        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT i.seq AS id,
            \\       c.id AS collection_id,
            \\       c.account AS account,
            \\       c.name AS mailbox,
            \\       i.marks AS marks,
            \\       i.keywords AS keywords,
            \\       o.hash AS hash
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN objects o ON o.id = i.object
            \\WHERE c.kind = 'message/rfc822' AND i.seq = {d} AND i.deleted = 0 {s} {s}
            \\LIMIT 2;
            ,
            .{ seq, account_clause, mailbox_clause },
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
        const raw_bytes = try Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_object_bytes));
        const parsed = try mime.parseEmail(arena, raw_bytes);
        const pending = try self.loadPendingFlags(arena);
        const pkey = try std.fmt.allocPrint(arena, "{s}:{d}", .{ row.collection_id, row.id });
        const effective_flags = if (pending.get(pkey)) |entry|
            entry.flags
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

    pub fn sync(self: Store, arena: Allocator, account_name: ?[]const u8, queue_only: bool) ![]u8 {
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, self.neverest_bin);
        try argv.append(arena, "--json");
        if (account_name) |acc| {
            const resolved = try self.resolveAccount(arena, acc);
            try argv.append(arena, "-a");
            try argv.append(arena, resolved);
        }
        try argv.append(arena, "sync");
        if (queue_only) {
            try argv.append(arena, "--queue-only");
        }

        const res = try std.process.run(arena, self.io, .{
            .argv = argv.items,
            .stdout_limit = .limited(max_sync_output),
            .stderr_limit = .limited(1024 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
        });
        const exit_code: u8 = switch (res.term) {
            .exited => |c| c,
            else => 255,
        };
        // Neverest exits 0 (clean) or 3 (completed with parked item warnings).
        if (exit_code != 0 and exit_code != 3) {
            std.log.err("neverest sync failed (exit {d}): stderr={s} stdout={s}", .{ exit_code, res.stderr, res.stdout });
            return StoreError.SyncFailed;
        }
        const trimmed = mem.trim(u8, res.stdout, " \t\r\n");
        if (trimmed.len == 0) {
            return std.fmt.allocPrint(arena, "{{\"exit_code\":{d},\"ok\":{}}}", .{ exit_code, exit_code == 0 });
        }
        return arena.dupe(u8, trimmed);
    }

    fn runHimalayaRaw(self: Store, arena: Allocator, account: []const u8, sub_args: []const []const u8) !CmdResult {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, self.himalaya_bin);
        try argv.append(arena, "--json");
        try argv.append(arena, "-a");
        try argv.append(arena, account);
        try argv.appendSlice(arena, sub_args);

        const res = try std.process.run(arena, self.io, .{
            .argv = argv.items,
            .stdout_limit = .limited(max_sync_output),
            .stderr_limit = .limited(1024 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        });
        const exit_code: u8 = switch (res.term) {
            .exited => |c| c,
            else => 255,
        };
        // Himalaya exits 0 (ok) or 3 (item-level errors reported in JSON output).
        if (exit_code != 0 and exit_code != 3) {
            std.log.err("himalaya failed (exit {d}): stderr={s} stdout={s}", .{ exit_code, res.stderr, res.stdout });
            return StoreError.HimalayaFailed;
        }
        const trimmed = mem.trim(u8, res.stdout, " \t\r\n");
        const out = if (trimmed.len == 0)
            try std.fmt.allocPrint(arena, "{{\"exit_code\":{d},\"ok\":{}}}", .{ exit_code, exit_code == 0 })
        else
            try arena.dupe(u8, trimmed);
        return .{ .stdout = out, .exit_code = exit_code };
    }

    fn runHimalaya(self: Store, arena: Allocator, account: []const u8, sub_args: []const []const u8) ![]u8 {
        const res = try self.runHimalayaRaw(arena, account, sub_args);
        return res.stdout;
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
            \\LIMIT 1;
            ,
            .{ q_acc, q_mb, q_mb },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawCollectionIdRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (rows.len > 0) return rows[0].id;
        return mailbox;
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
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(mailbox);
        for (add_flags) |f| try validateSafeArg(f);
        for (remove_flags) |f| try validateSafeArg(f);
        const col_id = try self.resolveCollectionId(arena, account, mailbox);

        const id_str = try std.fmt.allocPrint(arena, "{d}", .{id});
        var add_out: []const u8 = "null";
        var rem_out: []const u8 = "null";
        var exit_code: u8 = 0;

        if (add_flags.len > 0) {
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(arena, &.{ "pimdir", "flag", "add", "-m", col_id });
            for (add_flags) |f| {
                try args.append(arena, "-f");
                try args.append(arena, f);
            }
            try args.append(arena, id_str);
            const r = try self.runHimalayaRaw(arena, account, args.items);
            add_out = r.stdout;
            if (r.exit_code != 0) exit_code = r.exit_code;
        }

        if (remove_flags.len > 0) {
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(arena, &.{ "pimdir", "flag", "remove", "-m", col_id });
            for (remove_flags) |f| {
                try args.append(arena, "-f");
                try args.append(arena, f);
            }
            try args.append(arena, id_str);
            const r = try self.runHimalayaRaw(arena, account, args.items);
            rem_out = r.stdout;
            if (r.exit_code != 0) exit_code = r.exit_code;
        }

        const acc_json = try std.json.Stringify.valueAlloc(arena, account, .{});
        return std.fmt.allocPrint(arena, "{{\"ok\":{},\"exit_code\":{d},\"account\":{s},\"id\":{d},\"added\":{s},\"removed\":{s}}}", .{
            exit_code == 0,
            exit_code,
            acc_json,
            id,
            add_out,
            rem_out,
        });
    }

    pub fn moveEmail(
        self: Store,
        arena: Allocator,
        account_name: ?[]const u8,
        from_mailbox: []const u8,
        to_mailbox: []const u8,
        id: u64,
    ) ![]u8 {
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(from_mailbox);
        try validateSafeArg(to_mailbox);
        const from_id = try self.resolveCollectionId(arena, account, from_mailbox);
        const to_id = try self.resolveCollectionId(arena, account, to_mailbox);
        const id_str = try std.fmt.allocPrint(arena, "{d}", .{id});
        return self.runHimalaya(arena, account, &.{ "message", "move", "-f", from_id, "-t", to_id, id_str });
    }

    pub fn deleteEmail(
        self: Store,
        arena: Allocator,
        account_name: ?[]const u8,
        mailbox: []const u8,
        id: u64,
    ) ![]u8 {
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(mailbox);
        const col_id = try self.resolveCollectionId(arena, account, mailbox);
        const id_str = try std.fmt.allocPrint(arena, "{d}", .{id});
        return self.runHimalaya(arena, account, &.{ "message", "delete", "-m", col_id, id_str });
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
        const json = self.queryJson(arena, sql) catch return arr;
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
        const raw = try self.runHimalaya(arena, account, &.{ "pimdir", "queue", "list" });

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
        const det_json = self.queryJson(arena, sql) catch return raw;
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

    const QueueObjectRow = struct {
        id: u64,
        collection: []const u8 = "",
        action: []const u8 = "",
        hash: ?[]const u8 = null,
    };

    pub fn getQueueEmail(self: Store, arena: Allocator, account_name: ?[]const u8, row_str: []const u8) !?QueueEmailResponse {
        const account = try self.resolveAccount(arena, account_name);
        const row_id = parseQueueRowId(row_str) catch return StoreError.InvalidArg;
        const q_acc = try sqlQuote(arena, account);
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT q.id AS id,
            \\       q.collection AS collection,
            \\       q.action AS action,
            \\       o.hash AS hash
            \\FROM queue q
            \\LEFT JOIN collections c ON c.id = q.collection
            \\LEFT JOIN objects o ON o.id = q.object
            \\WHERE q.id = {d} AND c.account = {s}
            \\LIMIT 1;
            ,
            .{ row_id, q_acc },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]QueueObjectRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (rows.len == 0) return null;
        const row = rows[0];
        const hash = row.hash orelse return StoreError.BodyNotHydrated;
        const path = try self.objectPath(arena, hash);
        const raw_bytes = Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_object_bytes)) catch |err| switch (err) {
            error.FileNotFound => return StoreError.BodyNotHydrated,
            else => return err,
        };
        const parsed = try mime.parseEmail(arena, raw_bytes);
        return QueueEmailResponse{
            .account = account,
            .row = row.id,
            .kind = row.action,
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
        const sql = try std.fmt.allocPrint(
            arena,
            \\SELECT id FROM collections
            \\WHERE kind = 'message/rfc822'
            \\  AND account = {s}
            \\  AND (lower(name) = 'drafts' OR lower(name) LIKE '%/drafts')
            \\ORDER BY CASE WHEN lower(name) = 'drafts' THEN 0 ELSE 1 END
            \\LIMIT 1;
            ,
            .{q_acc},
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawCollectionIdRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (rows.len > 0) return rows[0].id;
        return self.resolveCollectionId(arena, account, "Drafts");
    }

    fn runHimalayaWithStdin(
        self: Store,
        arena: Allocator,
        argv: []const []const u8,
        input: []const u8,
        op_name: []const u8,
    ) ![]u8 {
        var child = try std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(self.io);

        if (child.stdin) |stdin_file| {
            try stdin_file.writeStreamingAll(self.io, input);
            stdin_file.close(self.io);
            child.stdin = null;
        }

        var out_buf: [4096]u8 = undefined;
        var out_reader = child.stdout.?.reader(self.io, &out_buf);
        const stdout = try out_reader.interface.allocRemaining(arena, .limited(1024 * 1024));

        var err_buf: [4096]u8 = undefined;
        var err_reader = child.stderr.?.reader(self.io, &err_buf);
        const stderr = try err_reader.interface.allocRemaining(arena, .limited(1024 * 1024));

        const term = try child.wait(self.io);
        const exit_code: u8 = switch (term) {
            .exited => |c| c,
            else => 255,
        };
        if (exit_code != 0) {
            std.log.err("himalaya {s} failed (exit {d}): stderr={s} stdout={s}", .{ op_name, exit_code, stderr, stdout });
            return StoreError.HimalayaFailed;
        }
        const trimmed = mem.trim(u8, stdout, " \t\r\n");
        if (trimmed.len == 0) {
            return std.fmt.allocPrint(arena, "{{\"ok\":true,\"exit_code\":0}}", .{});
        }
        return arena.dupe(u8, trimmed);
    }

    pub fn cancelQueue(self: Store, arena: Allocator, account_name: ?[]const u8, row: []const u8) ![]u8 {
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(row);
        return self.runHimalaya(arena, account, &.{ "pimdir", "queue", "cancel", "-y", row });
    }

    fn readFromHeader(self: Store, arena: Allocator, home: []const u8, account: []const u8) ![]u8 {
        const cfg_path = try std.fmt.allocPrint(arena, "{s}/.config/himalaya/config.toml", .{home});
        const toml = Io.Dir.cwd().readFileAlloc(self.io, cfg_path, arena, .limited(1024 * 1024)) catch {
            return StoreError.SendConfigMissing;
        };
        return parseFromFromToml(arena, toml, account) orelse StoreError.SendConfigMissing;
    }

    /// Stages an outbound email into Neverest's queue via `himalaya pimdir message send` (stdin).
    /// The message is sent over SMTP on the next `neverest sync`.
    pub fn sendEmail(
        self: Store,
        arena: Allocator,
        home: []const u8,
        account_name: ?[]const u8,
        req: SendEmailRequest,
    ) ![]u8 {
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        const from = try self.readFromHeader(arena, home, account);
        const raw_msg = try buildRfc5322(arena, from, req);
        return self.runHimalayaWithStdin(
            arena,
            &.{ self.himalaya_bin, "--json", "-a", account, "pimdir", "message", "send" },
            raw_msg,
            "send",
        );
    }

    /// Stages a draft email into the account's Drafts mailbox via `himalaya pimdir message add -f draft`.
    pub fn saveDraft(
        self: Store,
        arena: Allocator,
        home: []const u8,
        account_name: ?[]const u8,
        req: SendEmailRequest,
    ) ![]u8 {
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        const drafts_col = try self.resolveDraftsCollectionId(arena, account);
        const from = try self.readFromHeader(arena, home, account);
        const raw_msg = try buildRfc5322Draft(arena, from, req);
        return self.runHimalayaWithStdin(
            arena,
            &.{ self.himalaya_bin, "--json", "-a", account, "pimdir", "message", "add", "-m", drafts_col, "-f", "draft" },
            raw_msg,
            "save-draft",
        );
    }
};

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

test "buildRfc5322 sanitizes header injection and parses himalaya TOML From" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const toml =
        \\[accounts.gmail]
        \\email = "alice@gmail.com"
        \\display-name = "Alice"
        \\
        \\[accounts.icloud]
        \\email = "alice@example.com"
    ;
    try std.testing.expectEqualStrings("Alice <alice@gmail.com>", parseFromFromToml(arena, toml, "gmail").?);
    try std.testing.expectEqualStrings("alice@example.com", parseFromFromToml(arena, toml, "icloud").?);
    try std.testing.expect(parseFromFromToml(arena, toml, "missing") == null);

    const msg = try buildRfc5322(arena, "Alice <alice@gmail.com>", .{
        .to = "bob@example.com\r\nBcc: evil@attacker.com",
        .subject = "Re: Hello",
        .in_reply_to = "<123@example.com>",
        .body = "Line 1\nLine 2",
    });
    try std.testing.expect(mem.find(u8, msg, "\r\nBcc:") == null);
    try std.testing.expect(mem.find(u8, msg, "In-Reply-To: <123@example.com>\r\n") != null);
    try std.testing.expect(mem.endsWith(u8, msg, "\r\n\r\nLine 1\r\nLine 2\r\n"));

    // Drafts allow omitting `To`.
    const draft = try buildRfc5322Draft(arena, "Alice <alice@gmail.com>", .{
        .subject = "WIP",
        .body = "draft text",
    });
    try std.testing.expect(mem.find(u8, draft, "To:") == null);
    try std.testing.expect(mem.find(u8, draft, "Subject: WIP\r\n") != null);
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
