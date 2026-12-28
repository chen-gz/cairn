const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const mime = @import("mime.zig");
pub const sqlite = @import("sqlite.zig");

pub const max_sqlite_output = sqlite.max_sqlite_output;
pub const max_object_bytes: usize = 64 * 1024 * 1024; // 64 MiB
pub const max_sync_output: usize = 16 * 1024 * 1024; // 16 MiB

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
    total: usize,
    unread: usize,
};

pub const SyncMode = enum { full, queue_only, intents_only };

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
    StoreConfigMismatch,
    SyncInProgress,
};

pub const SendEmailRequest = struct {
    to: []const u8 = "",
    cc: []const u8 = "",
    subject: []const u8 = "",
    body: []const u8 = "",
    html_body: []const u8 = "",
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

fn encodeBase64Wrapped(arena: Allocator, input: []const u8) ![]u8 {
    const encoder = std.base64.standard.Encoder;
    const raw_len = encoder.calcSize(input.len);
    const raw = try arena.alloc(u8, raw_len);
    _ = encoder.encode(raw, input);
    if (raw.len <= 76) return raw;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len + (raw.len / 76 + 1) * 2);
    var i: usize = 0;
    while (i < raw.len) : (i += 76) {
        if (i > 0) try out.appendSlice(arena, "\r\n");
        const end = @min(i + 76, raw.len);
        try out.appendSlice(arena, raw[i..end]);
    }
    return out.toOwnedSlice(arena);
}

fn pickAlternativeBoundary(arena: Allocator, plain: []const u8, html: []const u8) ![]const u8 {
    var suffix: usize = 0;
    while (true) : (suffix += 1) {
        const b = if (suffix == 0)
            try arena.dupe(u8, "----=_Cairn_Alt_001")
        else
            try std.fmt.allocPrint(arena, "----=_Cairn_Alt_{d}", .{suffix});
        if (mem.find(u8, plain, b) == null and mem.find(u8, html, b) == null) return b;
    }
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

    const plain_body = try normalizeCrlf(arena, req.body);
    if (req.html_body.len > 0) {
        const html_body = try normalizeCrlf(arena, req.html_body);
        const boundary = try pickAlternativeBoundary(arena, plain_body, html_body);
        const b64_plain = try encodeBase64Wrapped(arena, plain_body);
        const b64_html = try encodeBase64Wrapped(arena, html_body);
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "Content-Type: multipart/alternative; boundary=\"{s}\"\r\n\r\n", .{boundary}));
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "--{s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n{s}\r\n", .{ boundary, b64_plain }));
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "--{s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n{s}\r\n--{s}--\r\n", .{ boundary, b64_html, boundary }));
    } else {
        try out.appendSlice(arena, "Content-Type: text/plain; charset=utf-8\r\n");
        try out.appendSlice(arena, "\r\n");
        try out.appendSlice(arena, plain_body);
        if (plain_body.len == 0 or !mem.endsWith(u8, plain_body, "\r\n")) {
            try out.appendSlice(arena, "\r\n");
        }
    }
    return out.toOwnedSlice(arena);
}

fn stripTomlComment(line: []const u8) []const u8 {
    var in_double = false;
    var in_single = false;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (in_double) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_double = false;
            }
        } else if (in_single) {
            if (c == '\'') {
                in_single = false;
            }
        } else {
            if (c == '"') {
                in_double = true;
            } else if (c == '\'') {
                in_single = true;
            } else if (c == '#') {
                return mem.trimEnd(u8, line[0..i], " \t\r");
            }
        }
    }
    return mem.trimEnd(u8, line, " \t\r");
}

const TomlSliceRem = struct {
    val: []const u8,
    rem: []const u8,
};

fn parseTomlBasicString(arena: Allocator, raw: []const u8) ?TomlSliceRem {
    if (raw.len < 2 or raw[0] != '"') return null;
    var out: std.ArrayList(u8) = .empty;
    var has_escape = false;
    var i: usize = 1;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '"') {
            const val = if (has_escape)
                out.toOwnedSlice(arena) catch return null
            else
                raw[1..i];
            return .{ .val = val, .rem = raw[i + 1 ..] };
        }
        if (c == '\\') {
            if (!has_escape) {
                has_escape = true;
                out.appendSlice(arena, raw[1..i]) catch return null;
            }
            i += 1;
            if (i >= raw.len) return null;
            const esc: u8 = switch (raw[i]) {
                '\\' => '\\',
                '"' => '"',
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => raw[i],
            };
            out.append(arena, esc) catch return null;
        } else if (has_escape) {
            out.append(arena, c) catch return null;
        }
    }
    return null;
}

fn parseTomlLiteralString(raw: []const u8) ?TomlSliceRem {
    if (raw.len < 2 or raw[0] != '\'') return null;
    const end = mem.findScalarPos(u8, raw, 1, '\'') orelse return null;
    return .{ .val = raw[1..end], .rem = raw[end + 1 ..] };
}

fn parseTomlKeySegment(arena: Allocator, raw: []const u8) ?TomlSliceRem {
    const s = mem.trimStart(u8, raw, " \t");
    if (s.len == 0) return null;
    if (s[0] == '"') return parseTomlBasicString(arena, s);
    if (s[0] == '\'') return parseTomlLiteralString(s);
    var len: usize = 0;
    while (len < s.len) : (len += 1) {
        const c = s[len];
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) break;
    }
    if (len == 0) return null;
    return .{ .val = s[0..len], .rem = s[len..] };
}

fn isAccountsSection(arena: Allocator, line: []const u8, account: []const u8) bool {
    if (line.len < 3 or line[0] != '[' or line[line.len - 1] != ']') return false;
    if (line[1] == '[') return false;
    const inner = mem.trim(u8, line[1 .. line.len - 1], " \t");
    const seg1 = parseTomlKeySegment(arena, inner) orelse return false;
    if (!mem.eql(u8, seg1.val, "accounts")) return false;
    const after_dot_ws = mem.trimStart(u8, seg1.rem, " \t");
    if (after_dot_ws.len == 0 or after_dot_ws[0] != '.') return false;
    const seg2 = parseTomlKeySegment(arena, after_dot_ws[1..]) orelse return false;
    if (mem.trim(u8, seg2.rem, " \t").len != 0) return false;
    return mem.eql(u8, seg2.val, account);
}

fn parseTomlStringValue(arena: Allocator, raw: []const u8) ?[]const u8 {
    const clean = mem.trim(u8, stripTomlComment(raw), " \t\r");
    if (clean.len == 0) return null;
    const parsed = if (clean[0] == '"')
        parseTomlBasicString(arena, clean) orelse return null
    else if (clean[0] == '\'')
        parseTomlLiteralString(clean) orelse return null
    else
        return null;
    if (mem.trim(u8, parsed.rem, " \t\r").len != 0) return null;
    return parsed.val;
}

fn accountConfigValue(arena: Allocator, toml: []const u8, account: []const u8, table: []const u8, key: []const u8) ?[]const u8 {
    const section_suffix = std.fmt.allocPrint(arena, ".{s}]", .{table}) catch return null;
    const dotted_key = std.fmt.allocPrint(arena, "{s}.{s}", .{ table, key }) catch return null;
    var mode: enum { none, account_section, subtable } = .none;
    var lines = mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, stripTomlComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            mode = .none;
            if (isAccountsSection(arena, line, account)) {
                mode = .account_section;
            } else if (mem.endsWith(u8, line, section_suffix)) {
                const parent = std.fmt.allocPrint(arena, "{s}]", .{line[0 .. line.len - section_suffix.len]}) catch return null;
                if (isAccountsSection(arena, parent, account)) mode = .subtable;
            }
            continue;
        }
        if (mode == .none) continue;
        const eq = mem.findScalar(u8, line, '=') orelse continue;
        const lhs = mem.trim(u8, line[0..eq], " \t");
        if (mem.eql(u8, lhs, if (mode == .subtable) key else dotted_key)) {
            return parseTomlStringValue(arena, line[eq + 1 ..]);
        }
    }
    return null;
}

fn needsRfc5322Quoting(s: []const u8) bool {
    for (s) |c| {
        switch (c) {
            '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '.', '[', ']' => return true,
            else => if ((c < 0x20 and c != '\t') or c == 0x7f) return true,
        }
    }
    return false;
}

fn formatDisplayName(arena: Allocator, dn: []const u8) ![]const u8 {
    if (!needsRfc5322Quoting(dn)) return dn;
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (dn) |c| {
        if (c == '"' or c == '\\') {
            try out.append(arena, '\\');
        }
        try out.append(arena, c);
    }
    try out.append(arena, '"');
    return out.toOwnedSlice(arena);
}

/// Parses `email` and `display-name` for `[accounts.<account>]` from `~/.config/himalaya/config.toml`.
pub fn parseFromFromToml(arena: Allocator, toml: []const u8, account: []const u8) ?[]u8 {
    var in_section = false;
    var email: ?[]const u8 = null;
    var display_name: ?[]const u8 = null;

    var lines = mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, stripTomlComment(raw_line), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            in_section = isAccountsSection(arena, line, account);
            continue;
        }
        if (!in_section) continue;
        const lhs = parseTomlKeySegment(arena, line) orelse continue;
        const after_key = mem.trimStart(u8, lhs.rem, " \t");
        if (after_key.len == 0 or after_key[0] != '=') continue;
        const val = parseTomlStringValue(arena, after_key[1..]) orelse continue;
        if (mem.eql(u8, lhs.val, "email")) {
            email = val;
        } else if (mem.eql(u8, lhs.val, "display-name")) {
            display_name = val;
        }
    }

    const addr = email orelse return null;
    if (display_name) |dn| {
        if (dn.len > 0) {
            const formatted_dn = formatDisplayName(arena, dn) catch return null;
            return std.fmt.allocPrint(arena, "{s} <{s}>", .{ formatted_dn, addr }) catch return null;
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
    neverest_bin: []const u8 = "neverest",
    himalaya_bin: []const u8 = "himalaya",
    write_mutex: ?*Io.Mutex = null,
    sync_running: ?*std.atomic.Value(bool) = null,
    db_pool: ?*sqlite.Pool = null,

    pub fn dbPath(self: Store, arena: Allocator) ![]u8 {
        return std.fmt.allocPrint(arena, "{s}/pimdir.db", .{self.store_root});
    }

    pub fn objectPath(self: Store, arena: Allocator, hash: []const u8) ![]u8 {
        if (!isValidObjectHash(hash)) return StoreError.InvalidObjectHash;
        return std.fmt.allocPrint(arena, "{s}/objects/{s}/{s}", .{ self.store_root, hash[0..2], hash });
    }

    fn queryJson(self: Store, arena: Allocator, sql: []const u8) ![]u8 {
        const db = try self.dbPath(arena);
        return sqlite.queryJson(self.db_pool, self.io, arena, db, sql) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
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
            \\       (SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0 AND {s} AND {s}) AS unread
            \\FROM collections c
            \\WHERE c.kind = 'message/rfc822' AND c.account = {s} AND {s}
            \\ORDER BY c.name;
        ,
            .{ visible_item_sql, effective_unread_sql, visible_item_sql, q_acc, visible_collection_sql },
        );
        const json = try self.queryJson(arena, sql);
        const rows = try std.json.parseFromSliceLeaky([]RawMailboxRow, arena, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const out = try arena.alloc(MailboxInfo, rows.len);
        for (rows, 0..) |r, i| {
            out[i] = .{
                .name = r.name,
                .total = r.total,
                .unread = r.unread,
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
        pending_flags: ?[]const u8 = null,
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
        try where.appendSlice(arena, visible_collection_sql);
        try where.appendSlice(arena, " AND ");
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
            \\       c.name AS mailbox,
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
            .{ pending_flags_sql, where.items, limit, offset },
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
            \\       o.hash AS hash,
            \\       {s} AS pending_flags
            \\FROM items i
            \\JOIN collections c ON c.id = i.collection
            \\LEFT JOIN objects o ON o.id = i.object
            \\WHERE c.kind = 'message/rfc822' AND i.seq = {d} AND i.deleted = 0 AND {s} AND {s} {s} {s}
            \\LIMIT 2;
        ,
            .{ pending_flags_sql, seq, visible_collection_sql, visible_item_sql, account_clause, mailbox_clause },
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

    fn configFile(self: Store, arena: Allocator, tool: []const u8) ![]const u8 {
        if (self.xdg_config_home.len > 0) {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}/config.toml", .{ self.xdg_config_home, tool });
            if (Io.Dir.cwd().statFile(self.io, path, .{})) |_| {
                return path;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return StoreError.StoreConfigMismatch,
            }
        }
        if (self.home_dir.len == 0) return StoreError.StoreConfigMismatch;
        return std.fmt.allocPrint(arena, "{s}/.config/{s}/config.toml", .{ self.home_dir, tool });
    }

    fn validateStoreConfig(self: Store, arena: Allocator, config: []const u8, account: []const u8, tool: []const u8) !void {
        const toml = Io.Dir.cwd().readFileAlloc(self.io, config, arena, .limited(1024 * 1024)) catch return StoreError.StoreConfigMismatch;
        const is_neverest = mem.eql(u8, tool, "neverest");
        const table = if (is_neverest) "store" else "pimdir";
        const root = accountConfigValue(arena, toml, account, table, "root") orelse return StoreError.StoreConfigMismatch;
        if (!is_neverest) {
            const configured = accountConfigValue(arena, toml, account, table, "account") orelse return StoreError.StoreConfigMismatch;
            if (!mem.eql(u8, configured, account)) return StoreError.StoreConfigMismatch;
        }
        const expanded = if (mem.startsWith(u8, root, "~/") and self.home_dir.len > 0)
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ self.home_dir, root[2..] })
        else
            root;
        if (!std.fs.path.isAbsolute(expanded)) return StoreError.StoreConfigMismatch;
        const actual = Io.Dir.cwd().realPathFileAlloc(self.io, expanded, arena) catch return StoreError.StoreConfigMismatch;
        const expected = Io.Dir.cwd().realPathFileAlloc(self.io, self.store_root, arena) catch return StoreError.StoreConfigMismatch;
        if (!mem.eql(u8, actual, expected)) return StoreError.StoreConfigMismatch;
    }

    pub fn sync(self: Store, arena: Allocator, account_name: ?[]const u8, mode: SyncMode) ![]u8 {
        if (self.sync_running) |running| {
            if (running.swap(true, .acq_rel)) return StoreError.SyncInProgress;
        }
        defer if (self.sync_running) |running| running.store(false, .release);
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, self.neverest_bin);
        try argv.append(arena, "--json");
        const config = try self.configFile(arena, "neverest");
        const accounts = if (account_name) |acc| blk: {
            const resolved = try self.resolveAccount(arena, acc);
            break :blk try arena.dupe([]const u8, &.{resolved});
        } else blk: {
            const rows = try self.listAccountNames(arena);
            const names = try arena.alloc([]const u8, rows.len);
            for (rows, 0..) |row, i| names[i] = row.account;
            break :blk names;
        };
        if (accounts.len == 0) return StoreError.AccountNotFound;
        for (accounts) |account| {
            try self.validateStoreConfig(arena, config, account, "neverest");
            try argv.appendSlice(arena, &.{ "-a", account });
        }
        try argv.append(arena, "sync");
        switch (mode) {
            // Full sync performs Neverest's automatic three-way merge.
            // Unmergeable conflicts remain recorded by the engine.
            .full => {},
            .queue_only => try argv.append(arena, "--queue-only"),
            .intents_only => try argv.append(arena, "--intents-only"),
        }

        try argv.appendSlice(arena, &.{ "-c", config });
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
        return @import("sync_result.zig").encode(arena, exit_code, res.stdout, res.stderr);
    }

    fn runHimalayaRaw(self: Store, arena: Allocator, account: []const u8, sub_args: []const []const u8) !CmdResult {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, self.himalaya_bin);
        try argv.append(arena, "--json");
        try argv.append(arena, "-a");
        try argv.append(arena, account);
        const config = try self.configFile(arena, "himalaya");
        try self.validateStoreConfig(arena, config, account, "himalaya");
        try argv.appendSlice(arena, &.{ "-c", config });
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
        if (res.exit_code != 0) return StoreError.HimalayaFailed;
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
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "pimdir", "flag", action, "-m", collection });
        for (flags) |flag| try args.appendSlice(arena, &.{ "-f", flag });
        try args.append(arena, try std.fmt.allocPrint(arena, "{d}", .{id}));
        return self.runHimalayaRaw(arena, account, args.items);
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
        if (self.write_mutex) |m| m.lockUncancelable(self.io);
        defer if (self.write_mutex) |m| m.unlock(self.io);

        const account = try self.resolveAccount(arena, account_name);
        try validateSafeArg(from_mailbox);
        try validateSafeArg(to_mailbox);
        const from_id = try self.resolveCollectionId(arena, account, from_mailbox);
        const to_id = try self.resolveCollectionId(arena, account, to_mailbox);
        const id_str = try std.fmt.allocPrint(arena, "{d}", .{id});
        return self.runHimalaya(arena, account, &.{ "-b", "pimdir", "message", "move", "-f", from_id, "-t", to_id, id_str });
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
        return self.runHimalaya(arena, account, &.{ "-b", "pimdir", "message", "delete", "-m", col_id, id_str });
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
        const result = try self.runHimalayaRaw(arena, account, &.{ "pimdir", "queue", "list" });
        const raw = result.stdout;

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
        return self.runProcessWithStdin(
            arena,
            argv,
            input,
            op_name,
            .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
            true,
        );
    }

    fn runProcessWithStdin(
        self: Store,
        arena: Allocator,
        argv: []const []const u8,
        input: []const u8,
        op_name: []const u8,
        timeout: Io.Timeout,
        log_errors: bool,
    ) ![]u8 {
        var child = try std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(self.io);

        if (child.stdin) |stdin_file| {
            errdefer {
                stdin_file.close(self.io);
                child.stdin = null;
            }
            try stdin_file.writeStreamingAll(self.io, input);
            stdin_file.close(self.io);
            child.stdin = null;
        }

        const output_limit: usize = 1024 * 1024;
        var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var multi_reader: Io.File.MultiReader = undefined;
        multi_reader.init(arena, self.io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer multi_reader.deinit();

        const stdout_reader = multi_reader.reader(0);
        const stderr_reader = multi_reader.reader(1);
        const deadline = timeout.toDeadline(self.io);

        while (multi_reader.fill(64, deadline)) |_| {
            if (stdout_reader.buffered().len > output_limit) return error.StreamTooLong;
            if (stderr_reader.buffered().len > output_limit) return error.StreamTooLong;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }

        try multi_reader.checkAnyError();

        const term = try child.wait(self.io);
        const stdout = try multi_reader.toOwnedSlice(0);
        const stderr = try multi_reader.toOwnedSlice(1);

        const exit_code: u8 = switch (term) {
            .exited => |c| c,
            else => 255,
        };
        if (exit_code != 0) {
            if (log_errors) {
                std.log.err("himalaya {s} failed (exit {d}): stderr={s} stdout={s}", .{ op_name, exit_code, stderr, stdout });
            }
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
        if (self.xdg_config_home.len > 0) {
            const xdg_path = try std.fmt.allocPrint(arena, "{s}/himalaya/config.toml", .{self.xdg_config_home});
            if (Io.Dir.cwd().readFileAlloc(self.io, xdg_path, arena, .limited(1024 * 1024))) |toml| {
                return parseFromFromToml(arena, toml, account) orelse StoreError.SendConfigMissing;
            } else |_| {}
        }
        if (home.len > 0) {
            const cfg_path = try std.fmt.allocPrint(arena, "{s}/.config/himalaya/config.toml", .{home});
            const toml = Io.Dir.cwd().readFileAlloc(self.io, cfg_path, arena, .limited(1024 * 1024)) catch {
                return StoreError.SendConfigMissing;
            };
            return parseFromFromToml(arena, toml, account) orelse StoreError.SendConfigMissing;
        }
        return StoreError.SendConfigMissing;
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
        const config = try self.configFile(arena, "himalaya");
        try self.validateStoreConfig(arena, config, account, "himalaya");
        const raw_msg = try buildRfc5322(arena, from, req);
        return self.runHimalayaWithStdin(
            arena,
            &.{ self.himalaya_bin, "--json", "-a", account, "-c", config, "pimdir", "message", "send" },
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
        const config = try self.configFile(arena, "himalaya");
        try self.validateStoreConfig(arena, config, account, "himalaya");
        const raw_msg = try buildRfc5322Draft(arena, from, req);
        return self.runHimalayaWithStdin(
            arena,
            &.{ self.himalaya_bin, "--json", "-a", account, "-c", config, "pimdir", "message", "add", "-m", drafts_col, "-f", "draft" },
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

    // Providing html_body produces a standards-compliant multipart/alternative message.
    const mp = try buildRfc5322(arena, "Alice <alice@gmail.com>", .{
        .to = "bob@example.com",
        .subject = "Fwd: Order",
        .body = "FYI\n----=_Cairn_Alt_001\n你好",
        .html_body = "<html><body><p>FYI</p><div><strong>Order #123 你好</strong></div></body></html>",
    });
    try std.testing.expect(mem.find(u8, mp, "Content-Type: multipart/alternative; boundary=\"----=_Cairn_Alt_1\"") != null);
    const parsed_mp = try mime.parseEmail(arena, mp);
    try std.testing.expectEqualStrings("FYI\r\n----=_Cairn_Alt_001\r\n你好", parsed_mp.text_body.?);
    try std.testing.expectEqualStrings("<html><body><p>FYI</p><div><strong>Order #123 你好</strong></div></body></html>", parsed_mp.html_body.?);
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

test "parseFromFromToml supports quoted section keys, inline comments, literal strings, and RFC 5322 display-name quoting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const toml =
        \\# global comment
        \\[accounts."me@example.com"] # primary personal
        \\email = "me@example.com" # login address
        \\display-name = "Doe, John" # comma requires RFC 5322 quoting
        \\
        \\[accounts.'work@example.com'] # literal single-quoted section
        \\email = 'work@example.com' # literal string
        \\"display-name" = "Alice \"Ali\" \\ Team (Ops) #1" # hash inside quotes kept
        \\
        \\[accounts.plain]
        \\email = "plain@example.com"
        \\display-name = "Alice Smith"
        \\
        \\[accounts.plain.backend] # subsection must not leak into accounts.plain
        \\email = "wrong@example.com"
        \\
        \\[accounts."hash#key"]
        \\email = "hash@example.com"
        \\display-name = 'Dr. Jane <Support>' # specials require quoting
    ;

    try std.testing.expectEqualStrings(
        "\"Doe, John\" <me@example.com>",
        parseFromFromToml(arena, toml, "me@example.com").?,
    );
    try std.testing.expectEqualStrings(
        "\"Alice \\\"Ali\\\" \\\\ Team (Ops) #1\" <work@example.com>",
        parseFromFromToml(arena, toml, "work@example.com").?,
    );
    try std.testing.expectEqualStrings(
        "Alice Smith <plain@example.com>",
        parseFromFromToml(arena, toml, "plain").?,
    );
    try std.testing.expectEqualStrings(
        "\"Dr. Jane <Support>\" <hash@example.com>",
        parseFromFromToml(arena, toml, "hash#key").?,
    );
    try std.testing.expect(parseFromFromToml(arena, toml, "plain.backend") == null);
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

test "runProcessWithStdin drains stdout and stderr concurrently with limits and timeout" {
    if (comptime @import("builtin").os.tag == .windows) return;

    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store: Store = .{
        .io = io,
        .store_root = "/nonexistent",
    };

    // Write >128 KiB to stderr before reading stdin and writing stdout; sequential reads would deadlock.
    const out = try store.runProcessWithStdin(
        arena,
        &.{ "/bin/sh", "-c", "head -c 131072 /dev/zero | tr '\\0' 'e' >&2; cat" },
        "hello-stdin",
        "test-concurrent",
        .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        true,
    );
    try std.testing.expectEqualStrings("hello-stdin", out);

    // Non-zero exit maps to HimalayaFailed.
    try std.testing.expectError(
        StoreError.HimalayaFailed,
        store.runProcessWithStdin(
            arena,
            &.{ "/bin/sh", "-c", "echo boom >&2; exit 2" },
            "",
            "test-fail",
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
            false,
        ),
    );

    // Exceeding 1 MiB limit returns StreamTooLong.
    try std.testing.expectError(
        error.StreamTooLong,
        store.runProcessWithStdin(
            arena,
            &.{ "/bin/sh", "-c", "head -c 1050000 /dev/zero | tr '\\0' 'a'" },
            "",
            "test-limit",
            .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
            true,
        ),
    );

    // Timeout triggers cleanly and kills the child without waiting for full sleep duration.
    try std.testing.expectError(
        error.Timeout,
        store.runProcessWithStdin(
            arena,
            &.{ "/bin/sh", "-c", "sleep 5" },
            "",
            "test-timeout",
            .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } },
            true,
        ),
    );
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
