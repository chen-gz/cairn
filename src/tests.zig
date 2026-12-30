const std = @import("std");
const Io = std.Io;
const http = std.http;
const mem = std.mem;
const Allocator = mem.Allocator;

const mime = @import("mime.zig");
const neverest = @import("neverest.zig");
const server = @import("server.zig");
const watcher = @import("watcher.zig");

const schema_sql =
    \\PRAGMA journal_mode=WAL;
    \\PRAGMA user_version=1;
    \\CREATE TABLE store_meta(id INTEGER PRIMARY KEY, store_id TEXT, incarnation INTEGER, format TEXT, format_version TEXT, version INTEGER, produce_version INTEGER, hash_algo TEXT);
    \\INSERT INTO store_meta VALUES(1, '0123456789abcdef0123456789abcdef', 1, 'pimdir', 'storage-v1', 1, 1, 'blake3');
    \\CREATE TABLE collections (id TEXT PRIMARY KEY, kind TEXT, account TEXT, name TEXT, role TEXT);
    \\CREATE TABLE sources(collection TEXT,source TEXT);
    \\CREATE TABLE capabilities(account TEXT,source TEXT,collection TEXT,capability TEXT,support TEXT,detail TEXT);
    \\CREATE TABLE performers(account TEXT,capability TEXT,source TEXT);
    \\CREATE TABLE objects (id INTEGER PRIMARY KEY, hash TEXT UNIQUE, size INTEGER, refcount INTEGER NOT NULL DEFAULT 0 CHECK(refcount>=0));
    \\CREATE TABLE items (id INTEGER PRIMARY KEY, collection TEXT, seq INTEGER, deleted INTEGER, marks INTEGER, keywords TEXT, object INTEGER, changed INTEGER, retained_by INTEGER, link_id TEXT, flags_known INTEGER DEFAULT 1);
    \\CREATE TABLE bindings (item INTEGER, handle TEXT, base_present INTEGER, base_marks INTEGER, base_flags_known INTEGER, base_keywords TEXT, collection TEXT, source TEXT, refusal TEXT, refused_at TEXT);
    \\CREATE TABLE summary (item INTEGER, uid TEXT, title TEXT, sender TEXT, sender_name TEXT, date TEXT, size INTEGER, attachment INTEGER);
    \\CREATE TABLE summary_value (item INTEGER, name TEXT, value TEXT);
    \\CREATE TABLE queue (id INTEGER PRIMARY KEY AUTOINCREMENT, collection TEXT, action TEXT, payload TEXT, target_collection TEXT, object INTEGER, error TEXT, created_at TEXT DEFAULT '2026-12-24T12:00:00.000Z', producer TEXT DEFAULT 'fixture', attempts INTEGER DEFAULT 0);
;

const SeedFixture = struct {
    tmp: std.testing.TmpDir,
    root_path: []u8,
    home_dir: []u8,
    xdg_dir: []u8,
    mock_neverest: []u8,
    cli_log: []u8,

    const hash_mime_edge = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa23";
    const hash_icloud_in = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb24";
    const hash_missing = "cccccccccccccccccccccccccccccccccccccccccccccccccc25";
    const hash_dup = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee27";

    fn init(io: Io, arena: Allocator) !SeedFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const db_path = try std.fmt.allocPrint(arena, "{s}/pimdir.db", .{root_path});

        try tmp.dir.createDirPath(io, "objects/aa");
        try tmp.dir.createDirPath(io, "objects/bb");
        try tmp.dir.createDirPath(io, "home/.config/himalaya");
        try tmp.dir.createDirPath(io, "xdg/himalaya");
        try tmp.dir.createDirPath(io, "xdg/neverest");
        try tmp.dir.createDirPath(io, "bin");

        // Blob 1: exercises empty multipart part, invalid UTF-8 with "=?", ISO-8859-1*en,
        // escaped quotes/backslashes in filename, and attached message/rfc822 alongside text body.
        const raw_mime_edge =
            "From: =?ISO-8859-1*en?Q?Alice_2=D7?= <alice@example.com>\r\n" ++
            "To: bob@example.com\r\n" ++
            "Subject: bad=?x\xFF =?ISO-8859-1*en?Q?2=D7_Check?=\r\n" ++
            "Date: Thu, 24 Dec 2026 12:00:00 +0000\r\n" ++
            "Message-ID: <edge@example.com>\r\n" ++
            "Content-Type: multipart/mixed; boundary=\"MIX\"\r\n" ++
            "\r\n" ++
            "--MIX\r\n" ++
            "Content-Type: text/plain; charset=utf-8\r\n" ++
            "\r\n" ++
            "Main text body\r\n" ++
            "--MIX\r\n" ++
            "Content-Type: application/pdf; name=\"ignored.pdf\"\r\n" ++
            "Content-Disposition: attachment; filename=\"a\\\"b\\\\c.pdf\"\r\n" ++
            "Content-Transfer-Encoding: base64\r\n" ++
            "\r\n" ++
            "SGVsbG8=\r\n" ++
            "--MIX\r\n" ++
            "Content-Type: message/rfc822\r\n" ++
            "\r\n" ++
            "From: inner@example.com\r\nSubject: Inner\r\n\r\nInner body\r\n" ++
            "--MIX\r\n" ++
            "--MIX--\r\n";

        try tmp.dir.writeFile(io, .{
            .sub_path = "objects/aa/" ++ hash_mime_edge,
            .data = raw_mime_edge,
        });

        const raw_icloud =
            "From: Carol <carol@icloud.example>\r\n" ++
            "To: me@icloud.example\r\n" ++
            "Subject: 100%_Match Report\r\n" ++
            "Date: Fri, 25 Dec 2026 09:00:00 +0000\r\n" ++
            "Message-ID: <icloud-1@example.com>\r\n" ++
            "Content-Type: text/html; charset=utf-8\r\n" ++
            "\r\n" ++
            "<p>Quarterly 100%_Match summary</p>\r\n";

        try tmp.dir.writeFile(io, .{
            .sub_path = "objects/bb/" ++ hash_icloud_in,
            .data = raw_icloud,
        });

        const raw_queued =
            "From: \"Doe, John\" <john@example.com>\r\n" ++
            "To: dest@example.com\r\n" ++
            "Subject: Queued Outbound\r\n" ++
            "Date: Fri, 25 Dec 2026 10:00:00 +0000\r\n" ++
            "Content-Type: text/plain; charset=utf-8\r\n" ++
            "\r\n" ++
            "Queued email body\r\n";

        const hash_queued = @import("himalaya").mail.hash(raw_queued);
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "objects/{s}", .{hash_queued[0..2]}));
        try tmp.dir.writeFile(io, .{
            .sub_path = try std.fmt.allocPrint(arena, "objects/{s}/{s}", .{ hash_queued[0..2], &hash_queued }),
            .data = raw_queued,
        });

        // Config files for readFromHeader / XDG precedence testing.
        try tmp.dir.writeFile(io, .{
            .sub_path = "home/.config/himalaya/config.toml",
            .data =
            \\[accounts.gmail]
            \\email = "home-gmail@example.com"
            \\display-name = "Home User"
            \\
            \\[accounts.icloud]
            \\email = "home-icloud@example.com"
            ,
        });
        try tmp.dir.writeFile(io, .{
            .sub_path = "xdg/himalaya/config.toml",
            .data = try std.fmt.allocPrint(arena,
                \\# XDG config overrides HOME
                \\[accounts."gmail"] # inline comment
                \\email = "xdg-gmail@example.com" # primary
                \\display-name = "Doe, John" # comma requires RFC 5322 quoting
                \\pimdir.root = "{s}"
                \\pimdir.account = "gmail"
                \\mailbox.alias.sent = "gmail:all"
                \\message.send.save-copy = false
                \\[accounts.icloud]
                \\email = "icloud@example.com"
                \\pimdir.root = "{s}"
                \\pimdir.account = "icloud"
                \\
                \\[accounts."me@example.com"]
                \\email = "me@example.com"
                \\display-name = "Me"
            , .{ root_path, root_path }),
        });
        try tmp.dir.writeFile(io, .{ .sub_path = "xdg/neverest/config.toml", .data = try std.fmt.allocPrint(arena, "[accounts.gmail]\nstore.root = \"{s}\"\n[accounts.icloud]\nstore.root = \"{s}\"\n", .{ root_path, root_path }) });

        // Mock only the remote-sync CLI. The native library stages real queue rows.
        const cli_log = try std.fmt.allocPrint(arena, "{s}/cli.log", .{root_path});
        const mock_neverest = try std.fmt.allocPrint(arena, "{s}/bin/neverest", .{root_path});

        const neverest_sh = try std.fmt.allocPrint(
            arena,
            \\#!/bin/sh
            \\printf 'NEVEREST %s\n' "$*" >> "{s}"
            \\printf '{{"synced":true}}'
            \\
        ,
            .{cli_log},
        );
        try writeExecutable(tmp.dir, io, "bin/neverest", neverest_sh);

        // Seed pimdir.db:
        // - gmail has non-/imap/ collection IDs ("gmail:in", "gmail:all", "gmail:drafts")
        // - icloud has standard /imap/ collection IDs ("icloud/imap/INBOX", "icloud/imap/Archive")
        // - seq=10 in gmail:in (unread in DB, marked \Seen by pending queue rows in ASC order)
        // - seq=10 also in gmail:all WITH \x01dup:10 binding (must be hidden!)
        // - seq=20 in gmail:in AND gmail:all WITHOUT \x01dup: (AmbiguousEmailId -> 409)
        // - seq=30 in gmail:in has pending 'move' in queue (must be hidden from counts and list)
        // - seq=40 in gmail:in has missing object file on disk (BodyNotHydrated -> 404)
        // - seq=101 in icloud/imap/INBOX is unread ("100%_Match Report")
        // - queue row 7 is a 'submit' with hash_queued on disk
        const seed_sql = try std.fmt.allocPrint(
            arena,
            \\{s}
            \\INSERT INTO collections (id, kind, account, name) VALUES
            \\  ('gmail:in', 'message/rfc822', 'gmail', 'INBOX'),
            \\  ('gmail:all', 'message/rfc822', 'gmail', '[Gmail]/All Mail'),
            \\  ('gmail:drafts', 'message/rfc822', 'gmail', 'Drafts'),
            \\  ('gmail:trash', 'message/rfc822', 'gmail', 'Trash'),
            \\  ('icloud/imap/INBOX', 'message/rfc822', 'icloud', 'INBOX'),
            \\  ('icloud/imap/Archive', 'message/rfc822', 'icloud', 'Archive');
            \\INSERT INTO objects (id, hash, size) VALUES
            \\  (1, '{s}', {d}),
            \\  (2, '{s}', {d}),
            \\  (3, '{s}', 50),
            \\  (4, '{s}', {d}),
            \\  (5, '{s}', 99);
            \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES
            \\  (1, 'gmail:in', 10, 0, 0, '', 1, 1),
            \\  (2, 'gmail:all', 10, 0, 0, '', 5, 1),
            \\  (3, 'gmail:in', 20, 0, 1, '', 1, 2),
            \\  (4, 'gmail:all', 20, 0, 1, '', 1, 2),
            \\  (5, 'gmail:in', 30, 0, 0, '', 1, 3),
            \\  (6, 'gmail:in', 40, 0, 1, '', 3, 4),
            \\  (7, 'icloud/imap/INBOX', 101, 0, 0, '', 2, 5);
            \\INSERT INTO bindings (item, handle, base_present, base_marks, base_flags_known, base_keywords) VALUES
            \\  (1, '10', 1, 0, 1, ''),
            \\  (2, char(1) || 'dup:10', 1, 0, 1, ''),
            \\  (3, '20', 1, 1, 1, ''),
            \\  (4, '20', 1, 1, 1, ''),
            \\  (5, '30', 1, 0, 1, ''),
            \\  (6, '40', 1, 1, 1, ''),
            \\  (7, '101', 1, 0, 1, '');
            \\INSERT INTO summary (item, uid, title, sender, sender_name, date, size, attachment) VALUES
            \\  (1, '<edge@example.com>', 'Edge MIME', 'alice@example.com', 'Alice', '2026-12-24T12:00:00Z', {d}, 1),
            \\  (3, '<ambig@example.com>', 'Ambiguous Copy', 'alice@example.com', 'Alice', '2026-12-24T11:00:00Z', 100, 0),
            \\  (4, '<ambig@example.com>', 'Ambiguous Copy', 'alice@example.com', 'Alice', '2026-12-24T11:00:00Z', 100, 0),
            \\  (5, '<moved@example.com>', 'Pending Move Hidden', 'bob@example.com', 'Bob', '2026-12-24T10:00:00Z', 100, 0),
            \\  (6, '<missing@example.com>', 'Missing Blob', 'bob@example.com', 'Bob', '2026-12-24T09:00:00Z', 50, 0),
            \\  (7, '<icloud-1@example.com>', '100%_Match Report', 'carol@icloud.example', 'Carol', '2026-12-25T09:00:00Z', {d}, 0);
            \\INSERT INTO summary_value (item, name, value) VALUES
            \\  (7, 'recipient', 'vip-team@example.com');
            \\INSERT INTO queue (id, collection, action, payload, target_collection, object, error) VALUES
            \\  (1, 'gmail:in', 'set-flags', '{{"seq":10,"base":[],"flags":[]}}', NULL, NULL, NULL),
            \\  (2, 'gmail:in', 'set-flags', '{{"seq":10,"base":[],"flags":["\\Seen","\\Flagged"]}}', NULL, NULL, NULL),
            \\  (3, 'gmail:in', 'move', '{{"seq":30}}', 'gmail:all', NULL, NULL),
            \\  (7, 'gmail:all', 'submit', '{{"v":1,"source":"gmail/imap","from":"sender@example.com","rcpts":["dest@example.com"],"subject":"Queued Outbound"}}', NULL, 4, NULL);
            \\UPDATE objects SET refcount=1 WHERE id=4;
            \\UPDATE collections SET role='inbox' WHERE name='INBOX';
            \\UPDATE collections SET role='drafts' WHERE name='Drafts';
            \\UPDATE collections SET role='trash' WHERE name='Trash';
            \\INSERT INTO sources SELECT id,account||'/imap' FROM collections;
            \\UPDATE bindings SET collection=(SELECT collection FROM items WHERE items.id=bindings.item), source=(SELECT c.account||'/imap' FROM items i JOIN collections c ON c.id=i.collection WHERE i.id=bindings.item);
        ,
            .{
                schema_sql,
                hash_mime_edge,
                raw_mime_edge.len,
                hash_icloud_in,
                raw_icloud.len,
                hash_missing,
                &hash_queued,
                raw_queued.len,
                hash_dup,
                raw_mime_edge.len,
                raw_icloud.len,
            },
        );

        try tmp.dir.setFilePermissions(io, ".", .fromMode(0o700), .{});
        const db_file = try tmp.dir.createFile(io, "pimdir.db", .{ .permissions = .fromMode(0o600) });
        db_file.close(io);
        try neverest.sqlite.seedTestDatabase(arena, db_path, seed_sql);

        return .{
            .tmp = tmp,
            .root_path = root_path,
            .home_dir = try std.fmt.allocPrint(arena, "{s}/home", .{root_path}),
            .xdg_dir = try std.fmt.allocPrint(arena, "{s}/xdg", .{root_path}),
            .mock_neverest = mock_neverest,
            .cli_log = cli_log,
        };
    }

    fn deinit(self: *SeedFixture) void {
        self.tmp.cleanup();
    }

    fn store(self: SeedFixture, io: Io, write_mutex: *Io.Mutex, xdg: []const u8) neverest.Store {
        return .{
            .io = io,
            .store_root = self.root_path,
            .default_account = "gmail",
            .xdg_config_home = xdg,
            .home_dir = self.home_dir,
            .neverest_bin = self.mock_neverest,
            .write_mutex = write_mutex,
        };
    }
};

fn queuedBody(arena: Allocator, store: neverest.Store, row: u64) ![]const u8 {
    const sql = try std.fmt.allocPrint(arena, "SELECT o.hash AS hash FROM queue q JOIN objects o ON o.id=q.object WHERE q.id={d}", .{row});
    const rows = try std.json.parseFromSliceLeaky([]struct { hash: []const u8 }, arena, try store.queryJson(arena, sql), .{});
    if (rows.len != 1) return error.MissingQueueObject;
    return Io.Dir.cwd().readFileAlloc(store.io, try store.objectPath(arena, rows[0].hash), arena, .limited(64 * 1024));
}

fn writeExecutable(dir: Io.Dir, io: Io, sub_path: []const u8, data: []const u8) !void {
    const f = try dir.createFile(io, sub_path, .{ .permissions = .executable_file });
    defer f.close(io);
    try f.writeStreamingAll(io, data);
    try f.setPermissions(io, .executable_file);
}

test "Gmail read state stages the matching INBOX and All Mail copies by message identity" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try SeedFixture.init(io, arena);
    defer fx.deinit();
    const db_path = try std.fs.path.join(arena, &.{ fx.root_path, "pimdir.db" });
    try neverest.sqlite.seedTestDatabase(arena, db_path, "UPDATE items SET link_id = 'same-message' WHERE id IN (3, 4);" ++
        "UPDATE items SET seq = 99 WHERE id = 4;" ++
        "UPDATE items SET link_id = 'same-message', object = 1 WHERE id IN (2, 7);");
    var mutex: Io.Mutex = .init;
    const store = fx.store(io, &mutex, fx.xdg_dir);

    const unread_result = try store.updateFlags(arena, "gmail", "INBOX", 20, &.{}, &.{ "\\Seen", "\\Flagged" });
    try std.testing.expect(mem.find(u8, unread_result, "\"mirrored\":true") != null);
    const unread_rows = try store.queryJson(arena, "SELECT collection,json_extract(payload,'$.seq') AS seq,json_extract(payload,'$.flags') AS flags FROM queue WHERE id>7 ORDER BY id");
    try std.testing.expectEqualStrings("[{\"collection\":\"gmail:in\",\"seq\":20,\"flags\":\"[]\"},{\"collection\":\"gmail:all\",\"seq\":99,\"flags\":\"[]\"}]", unread_rows);

    // Simulate the owner applying these rows, then mark the All Mail copy read.
    try neverest.sqlite.seedTestDatabase(arena, db_path, "DELETE FROM queue WHERE id>7; UPDATE items SET marks=0 WHERE id IN (3,4);");
    const read_result = try store.updateFlags(arena, "gmail", "[Gmail]/All Mail", 99, &.{"\\Seen"}, &.{});
    try std.testing.expect(mem.find(u8, read_result, "\"mirrored\":true") != null);
    const read_rows = try store.queryJson(arena, "SELECT collection,json_extract(payload,'$.seq') AS seq FROM queue WHERE id>7 ORDER BY id");
    try std.testing.expectEqualStrings("[{\"collection\":\"gmail:all\",\"seq\":99},{\"collection\":\"gmail:in\",\"seq\":20}]", read_rows);

    // An already marked peer needs no duplicate queue action.
    try neverest.sqlite.seedTestDatabase(arena, db_path, "DELETE FROM queue WHERE id>7; UPDATE items SET marks=1 WHERE id IN (3,4);");
    const before = try store.queryJson(arena, "SELECT * FROM queue ORDER BY id");
    const no_duplicate = try store.updateFlags(arena, "gmail", "INBOX", 20, &.{"\\Seen"}, &.{});
    try std.testing.expect(mem.find(u8, no_duplicate, "\"mirrored\":false") != null);
    try std.testing.expectEqualStrings(before, try store.queryJson(arena, "SELECT * FROM queue ORDER BY id"));

    // A pending unread action takes precedence over the peer's stored marks.
    try neverest.sqlite.seedTestDatabase(arena, db_path, "INSERT INTO queue (collection,action,payload) VALUES ('gmail:all','set-flags','{\"v\":1,\"seq\":99,\"flags\":[]}');");
    const pending_unread = try store.updateFlags(arena, "gmail", "INBOX", 20, &.{"\\Seen"}, &.{});
    try std.testing.expect(mem.find(u8, pending_unread, "\"mirrored\":true") != null);
}

test "background pull selects the localized Outlook inbox without applying the shared queue" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try SeedFixture.init(io, arena);
    defer fx.deinit();

    const db_path = try std.fs.path.join(arena, &.{ fx.root_path, "pimdir.db" });
    try neverest.sqlite.seedTestDatabase(arena, db_path,
        \\INSERT INTO collections (id, kind, account, name, role) VALUES
        \\  ('outlook/msgraph-mail/收件箱', 'message/rfc822', 'outlook', '收件箱', 'inbox'),
        \\  ('outlook/msgraph-calendar/Calendar', 'text/calendar', 'outlook', 'Calendar', 'default');
        \\INSERT INTO items (id, collection, seq, deleted, marks, keywords, object, changed) VALUES
        \\  (18, 'outlook/msgraph-mail/收件箱', 1, 0, 0, '', 4, 1);
        \\INSERT INTO bindings (item, handle, base_present, base_marks, base_flags_known, base_keywords) VALUES
        \\  (18, 'AAMk', 1, 0, 1, '');
        \\INSERT INTO summary (item, uid, title, sender, sender_name, date, size, attachment) VALUES
        \\  (18, '<outlook@test>', 'New Outlook message', 'sender@test', 'Sender', '2026-12-28T00:00:00Z', 128, 0);
        \\INSERT INTO queue (id, collection, action, payload, error) VALUES
        \\  (18, 'outlook/msgraph-mail/收件箱', 'set-flags', '{"seq":1,"flags":["\\Seen"]}', 'parked');
    );
    try fx.tmp.dir.writeFile(io, .{
        .sub_path = "xdg/neverest/cairn.toml",
        .data = try std.fmt.allocPrint(arena, "[accounts.outlook]\nstore.root = \"{s}\"\n", .{fx.root_path}),
    });
    try fx.tmp.dir.writeFile(io, .{
        .sub_path = "xdg/himalaya/cairn.toml",
        // A declaration may have been generated before the provider's
        // localized collection names were discovered.
        .data = "[accounts.outlook]\nmailbox.alias.inbox = \"outlook/msgraph-mail/Inbox\"\n",
    });

    var write_mutex: Io.Mutex = .init;
    var running: std.atomic.Value(bool) = .init(true);
    var store = fx.store(io, &write_mutex, fx.xdg_dir);
    store.sync_running = &running;
    const before = try store.queryJson(arena, "SELECT * FROM queue ORDER BY id");
    try std.testing.expectError(neverest.StoreError.SyncInProgress, store.sync(arena, "outlook", .pull_only));
    running.store(false, .release);
    const result = try store.sync(arena, "outlook", .pull_only);
    try std.testing.expect(mem.find(u8, result, "\"ok\":true") != null);
    try std.testing.expect(!running.load(.acquire));
    try std.testing.expectEqualStrings(before, try store.queryJson(arena, "SELECT * FROM queue ORDER BY id"));
    const mailboxes = try store.listMailboxes(arena, "outlook");
    try std.testing.expectEqualStrings("inbox", mailboxes.mailboxes[0].role.?);
    const inboxes = try store.listEmails(arena, null, "INBOX", 50, 0, null, .inboxes);
    for (inboxes.emails) |email| {
        if (mem.eql(u8, email.account, "outlook")) {
            try std.testing.expectEqualStrings("收件箱", email.mailbox);
            try std.testing.expectEqualStrings("New Outlook message", email.subject);
            break;
        }
    } else return error.OutlookInboxMessageMissing;

    const log = try fx.tmp.dir.readFileAlloc(io, "cli.log", arena, .limited(64 * 1024));
    try std.testing.expect(mem.find(u8, log, "NEVEREST --json -a outlook sync --pull-only --source msgraph-mail --include-collection 收件箱 --download-order newest") != null);
    try std.testing.expect(mem.find(u8, log, "--queue-only") == null);
    try std.testing.expect(mem.find(u8, log, "--intents-only") == null);
}

test "integration: Store + MIME + NeverestBackend + server.dispatch over SQLite pimdir.db" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try SeedFixture.init(io, arena);
    defer fx.deinit();

    var db_pool = neverest.sqlite.Pool.init(std.testing.allocator);
    defer db_pool.deinit();
    var write_mutex: Io.Mutex = .init;
    var nv_store = fx.store(io, &write_mutex, fx.xdg_dir);
    nv_store.db_pool = &db_pool;
    var nv: server.NeverestBackend = .{
        .home_dir = fx.home_dir,
        .store = nv_store,
    };
    const backend = nv.backend();
    const auth: server.RequestHeaders = .{
        .authorization = "Bearer tok",
        .content_type = "application/json",
    };

    // 1. Accounts & Mailboxes:
    // - gmail has items 10, 20, 40 visible in gmail:in (30 hidden by pending move), item 20 in gmail:all (10 dup hidden) => total 4, unread 0 (10 is marked \Seen by pending queue row 2)
    // - icloud has item 101 unread => total 1, unread 1
    const acc_resp = try server.dispatch(arena, .GET, "/accounts", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, acc_resp.status);
    const acc_parsed = try std.json.parseFromSliceLeaky(struct { accounts: []neverest.AccountInfo }, arena, acc_resp.body, .{});
    try std.testing.expectEqual(@as(usize, 2), acc_parsed.accounts.len);
    try std.testing.expectEqualStrings("gmail", acc_parsed.accounts[0].name);
    try std.testing.expectEqual(@as(usize, 4), acc_parsed.accounts[0].total);
    try std.testing.expectEqual(@as(usize, 0), acc_parsed.accounts[0].unread);
    try std.testing.expectEqualStrings("icloud", acc_parsed.accounts[1].name);
    try std.testing.expectEqual(@as(usize, 1), acc_parsed.accounts[1].total);
    try std.testing.expectEqual(@as(usize, 1), acc_parsed.accounts[1].unread);

    const mb_resp = try server.dispatch(arena, .GET, "/accounts/gmail/mailboxes", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, mb_resp.status);
    const mb_parsed = try std.json.parseFromSliceLeaky(server.MailboxesResult, arena, mb_resp.body, .{});
    var gmail_inbox: ?neverest.MailboxInfo = null;
    for (mb_parsed.mailboxes) |mb| {
        if (mem.eql(u8, mb.name, "INBOX")) gmail_inbox = mb;
    }
    try std.testing.expect(gmail_inbox != null);
    try std.testing.expectEqual(@as(usize, 3), gmail_inbox.?.total);
    try std.testing.expectEqual(@as(usize, 0), gmail_inbox.?.unread);

    // 2. listEmails across scopes:
    // - scope=inboxes merges gmail:in (id=10,20,40; unread=0 because pending set-flags on non-/imap/ collection) + icloud/imap/INBOX (id=101; unread=1)
    const inboxes_resp = try server.dispatch(arena, .GET, "/emails?scope=inboxes&limit=20", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, inboxes_resp.status);
    const inboxes_res = try std.json.parseFromSliceLeaky(neverest.ListResult, arena, inboxes_resp.body, .{});
    try std.testing.expectEqual(@as(usize, 4), inboxes_res.total);
    try std.testing.expectEqual(@as(usize, 1), inboxes_res.unread);
    try std.testing.expectEqual(@as(u64, 101), inboxes_res.emails[0].id);

    // - scope=all with search `q` matching summary_value and escaping LIKE wildcards (`100%_`)
    const q_val_resp = try server.dispatch(arena, .GET, "/emails?q=vip-team&scope=all", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, q_val_resp.status);
    const q_val_res = try std.json.parseFromSliceLeaky(neverest.ListResult, arena, q_val_resp.body, .{});
    try std.testing.expectEqual(@as(usize, 1), q_val_res.total);
    try std.testing.expectEqual(@as(u64, 101), q_val_res.emails[0].id);

    const q_like_resp = try server.dispatch(arena, .GET, "/emails?q=100%25_&scope=account&account=icloud", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, q_like_resp.status);
    const q_like_res = try std.json.parseFromSliceLeaky(neverest.ListResult, arena, q_like_resp.body, .{});
    try std.testing.expectEqual(@as(usize, 1), q_like_res.total);

    // A pending Seen flag outside the page must still affect every search count.
    for ([_]usize{ 0, 1, 20 }) |offset| {
        const page = try nv_store.listEmails(arena, null, "INBOX", 1, offset, "alice", .all);
        try std.testing.expectEqual(@as(usize, 3), page.total);
        try std.testing.expectEqual(@as(usize, 0), page.unread);
    }

    // - pending move hides seq=30 in scope=mailbox
    const mb_emails = try server.dispatch(arena, .GET, "/emails?account=gmail&mailbox=INBOX&scope=mailbox", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, mb_emails.status);
    try std.testing.expect(mem.find(u8, mb_emails.body, "Pending Move Hidden") == null);

    // 3. getEmail integration:
    // - id=10 is only in gmail:in (gmail:all copy is \x01dup:10) -> succeeds with full MIME parse & pending flags!
    const get10 = try server.dispatch(arena, .GET, "/accounts/gmail/emails/10", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, get10.status);
    const email10 = try std.json.parseFromSliceLeaky(neverest.EmailResponse, arena, get10.body, .{});
    try std.testing.expectEqualStrings("Alice 2× <alice@example.com>", email10.from);
    try std.testing.expectEqualStrings("bad=?x\xEF\xBF\xBD 2× Check", email10.subject);
    try std.testing.expectEqualStrings("Main text body", email10.text_body.?);
    try std.testing.expectEqual(@as(usize, 2), email10.attachments.len);
    try std.testing.expectEqualStrings("a\"b\\c.pdf", email10.attachments[0].filename);
    try std.testing.expectEqualStrings("message/rfc822", email10.attachments[1].content_type);
    try std.testing.expect(neverest.hasSeenFlag(email10.flags));
    try std.testing.expect(neverest.containsFlagExact(email10.flags, "\\Flagged"));

    // - id=20 spans two non-dup collections -> 409 Conflict unless ?mailbox= is supplied
    const ambig = try server.dispatch(arena, .GET, "/accounts/gmail/emails/20", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.conflict, ambig.status);
    const disambig = try server.dispatch(arena, .GET, "/accounts/gmail/emails/20?mailbox=%5BGmail%5D%2FAll%20Mail", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, disambig.status);

    // - id=40 has missing object file on disk -> BodyNotHydrated -> 404
    const missing_blob = try server.dispatch(arena, .GET, "/accounts/gmail/emails/40", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.not_found, missing_blob.status);
    try std.testing.expect(mem.find(u8, missing_blob.body, "not hydrated") != null);

    // - unknown account -> 404, NUL byte in query -> InvalidSqlInput -> 400
    const bad_acc = try server.dispatch(arena, .GET, "/accounts/unknown/mailboxes", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.not_found, bad_acc.status);
    const nul_query = try server.dispatch(arena, .GET, "/emails?q=abc%00def&scope=all", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.bad_request, nul_query.status);
    try std.testing.expectError(neverest.StoreError.InvalidObjectHash, nv.store.objectPath(arena, "../bad"));

    // 4. Actual native queue writes and XDG From header precedence:
    const q_list = try server.dispatch(arena, .GET, "/accounts/gmail/queue", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, q_list.status);
    try std.testing.expect(mem.find(u8, q_list.body, "+\\\\Seen +\\\\Flagged") != null);

    const q_item = try server.dispatch(arena, .GET, "/accounts/gmail/queue/7", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, q_item.status);
    try std.testing.expect(mem.find(u8, q_item.body, "\"subject\":\"Queued Outbound\"") != null);

    // Send uses XDG config ("Doe, John" <xdg-gmail@example.com>) over $HOME
    const send_ok = try server.dispatch(arena, .POST, "/accounts/gmail/send", "{\"to\":\"dest@example.com\",\"subject\":\"Hi\",\"body\":\"Hello\"}", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, send_ok.status);
    const sent_row = try std.json.parseFromSliceLeaky(struct { row: u64, handle: []const u8 }, arena, send_ok.body, .{ .ignore_unknown_fields = true });
    const sent_eml = try queuedBody(arena, nv_store, sent_row.row);
    const preview = (try nv_store.getQueueEmail(arena, "gmail", sent_row.handle)).?;
    try std.testing.expectEqualStrings("Hi", preview.subject);
    try std.testing.expectError(error.StoreReset, nv_store.getQueueEmail(arena, "gmail", try std.fmt.allocPrint(arena, "0123456789abcdef0123456789abcdef.2.{d}", .{sent_row.row})));
    try std.testing.expect(mem.find(u8, sent_eml, "From: \"Doe, John\" <xdg-gmail@example.com>\r\n") != null);

    // Draft resolves Drafts collection ID ("gmail:drafts") and omits To
    const draft_ok = try server.dispatch(arena, .POST, "/accounts/gmail/drafts", "{\"subject\":\"WIP\",\"body\":\"Draft\"}", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, draft_ok.status);
    const draft_row = try std.json.parseFromSliceLeaky(struct { row: u64 }, arena, draft_ok.body, .{ .ignore_unknown_fields = true });
    const draft_eml = try queuedBody(arena, nv_store, draft_row.row);
    try std.testing.expect(mem.find(u8, draft_eml, "To:") == null);

    // Native flags, move, delete and cancel; remote sync remains mocked.
    try std.testing.expectEqual(http.Status.ok, (try server.dispatch(arena, .POST, "/accounts/gmail/emails/10/flags", "{\"mailbox\":\"INBOX\",\"add\":[\"\\\\Seen\"]}", auth, "tok", backend)).status);
    try std.testing.expectEqual(http.Status.ok, (try server.dispatch(arena, .POST, "/accounts/gmail/emails/10/move", "{\"from\":\"INBOX\",\"to\":\"[Gmail]/All Mail\"}", auth, "tok", backend)).status);
    try std.testing.expectEqual(http.Status.ok, (try server.dispatch(arena, .DELETE, "/accounts/gmail/emails/40?mailbox=INBOX", "", auth, "tok", backend)).status);
    try std.testing.expectEqual(http.Status.ok, (try server.dispatch(arena, .DELETE, "/accounts/gmail/queue/1", "", auth, "tok", backend)).status);
    try std.testing.expectEqual(http.Status.ok, (try server.dispatch(arena, .POST, "/accounts/gmail/sync?queue_only=1", "", auth, "tok", backend)).status);

    var already_running: std.atomic.Value(bool) = .init(true);
    nv.store.sync_running = &already_running;
    const duplicate_sync = try server.dispatch(arena, .POST, "/accounts/gmail/sync", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.conflict, duplicate_sync.status);
    try std.testing.expect(already_running.load(.acquire));
    already_running.store(false, .release);
    const intent_result = try server.dispatch(arena, .POST, "/accounts/gmail/sync?intents_only=1", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, intent_result.status);
    const parsed_sync = try std.json.parseFromSliceLeaky(std.json.Value, arena, intent_result.body, .{});
    try std.testing.expect(parsed_sync.object.get("ok").?.bool);
    try std.testing.expect(!already_running.load(.acquire));
    const auto_merge = try server.dispatch(arena, .POST, "/accounts/gmail/sync", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.ok, auto_merge.status);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "xdg/neverest/config.toml", .data = "[accounts.gmail]\nstore.root = \"/nonexistent/mismatched\"\n" });
    const wrong_store = try server.dispatch(arena, .POST, "/accounts/gmail/sync", "", auth, "tok", backend);
    try std.testing.expectEqual(http.Status.conflict, wrong_store.status);
    const cli_log = try fx.tmp.dir.readFileAlloc(io, "cli.log", arena, .limited(64 * 1024));
    try std.testing.expect(mem.find(u8, cli_log, "NEVEREST --json -a gmail sync --queue-only") != null);
    try std.testing.expect(mem.find(u8, cli_log, "sync --intents-only") != null);
    try std.testing.expect(mem.find(u8, cli_log, "NEVEREST --json -a gmail sync -c ") != null);
    try std.testing.expect(mem.find(u8, cli_log, "conflict resolve") == null);
    try std.testing.expect(mem.find(u8, cli_log, "--prefer-local") == null);
    try std.testing.expect(mem.find(u8, cli_log, "--prefer-remote") == null);
    const staged = try nv_store.queryJson(arena, "SELECT collection,action,target_collection FROM queue WHERE id>7 ORDER BY id");
    try std.testing.expect(mem.find(u8, staged, "\"collection\":\"gmail:drafts\",\"action\":\"add\"") != null);
    try std.testing.expect(mem.find(u8, staged, "\"action\":\"move\",\"target_collection\":\"gmail:all\"") != null);
    try std.testing.expect(mem.find(u8, staged, "\"action\":\"move\",\"target_collection\":\"gmail:trash\"") != null);
    try std.testing.expect(mem.find(u8, cli_log, "HIMALAYA") == null);

    // Missing config (both xdg_config_home and home_dir empty) -> SendConfigMissing -> HTTP 422
    var no_cfg_nv: server.NeverestBackend = .{
        .home_dir = "",
        .store = fx.store(io, &write_mutex, ""),
    };
    const send_422 = try server.dispatch(arena, .POST, "/accounts/gmail/send", "{\"to\":\"dest@example.com\",\"subject\":\"Hi\",\"body\":\"Hello\"}", auth, "tok", no_cfg_nv.backend());
    try std.testing.expectEqual(http.Status.unprocessable_entity, send_422.status);
    try std.testing.expect(mem.find(u8, send_422.body, "config.toml") != null);
}

fn spawnAndServe(
    io: Io,
    listener: *Io.net.Server,
    allowed_hosts: []const u8,
    api_token: ?[]const u8,
    backend: server.Backend,
    active_conns: *std.atomic.Value(usize),
    active_sse: *std.atomic.Value(usize),
    event_hub: *watcher.EventHub,
) !std.Thread {
    const server_stream = try listener.accept(io);
    _ = active_conns.fetchAdd(1, .monotonic);
    return std.Thread.spawn(.{}, server.serveConnection, .{
        std.testing.allocator, io, server_stream, "127.0.0.1", allowed_hosts, api_token, backend, active_conns, active_sse, event_hub,
    });
}

test "integration: live TCP HTTP round-trips via server.serveConnection over SQLite fixture" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try SeedFixture.init(io, arena);
    defer fx.deinit();

    var db_pool = neverest.sqlite.Pool.init(std.testing.allocator);
    defer db_pool.deinit();
    var write_mutex: Io.Mutex = .init;
    var nv_store = fx.store(io, &write_mutex, fx.xdg_dir);
    nv_store.db_pool = &db_pool;
    var nv: server.NeverestBackend = .{
        .home_dir = fx.home_dir,
        .store = nv_store,
    };
    const backend = nv.backend();

    const listen_addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const addr = listener.socket.address;

    var active_conns: std.atomic.Value(usize) = .init(0);
    var active_sse: std.atomic.Value(usize) = .init(0);
    var event_hub: watcher.EventHub = .{};

    const Case = struct {
        allowed_hosts: []const u8 = "",
        raw: []const u8,
        expected_status: []const u8,
        expected_substr: []const u8,
        expect_no_store: bool,
    };

    const cases = [_]Case{
        .{
            .allowed_hosts = "mail.example.com",
            .raw = "GET / HTTP/1.1\r\nHost: mail.example.com\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "<title>Cairn</title>",
            .expect_no_store = false,
        },
        .{
            .allowed_hosts = "mail.example.com",
            .raw = "GET /accounts HTTP/1.1\r\nHost: mail.example.com\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 401 Unauthorized\r\n",
            .expected_substr = "\"unauthorized\"",
            .expect_no_store = true,
        },
        .{
            .allowed_hosts = "mail.example.com",
            .raw = "GET /accounts HTTP/1.1\r\nHost: mail.example.com\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "\"name\":\"icloud\"",
            .expect_no_store = true,
        },
        .{
            .allowed_hosts = "mail.example.com",
            .raw = "HEAD /events?token=secret-tok HTTP/1.1\r\nHost: mail.example.com\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "content-type: text/event-stream; charset=utf-8",
            .expect_no_store = false,
        },
        .{
            .allowed_hosts = "mail.example.com",
            .raw = "POST /accounts/gmail/sync?queue_only=1 HTTP/1.1\r\nHost: mail.example.com:443\r\nOrigin: https://mail.example.com\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "\"ok\":true",
            .expect_no_store = true,
        },
        .{
            .allowed_hosts = "mail.example.com",
            .raw = "POST /accounts/gmail/sync HTTP/1.1\r\nHost: mail.example.com\r\nOrigin: https://evil.example\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 403 Forbidden\r\n",
            .expected_substr = "cross-origin request blocked",
            .expect_no_store = true,
        },
        .{
            .allowed_hosts = "mail.example.com",
            .raw = "GET /health HTTP/1.1\r\nHost: mail.example.com.evil.example\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 403 Forbidden\r\n",
            .expected_substr = "invalid Host header",
            .expect_no_store = false,
        },
        .{
            .raw = "GET /accounts HTTP/1.1\r\nHost: evil.example:3579\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 403 Forbidden\r\n",
            .expected_substr = "invalid Host header",
            .expect_no_store = false,
        },
        .{
            .raw = "GET /events?token=secret-tok HTTP/1.1\r\nHost: evil.example:3579\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 403 Forbidden\r\n",
            .expected_substr = "invalid Host header",
            .expect_no_store = false,
        },

        .{
            .raw = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "<title>Cairn</title>",
            .expect_no_store = false,
        },
        .{
            .raw = "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "{\"status\":\"ok\",\"service\":\"cairn\",\"protocol\":2}",
            .expect_no_store = true,
        },
        .{
            .raw = "HEAD /events?token=secret-tok HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "content-type: text/event-stream; charset=utf-8\r\n",
            .expect_no_store = false,
        },
        .{
            .raw = "GET /accounts HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 401 Unauthorized\r\n",
            .expected_substr = "\"unauthorized\"",
            .expect_no_store = true,
        },
        .{
            .raw = "GET /accounts HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "\"name\":\"icloud\"",
            .expect_no_store = true,
        },
        .{
            .raw = "GET /emails?scope=inboxes HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "\"subject\":\"100%_Match Report\"",
            .expect_no_store = true,
        },
        .{
            .raw = "GET /emails/10?account=gmail HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 200 OK\r\n",
            .expected_substr = "\"Main text body\"",
            .expect_no_store = true,
        },
        .{
            .raw = "POST /accounts/gmail/sync HTTP/1.1\r\nHost: 127.0.0.1:3579\r\nAuthorization: Bearer secret-tok\r\nOrigin: http://evil.com?127.0.0.1:3579\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 403 Forbidden\r\n",
            .expected_substr = "cross-origin request blocked",
            .expect_no_store = true,
        },
        .{
            .raw = "POST /accounts/gmail/sync HTTP/1.1\r\nHost: 127.0.0.1:3579\r\nAuthorization: Bearer secret-tok\r\nOrigin: http://evil.com#127.0.0.1:3579\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 403 Forbidden\r\n",
            .expected_substr = "cross-origin request blocked",
            .expect_no_store = true,
        },
        .{
            .raw = "POST /accounts/gmail/sync HTTP/1.1\r\nHost: 127.0.0.1:3579\r\nAuthorization: Bearer secret-tok\r\nOrigin: http://evil@127.0.0.1:3579\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 403 Forbidden\r\n",
            .expected_substr = "cross-origin request blocked",
            .expect_no_store = true,
        },
        .{
            .raw = "POST /accounts/gmail/send HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret-tok\r\nContent-Type: application/json\r\nContent-Length: 1048577\r\nConnection: close\r\n\r\n",
            .expected_status = "HTTP/1.1 413 Payload Too Large\r\n",
            .expected_substr = "request body too large",
            .expect_no_store = true,
        },
    };

    for (cases, 0..) |c, idx| {
        var client = try addr.connect(io, .{ .mode = .stream });
        const th = try spawnAndServe(io, &listener, c.allowed_hosts, "secret-tok", backend, &active_conns, &active_sse, &event_hub);
        defer th.join();

        var wbuf: [4096]u8 = undefined;
        var cw = client.writer(io, &wbuf);
        try cw.interface.writeAll(c.raw);
        try cw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var cr = client.reader(io, &rbuf);
        const resp = try cr.interface.allocRemaining(arena, .limited(512 * 1024));
        client.close(io);

        try std.testing.expect(mem.startsWith(u8, resp, c.expected_status));
        try std.testing.expect(mem.find(u8, resp, "x-content-type-options: nosniff\r\n") != null);
        if (c.expect_no_store) {
            try std.testing.expect(mem.find(u8, resp, "cache-control: no-store\r\n") != null);
        }
        if (mem.find(u8, resp, c.expected_substr) == null) {
            std.debug.print("case {d} missing '{s}' in:\n{s}\n", .{ idx, c.expected_substr, resp[0..@min(resp.len, 512)] });
            return error.TestUnexpectedResult;
        }
    }

    // Keep-alive pipelined/sequential requests over a single TCP stream
    {
        var client = try addr.connect(io, .{ .mode = .stream });
        const th = try spawnAndServe(io, &listener, "", "secret-tok", backend, &active_conns, &active_sse, &event_hub);
        defer th.join();

        var wbuf: [4096]u8 = undefined;
        var cw = client.writer(io, &wbuf);
        try cw.interface.writeAll(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n" ++
                "GET /emails/101?account=icloud HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret-tok\r\nConnection: close\r\n\r\n",
        );
        try cw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var cr = client.reader(io, &rbuf);
        const resp = try cr.interface.allocRemaining(arena, .limited(64 * 1024));
        client.close(io);

        try std.testing.expect(mem.find(u8, resp, "{\"status\":\"ok\",\"service\":\"cairn\",\"protocol\":2}") != null);
        try std.testing.expect(mem.find(u8, resp, "Quarterly 100%_Match summary") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), active_conns.load(.monotonic));
}

test "integration: EventHub waitForChange timeout expiry and cross-thread wake-up" {
    const io = std.testing.io;
    var hub: watcher.EventHub = .{};
    const v0 = hub.current(io);

    // Timeout expiry returns unchanged version without blocking indefinitely.
    const timed_out_v = hub.waitForChange(io, v0, 0);
    try std.testing.expectEqual(v0, timed_out_v);

    const Notifier = struct {
        fn run(h: *watcher.EventHub, io_ctx: Io) void {
            io_ctx.sleep(.fromMilliseconds(20), .awake) catch {};
            h.notify(io_ctx);
        }
    };
    const th = try std.Thread.spawn(.{}, Notifier.run, .{ &hub, io });
    defer th.join();

    const v1 = hub.waitForChange(io, v0, 5);
    try std.testing.expectEqual(v0 + 1, v1);
}

test "integration: embedded web assets CSP, comment-safe injectCsp, and JS syntax invariants" {
    const script_src = server.web_assets.app_js;
    try std.testing.expect(mem.find(u8, server.web_assets.index_html, "/assets/styles.css") != null);
    try std.testing.expect(mem.find(u8, server.web_assets.index_html, "/assets/mobile.css") != null);
    try std.testing.expect(mem.find(u8, server.web_assets.index_html, "/assets/app.js") != null);
    try std.testing.expect(mem.find(u8, script_src, "form-action 'none'; base-uri 'none';") != null);
    try std.testing.expect(mem.find(u8, script_src, "<!--") != null);
    try std.testing.expect(mem.find(u8, script_src, "doctypeEnd") != null);
    try std.testing.expect(mem.find(u8, script_src, "kind: inTrash ? \"remove\" : \"move\"") != null);
    try std.testing.expect(mem.find(u8, script_src, "window.addEventListener(\"pagehide\", closeEventStream);") != null);
    try std.testing.expect(mem.find(u8, script_src, "window.addEventListener(\"pageshow\"") != null);
    try std.testing.expect(mem.find(u8, script_src, "syncReaderFlagsInPlace") != null);
    try std.testing.expect(mem.find(u8, script_src, "sseNeedsCatchup") != null);
    try std.testing.expect(mem.find(u8, script_src, "cooldownLeft") != null);

    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "ui_main.js", .data = script_src });
    const js_path = try std.fmt.allocPrint(arena, "{s}/ui_main.js", .{tmp_path});

    const check_res = std.process.run(arena, io, .{
        .argv = &.{ "node", "--check", js_path },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return, // Skip JS engine check if node is not in PATH.
        else => return err,
    };
    try std.testing.expect(check_res.term.success());

    // Extract buildEmailCsp + injectCsp + shortMailbox + findQueueHandleForItem and exercise edge cases in node.
    const fn_start = mem.find(u8, script_src, "function buildEmailCsp(") orelse return error.MissingBuildEmailCsp;
    const fn_end = mem.findPos(u8, script_src, fn_start, "function wireIframeLinks(") orelse return error.MissingWireIframeLinks;
    const sm_start = mem.find(u8, script_src, "function shortMailbox(") orelse return error.MissingShortMailbox;
    const sm_end = mem.findPos(u8, script_src, sm_start, "function formatQueueTime(") orelse return error.MissingFormatQueueTime;
    const sf_start = mem.find(u8, script_src, "function sameFlags(") orelse return error.MissingSameFlags;
    const sf_end = mem.findPos(u8, script_src, sf_start, "function syncReaderFlagsInPlace(") orelse return error.MissingSyncReaderFlags;
    const hm_start = mem.find(u8, script_src, "function isHiddenMailbox(") orelse return error.MissingIsHiddenMailbox;
    const hm_end = mem.findPos(u8, script_src, hm_start, "function sortMailboxes(") orelse return error.MissingSortMailboxes;
    const fq_start = mem.find(u8, script_src, "function findQueueHandleForItem(") orelse return error.MissingFindQueueHandle;
    const fq_end = mem.findPos(u8, script_src, fq_start, "async function undoLastAction(") orelse return error.MissingUndoLastAction;
    const frame_key_start = mem.find(u8, script_src, "function focusedEmailFrame(") orelse return error.MissingFrameShortcut;
    const frame_key_end = mem.findPos(u8, script_src, frame_key_start, "window.addEventListener(\"blur\", reportEmailFrameFocus);") orelse return error.MissingFrameFocusListener;

    const harness = try std.fmt.allocPrint(
        arena,
        \\{s}
        \\{s}
        \\{s}
        \\{s}
        \\{s}
        \\const assert = require('assert');
        \\const csp = buildEmailCsp(false);
        \\assert(csp.includes("form-action 'none'; base-uri 'none';"));
        \\const commented = '<!-- <head> --><!doctype html><html><head><title>x</title></head><body>hi</body></html>';
        \\const out1 = injectCsp(commented, csp);
        \\assert(out1.startsWith('<!-- <head> --><!doctype html><html><head>' + csp));
        \\const noHead = '<!-- <!doctype html> --><!doctype html><body>hi</body>';
        \\const out2 = injectCsp(noHead, csp);
        \\assert(out2.startsWith('<!-- <!doctype html> --><!doctype html>' + csp + '<body>'));
        \\const styleHead = '<style>/* <head> */</style><img src="https://tracker.invalid/x.png">';
        \\assert(injectCsp(styleHead, csp).startsWith(csp + '<style>'));
        \\const titleHead = '<title><head></title><img src="https://tracker.invalid/x.png">';
        \\assert(injectCsp(titleHead, csp).startsWith(csp + '<title>'));
        \\const bodyHead = '<p>Hi</p><head></head><img src="https://tracker.invalid/x.png">';
        \\assert(injectCsp(bodyHead, csp).startsWith(csp + '<p>'));
        \\const bangComment = '<!-- a --!><head></head><p>x<!-- b --><head></head><img src="https://tracker.invalid/x.png">';
        \\assert(injectCsp(bangComment, csp).startsWith('<!-- a --!><head>' + csp));
        \\const htmlAttr = '<!doctype html><html lang="en"><body>hi</body></html>';
        \\assert(injectCsp(htmlAttr, csp).startsWith('<!doctype html><html lang="en">' + csp + '<body>'));
        \\const h = findQueueHandleForItem([{{ itemId: 10, kind: 'move', collection: 'gmail/imap/INBOX', handle: 'u.1.9' }}], 10, 'INBOX', 'move');
        \\assert.strictEqual(h, 'u.1.9');
        \\assert(sameFlags(['\\Seen', '\\Flagged'], ['\\Flagged', '\\Seen']));
        \\assert(!sameFlags(['\\Seen'], ['\\Seen', '\\Flagged']));
        \\assert(sameFlags(null, []));
        \\assert(isHiddenMailbox('[Gmail]/Important', 'personal'));
        \\assert(isHiddenMailbox('[gmail]/important', 'gmail'));
        \\assert(isHiddenMailbox('Important', 'gmail'));
        \\assert(!isHiddenMailbox('Important', 'icloud'));
        \\assert(!isHiddenMailbox('INBOX', 'gmail'));
        \\const reports = [];
        \\const window = {{webkit: {{messageHandlers: {{cairnApp: {{postMessage: m => reports.push(m)}}}}}}}};
        \\const frame = {{matches: selector => selector === 'iframe.html-frame', closest: () => true, contentDocument: {{activeElement: {{tagName: 'BODY'}}}}}};
        \\const document = {{activeElement: frame}};
        \\let pane = 1, deletes = 0;
        \\function setFocusedPane(i) {{ pane = i; }}
        \\function isEditableTarget(el) {{ return el?.tagName === 'INPUT'; }}
        \\class KeyboardEvent {{
        \\  constructor(type, options) {{ Object.assign(this, options, {{type, defaultPrevented: false}}); }}
        \\  preventDefault() {{ this.defaultPrevented = true; }}
        \\}}
        \\function handleKeydown(e) {{ if (e.key === 'd') {{ deletes++; e.preventDefault(); }} }}
        \\{s}
        \\reportEmailFrameFocus();
        \\assert.strictEqual(pane, 2);
        \\assert.deepStrictEqual(reports[0], {{action: 'emailFrameFocus', focused: true}});
        \\assert(window.__cairnHandleEmailFrameKey({{type: 'keydown', key: 'd', code: 'KeyD'}}));
        \\frame.contentDocument.activeElement = {{tagName: 'INPUT'}};
        \\assert(!window.__cairnHandleEmailFrameKey({{type: 'keydown', key: 'd', code: 'KeyD'}}));
        \\assert.strictEqual(deletes, 1);
        \\document.activeElement = null;
        \\reportEmailFrameFocus();
        \\assert.strictEqual(reports[1].focused, false);
        \\assert(!window.__cairnHandleEmailFrameKey({{type: 'keydown', key: 'd', code: 'KeyD'}}));
        \\
    ,
        .{ script_src[fn_start..fn_end], script_src[sm_start..sm_end], script_src[sf_start..sf_end], script_src[hm_start..hm_end], script_src[fq_start..fq_end], script_src[frame_key_start..frame_key_end] },
    );

    try tmp.dir.writeFile(io, .{ .sub_path = "ui_harness.js", .data = harness });
    const harness_path = try std.fmt.allocPrint(arena, "{s}/ui_harness.js", .{tmp_path});
    const run_res = try std.process.run(arena, io, .{
        .argv = &.{ "node", harness_path },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    if (!run_res.term.success()) {
        std.debug.print("node ui_harness failed: {s}\n", .{run_res.stderr});
    }
    try std.testing.expect(run_res.term.success());
}
