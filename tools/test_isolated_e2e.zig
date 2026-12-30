//! End-to-end smoke test of a built Cairn backend with a disposable pimdir store.
const std = @import("std");
const himalaya = @import("himalaya");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Db = himalaya.db.Db;
const http = std.http;
const fake_imap = @import("test_fixtures/fake_imap.zig");
const fake_graph = @import("test_fixtures/fake_graph.zig");
const fixture_tls = @import("test_tls");
const storage_schema = @embedFile("test_fixtures/io-pimdir-1.0.0/0001_init.sql");

const account = "fixture-outlook";
const email = "fixture@example.invalid";
const source = account ++ "/msgraph-mail";
const prefix = "/accounts/" ++ account;
const Mailbox = enum {
    inbox,
    sent,
    drafts,
    trash,
    archive,

    fn name(self: Mailbox) []const u8 {
        return switch (self) {
            .inbox => "收件箱",
            .sent => "已发送邮件",
            .drafts => "草稿",
            .trash => "已删除邮件",
            .archive => "存档",
        };
    }
};
const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);
const json_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

fn check(ok: bool, message: []const u8) !void {
    if (!ok) {
        std.log.err("E2E assertion failed: {s}", .{message});
        return error.TestFailed;
    }
}

fn pass(message: []const u8) void {
    std.log.info("PASS: {s}", .{message});
}

const Fixture = struct {
    arena: Allocator,
    io: Io,
    root: []const u8,
    dir: Io.Dir,
    environment: std.process.Environ.Map,
    store: []const u8,
    database: []const u8,
    config: []const u8,

    fn path(self: Fixture, subpath: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.root, subpath });
    }

    fn write(self: Fixture, subpath: []const u8, data: []const u8) !void {
        try self.dir.writeFile(self.io, .{
            .sub_path = subpath,
            .data = data,
            .flags = .{ .exclusive = true, .permissions = private_file },
        });
    }

    fn replace(self: Fixture, subpath: []const u8, data: []const u8) !void {
        try self.dir.writeFile(self.io, .{ .sub_path = subpath, .data = data, .flags = .{ .permissions = private_file } });
    }

    fn init(arena: Allocator, io: Io, root: []const u8) !Fixture {
        var dir = try Io.Dir.openDirAbsolute(io, root, .{});
        errdefer dir.close(io);
        var fixture: Fixture = .{
            .arena = arena,
            .io = io,
            .root = root,
            .dir = dir,
            .environment = std.process.Environ.Map.init(arena),
            .store = try std.fs.path.join(arena, &.{ root, "store" }),
            .database = try std.fs.path.join(arena, &.{ root, "store", "pimdir.db" }),
            .config = try std.fs.path.join(arena, &.{ root, "config", "cairn", "himalaya", "config.toml" }),
        };
        errdefer fixture.environment.deinit();
        // Construct a fresh environment; real configuration, credentials,
        // proxy settings, and API tokens never reach the child processes.
        for ([_][2][]const u8{
            .{ "HOME", "home" },
            .{ "XDG_CONFIG_HOME", "config" },
            .{ "XDG_STATE_HOME", "state" },
            .{ "XDG_DATA_HOME", "data" },
            .{ "XDG_CACHE_HOME", "cache" },
            .{ "XDG_RUNTIME_DIR", "runtime" },
            .{ "TMPDIR", "tmp" },
            .{ "NEVEREST_STORE", "store" },
        }) |entry| {
            try dir.createDir(io, entry[1], private_dir);
            try fixture.environment.put(entry[0], try fixture.path(entry[1]));
        }
        try fixture.environment.put("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
        for ([_][]const u8{ "config/cairn", "config/cairn/himalaya", "config/cairn/carillon", "config/neverest", "store/local" }) |subpath| {
            try dir.createDir(io, subpath, private_dir);
        }
        try fixture.write("store/pimdir.db", "");
        const db = try Db.open(arena, fixture.database, true);
        defer db.close();
        try db.exec(storage_schema);
        try db.exec(
            \\PRAGMA user_version=1;
            \\PRAGMA journal_mode=WAL;
            \\INSERT INTO store_meta(id,format_version,version,read_version,produce_version,
            \\store_id,incarnation,hash_algo,created_at,derivation)
            \\VALUES(1,'storage-v1',1,1,1,lower(hex(randomblob(16))),1,'blake3',
            \\strftime('%Y-%m-%dT%H:%M:%fZ','now'),3);
        );
        return fixture;
    }

    fn configureOutlook(fixture: *const Fixture) !void {
        const arena = fixture.arena;
        const db = try Db.open(arena, fixture.database, true);
        defer db.close();
        for (std.meta.tags(Mailbox)) |role| {
            const collection = try std.fmt.allocPrint(arena, "{s}/{s}", .{ source, role.name() });
            try db.run(
                "INSERT INTO collections(id,account,kind,name,role) VALUES(?1,?2,'message/rfc822',?3,?4)",
                &.{ .{ .text = collection }, .{ .text = account }, .{ .text = role.name() }, .{ .text = @tagName(role) } },
            );
        }
        try db.run("INSERT INTO sources(collection,source) SELECT id,?1 FROM collections", &.{.{ .text = source }});
        try fixture.write("store/local/neverest.json", try std.json.Stringify.valueAlloc(arena, .{
            .layout = 2,
            .accounts = .{ .@"fixture-outlook" = .{ .mode = .{
                .sources = 1,
                .targets = 0,
                .one_way = false,
                .retain = true,
            } } },
        }, .{}));

        const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
        const himalaya_config = try std.fmt.allocPrint(arena,
            \\[accounts."fixture-outlook"]
            \\default = true
            \\email = "fixture@example.invalid"
            \\pimdir.root = {s}
            \\pimdir.account = "fixture-outlook"
            \\message.send.save-copy = false
            \\mailbox.alias.inbox = "fixture-outlook/msgraph-mail/收件箱"
            \\mailbox.alias.sent = "fixture-outlook/msgraph-mail/已发送邮件"
            \\mailbox.alias.drafts = "fixture-outlook/msgraph-mail/草稿"
            \\mailbox.alias.trash = "fixture-outlook/msgraph-mail/已删除邮件"
            \\mailbox.alias.archive = "fixture-outlook/msgraph-mail/存档"
            \\
        , .{quoted_store});
        try fixture.write("config/cairn/himalaya/config.toml", himalaya_config);
        // Queue-only sync needs no credentials. Even an accidental remote
        // sync cannot authenticate this synthetic Graph account.
        try fixture.write("config/neverest/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-outlook"]
            \\store.root = {s}
            \\msgraph.user-id = "me"
            \\msgraph.mail = true
            \\msgraph.auth.token.command = "/usr/bin/false"
            \\
        , .{quoted_store}));
    }

    fn configureImap(fixture: *const Fixture, mail_port: u16) !void {
        const arena = fixture.arena;
        const db = try Db.open(arena, fixture.database, true);
        defer db.close();
        try db.exec("INSERT INTO collections(id,account,kind,name,role) VALUES('fixture-imap/imap/INBOX','fixture-imap','message/rfc822','INBOX','inbox');" ++
            "INSERT INTO sources(collection,source) VALUES('fixture-imap/imap/INBOX','fixture-imap/imap');");
        try fixture.write("store/local/neverest.json", try std.json.Stringify.valueAlloc(arena, .{
            .layout = 2,
            .accounts = .{ .@"fixture-imap" = .{ .mode = .{
                .sources = 1,
                .targets = 0,
                .one_way = false,
                .retain = true,
            } } },
        }, .{}));
        const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
        try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-imap"]
            \\default = true
            \\email = "fixture@example.invalid"
            \\pimdir.root = {s}
            \\pimdir.account = "fixture-imap"
            \\message.send.save-copy = false
            \\mailbox.alias.inbox = "fixture-imap/imap/INBOX"
            \\
        , .{quoted_store}));
        try fixture.write("config/neverest/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-imap"]
            \\store.root = {s}
            \\imap.server = "imap://127.0.0.1:{d}"
            \\imap.starttls = false
            \\
        , .{ quoted_store, mail_port }));
        try fixture.write("config/cairn/carillon/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-imap"]
            \\default = true
            \\imap.server = "imap://127.0.0.1:{d}"
            \\imap.starttls = false
            \\imap.mailbox = "INBOX"
            \\imap.sasl.plain.username = "fixture@example.invalid"
            \\imap.sasl.plain.password.raw = "fake-password"
            \\imap.watch.idle.timeout = "10s"
            \\
        , .{mail_port}));
    }

    fn configureMulti(fixture: *const Fixture, mail_port: u16, graph_server: *const fake_graph.Server, ca_path: []const u8) !void {
        try fixture.configureOutlook();
        const arena = fixture.arena;
        const db = try Db.open(arena, fixture.database, true);
        defer db.close();
        try db.exec("INSERT INTO collections(id,account,kind,name,role) VALUES('fixture-imap/imap/INBOX','fixture-imap','message/rfc822','INBOX','inbox');" ++
            "INSERT INTO sources(collection,source) VALUES('fixture-imap/imap/INBOX','fixture-imap/imap');");
        const mode = .{ .mode = .{ .sources = 1, .targets = 0, .one_way = false, .retain = true } };
        try fixture.replace("store/local/neverest.json", try std.json.Stringify.valueAlloc(arena, .{ .layout = 2, .accounts = .{ .@"fixture-outlook" = mode, .@"fixture-imap" = mode } }, .{}));
        const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
        const himalaya_config = try fixture.dir.readFileAlloc(fixture.io, "config/cairn/himalaya/config.toml", arena, .limited(64 * 1024));
        try fixture.replace("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
            \\{s}
            \\[accounts."fixture-imap"]
            \\email = "fixture@example.invalid"
            \\pimdir.root = {s}
            \\pimdir.account = "fixture-imap"
            \\mailbox.alias.inbox = "fixture-imap/imap/INBOX"
            \\
        , .{ himalaya_config, quoted_store }));
        try fixture.replace("config/neverest/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-outlook"]
            \\store.root = {s}
            \\msgraph.user-id = "me"
            \\msgraph.mail = true
            \\msgraph.auth.token.raw = "fake-graph-token"
            \\msgraph.proxy.url = "http://127.0.0.1:{d}"
            \\msgraph.tls.cert = {s}
            \\[accounts."fixture-imap"]
            \\store.root = {s}
            \\imap.server = "imap://127.0.0.1:{d}"
            \\imap.starttls = false
            \\
        , .{ quoted_store, graph_server.proxy.socket.address.getPort(), try std.json.Stringify.valueAlloc(arena, ca_path, .{}), quoted_store, mail_port }));
        try fixture.write("config/cairn/carillon/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-outlook"]
            \\msgraph.endpoint = "http://127.0.0.1:{d}/v1.0"
            \\msgraph.user-id = "me"
            \\msgraph.mailbox = "inbox"
            \\msgraph.auth.token.raw = "fake-graph-token"
            \\msgraph.watch.poll.interval = 1
            \\[accounts."fixture-imap"]
            \\imap.server = "imap://127.0.0.1:{d}"
            \\imap.starttls = false
            \\imap.mailbox = "INBOX"
            \\imap.sasl.plain.username = "fixture@example.invalid"
            \\imap.sasl.plain.password.raw = "fake-password"
            \\imap.watch.idle.timeout = "10s"
            \\
        , .{ graph_server.watcher.socket.address.getPort(), mail_port }));
    }

    fn deinit(self: *Fixture) void {
        self.environment.deinit();
        self.dir.close(self.io);
    }

    fn command(self: *const Fixture, argv: []const []const u8) ![]const u8 {
        const result = try std.process.run(self.arena, self.io, .{
            .argv = argv,
            .cwd = .{ .dir = self.dir },
            .environ_map = &self.environment,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        });
        if (!result.term.success()) {
            std.log.err("Fixture command {s} failed: {s} {s}", .{ argv[0], result.stderr, result.stdout });
            return error.TestFailed;
        }
        return result.stdout;
    }

    fn seedMessage(self: *const Fixture, cli: []const u8, number: usize) !void {
        return self.seedMessageType(cli, number, false);
    }

    fn seedMessageType(self: *const Fixture, cli: []const u8, number: usize, html: bool) !void {
        const arena = self.arena;
        const sender = try std.fmt.allocPrint(arena, "sender{d}@example.invalid", .{number});
        const subject = try std.fmt.allocPrint(arena, "Fixture message {d}", .{number});
        const raw = try std.fmt.allocPrint(
            arena,
            "From: Fixture Sender <{s}>\r\nTo: " ++ email ++
                "\r\nSubject: {s}\r\nMessage-ID: <fixture-{d}@example.invalid>\r\n" ++
                "Date: Tue, 29 Dec 2026 10:00:00 +0000\r\nContent-Type: text/{s}; charset=utf-8\r\n\r\n{s}Fake message body {d}{s}\r\n",
            .{ sender, subject, number, if (html) "html" else "plain", if (html) "<html><body><p>" else "", number, if (html) "</p></body></html>" else "" },
        );
        const staged = try std.json.parseFromSliceLeaky(struct { queued: bool, row: i64 }, arena, try self.command(&.{
            cli,       "--json", "-c", self.config, "-a", account, "-b", "pimdir",
            "message", "add",    "-m", "drafts",    raw,
        }), json_options);
        try check(staged.queued, "standalone CLI stages a fake message");

        // Graph can create only MIME drafts. Stage the body via the CLI,
        // then seed it as an already received message in this test store.
        const db = try Db.open(arena, self.database, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE");
        errdefer db.exec("ROLLBACK") catch {};
        const queued = blk: {
            const stmt = try db.prepare("SELECT q.payload,q.object,o.size FROM queue q JOIN objects o ON o.id=q.object WHERE q.id=?1", &.{.{ .integer = staged.row }});
            defer stmt.close();
            try check(try stmt.next(), "staged message body is pinned");
            const payload = try std.json.parseFromSliceLeaky(struct { link_id: []const u8 }, arena, try stmt.text(arena, 0), json_options);
            break :blk .{ .link = payload.link_id, .object = stmt.int(1), .size = stmt.int(2) };
        };
        const seq = try scalarInt(db, "SELECT next_seq FROM store_meta WHERE id=1");
        try db.exec("UPDATE store_meta SET next_seq=next_seq+1 WHERE id=1");
        const collection = try std.fmt.allocPrint(arena, "{s}/{s}", .{ source, Mailbox.inbox.name() });
        const date = "2026-12-29T10:00:00Z";
        try db.run("INSERT INTO items(collection,link_id,seq,flags_known,object,sort_key,level) VALUES(?1,?2,?3,1,?4,?5,2)", &.{
            .{ .text = collection }, .{ .text = queued.link }, .{ .integer = seq }, .{ .integer = queued.object }, .{ .text = date },
        });
        const item = db.lastRow();
        try db.run("INSERT INTO bindings(item,collection,source,handle,base_flags_known,base_present,base_object,shared_object) VALUES(?1,?2,?3,?4,1,1,?5,?5)", &.{
            .{ .integer = item },                                                        .{ .text = collection },       .{ .text = source },
            .{ .text = try std.fmt.allocPrint(arena, "fake-remote-id-{d}", .{number}) }, .{ .integer = queued.object },
        });
        try db.run("INSERT INTO summary(item,component,uid,title,sender,sender_name,date,size,attachment) VALUES(?1,'mail',?2,?3,?4,'Fixture Sender',?5,?6,0)", &.{
            .{ .integer = item }, .{ .text = queued.link }, .{ .text = subject }, .{ .text = sender }, .{ .text = date }, .{ .integer = queued.size },
        });
        try db.run("DELETE FROM queue WHERE id=?1", &.{.{ .integer = staged.row }});
        // The item, its binding's base and shared base each hold a pin.
        try db.run("UPDATE objects SET refcount=3 WHERE id=?1", &.{.{ .integer = queued.object }});
        try db.exec("COMMIT");
    }
};

fn scalarInt(db: Db, sql: []const u8) !i64 {
    const stmt = try db.prepare(sql, &.{});
    defer stmt.close();
    try check(try stmt.next(), "SQLite scalar query has a result");
    return stmt.int(0);
}

const Email = struct {
    id: i64,
    subject: []const u8,
    flags: []const []const u8,
};
const Staged = struct { handle: []const u8 };
const Queue = struct { actions: []const struct { kind: []const u8 } };
const Ok = struct { ok: bool };

const Api = struct {
    arena: Allocator,
    io: Io,
    port: u16,
    authorization: []const u8,

    fn request(self: Api, method: http.Method, path: []const u8, body: ?[]const u8, auth: bool, expected: http.Status) ![]const u8 {
        const response = try self.requestResponse(method, path, body, auth);
        if (response.status != expected) {
            std.log.err("{t} {s}: expected {d}, got {d}: {s}", .{ method, path, @backingInt(expected), @backingInt(response.status), response.body });
            return error.TestFailed;
        }
        return response.body;
    }

    fn requestResponse(self: Api, method: http.Method, path: []const u8, body: ?[]const u8, auth: bool) !struct { status: http.Status, body: []const u8 } {
        var client: http.Client = .{ .allocator = self.arena, .io = self.io };
        defer client.deinit();
        const uri = try std.Uri.parse(try std.fmt.allocPrint(self.arena, "http://127.0.0.1:{d}{s}", .{ self.port, path }));
        var req = try client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{
                .authorization = if (auth) .{ .override = self.authorization } else .omit,
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = if (body != null) &.{.{ .name = "content-type", .value = "application/json" }} else &.{},
        });
        defer req.deinit();
        if (body) |payload| {
            req.transfer_encoding = .{ .content_length = payload.len };
            var writer = try req.sendBodyUnflushed(&.{});
            try writer.writer.writeAll(payload);
            try writer.end();
            try req.connection.?.flush();
        } else try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        var buffer: [4096]u8 = undefined;
        const raw = try response.reader(&buffer).allocRemaining(self.arena, .limited(4 * 1024 * 1024));
        return .{ .status = response.head.status, .body = raw };
    }

    fn json(self: Api, comptime T: type, method: http.Method, path: []const u8, body: ?[]const u8) !T {
        const raw = try self.request(method, path, body, true, .ok);
        return std.json.parseFromSliceLeaky(T, self.arena, raw, json_options);
    }

    fn sync(self: Api) !void {
        const raw = try self.request(.POST, prefix ++ "/sync?queue_only=1", null, true, .ok);
        const result = try std.json.parseFromSliceLeaky(Ok, self.arena, raw, json_options);
        if (!result.ok) std.log.err("Offline sync: {s}", .{raw});
        try check(result.ok, "real Neverest queue-only sync succeeds");
    }

    fn mailboxPath(self: Api, path: []const u8, mailbox: Mailbox) ![]const u8 {
        return std.fmt.allocPrint(self.arena, "{s}?mailbox={f}", .{
            path, std.fmt.alt(std.Uri.Component{ .raw = mailbox.name() }, .formatEscaped),
        });
    }

    fn emails(self: Api, mailbox: Mailbox) ![]const Email {
        const result = try self.json(struct { emails: []const Email }, .GET, try self.mailboxPath(prefix ++ "/emails", mailbox), null);
        return result.emails;
    }

    fn emailPath(self: Api, id: i64, suffix: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena, prefix ++ "/emails/{d}{s}", .{ id, suffix });
    }

    fn queuePath(self: Api, handle: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena, prefix ++ "/queue/{s}", .{handle});
    }

    fn waitHealth(self: Api) !void {
        for (0..150) |_| {
            const raw = self.request(.GET, "/health", null, false, .ok) catch |err| {
                if (err != error.ConnectionRefused) return err;
                try Io.sleep(self.io, .fromMilliseconds(100), .awake);
                continue;
            };
            const health = try std.json.parseFromSliceLeaky(struct { status: []const u8 }, self.arena, raw, json_options);
            try check(std.mem.eql(u8, health.status, "ok"), "fixture server health");
            return;
        }
        return error.ServerStartupTimeout;
    }
};

fn findEmail(emails: []const Email, subject: []const u8) !Email {
    for (emails) |message| if (std.mem.eql(u8, message.subject, subject)) return message;
    std.log.err("Fake subject missing: {s}", .{subject});
    return error.TestFailed;
}

fn hasFlag(flags: []const []const u8, expected: []const u8) bool {
    for (flags) |flag| if (std.mem.eql(u8, flag, expected)) return true;
    return false;
}

fn onlySubject(emails: []const Email, subject: []const u8) !void {
    try check(emails.len == 1 and std.mem.eql(u8, emails[0].subject, subject), subject);
}

fn checkEmbeddedTools(fixture: *const Fixture) !void {
    var temporary = try fixture.dir.openDir(fixture.io, "tmp", .{ .iterate = true });
    defer temporary.close(fixture.io);
    var entries = temporary.iterate();
    var directories: usize = 0;
    while (try entries.next(fixture.io)) |entry| {
        if (entry.kind != .directory or !mem.startsWith(u8, entry.name, "cairn-tools-")) continue;
        directories += 1;
        var extracted = try temporary.openDir(fixture.io, entry.name, .{ .iterate = true });
        defer extracted.close(fixture.io);
        var files = extracted.iterate();
        var executable_count: usize = 0;
        while (try files.next(fixture.io)) |file| {
            try check(file.kind == .file and mem.eql(u8, file.name, "neverest"), "only Neverest is extracted by Cairn");
            executable_count += 1;
        }
        try check(executable_count == 1, "one embedded executable");
    }
    try check(directories == 1, "isolated embedded executable directory");
}

fn testApi(api: Api, fixture: *const Fixture) !void {
    // Verify the selected ephemeral listener before any mutation.
    try api.waitHealth();
    try checkEmbeddedTools(fixture);
    try check(std.mem.find(u8, try api.request(.GET, "/", null, false, .ok), "<title>Cairn</title>") != null, "embedded HTML loads");
    _ = try api.request(.GET, "/accounts", null, false, .unauthorized);
    const accounts = try api.json(struct { accounts: []const struct { name: []const u8 } }, .GET, "/accounts", null);
    try check(accounts.accounts.len == 1 and std.mem.eql(u8, accounts.accounts[0].name, account), "only the fake account is visible");
    const mailboxes = try api.json(struct { mailboxes: []const struct { name: []const u8 } }, .GET, prefix ++ "/mailboxes", null);
    try check(mailboxes.mailboxes.len == std.meta.tags(Mailbox).len, "localized fake mailboxes");
    pass("bundled backend, web assets, API authorization and fake mailboxes");

    try api.sync();
    const inbox = try api.emails(.inbox);
    try check(inbox.len == 2, "two fake incoming messages");
    const first = try findEmail(inbox, "Fixture message 1");
    const second = try findEmail(inbox, "Fixture message 2");
    const detail = try api.json(struct { text_body: []const u8 }, .GET, try api.mailboxPath(try api.emailPath(first.id, ""), .inbox), null);
    try check(std.mem.find(u8, detail.text_body, "Fake message body 1") != null, "MIME message body");
    pass("real offline Neverest sync, inbox listing and message body");

    const updated = try api.json(Ok, .POST, try api.emailPath(first.id, "/flags"), try std.json.Stringify.valueAlloc(api.arena, .{
        .mailbox = Mailbox.inbox.name(),
        .add = &.{"\\Seen"},
        .remove = &.{},
    }, .{}));
    try check(updated.ok, "stage read flag");
    try check(hasFlag((try findEmail(try api.emails(.inbox), first.subject)).flags, "\\Seen"), "queued read flag is visible");
    _ = try api.request(.POST, try api.emailPath(first.id, "/move"), try std.json.Stringify.valueAlloc(api.arena, .{
        .from = Mailbox.inbox.name(),
        .to = Mailbox.archive.name(),
    }, .{}), true, .ok);
    _ = try api.request(.DELETE, try api.mailboxPath(try api.emailPath(second.id, ""), .inbox), null, true, .ok);
    const draft = try api.json(Staged, .POST, prefix ++ "/drafts", "{\"subject\":\"Fake draft\",\"body\":\"Draft body\"}");
    const sent = try api.json(Staged, .POST, prefix ++ "/send", "{\"to\":\"recipient@example.invalid\",\"subject\":\"Fake send\",\"body\":\"Send body\"}");
    for ([_]Staged{ draft, sent }, [_][]const u8{ "Fake draft", "Fake send" }) |staged, subject| {
        const preview = try api.json(struct { subject: []const u8 }, .GET, try api.queuePath(staged.handle), null);
        try check(std.mem.eql(u8, preview.subject, subject), "queued message preview");
    }
    pass("read flag, archive, trash, draft, queued send and message preview");

    try api.sync();
    try check((try api.emails(.inbox)).len == 0, "inbox after queue drain");
    try onlySubject(try api.emails(.archive), first.subject);
    try onlySubject(try api.emails(.trash), second.subject);
    try onlySubject(try api.emails(.drafts), "Fake draft");
    const queue = try api.json(Queue, .GET, prefix ++ "/queue", null);
    try check(queue.actions.len == 1 and std.mem.eql(u8, queue.actions[0].kind, "submit"), "send survives offline queue drain");
    _ = try api.request(.DELETE, try api.queuePath(sent.handle), null, true, .ok);
    try check((try api.json(Queue, .GET, prefix ++ "/queue", null)).actions.len == 0, "cancel queued send");
    pass("real Neverest applies local actions and preserves queued sends until cancelled");

    const db = try Db.open(fixture.arena, fixture.database, false);
    defer db.close();
    const integrity = try db.prepare("PRAGMA integrity_check", &.{});
    defer integrity.close();
    try check(try integrity.next() and std.mem.eql(u8, try integrity.text(fixture.arena, 0), "ok"), "SQLite integrity");
    const foreign_keys = try db.prepare("PRAGMA foreign_key_check", &.{});
    defer foreign_keys.close();
    try check(!try foreign_keys.next(), "SQLite foreign keys");
    try check(try scalarInt(db, "SELECT COUNT(*) FROM queue") == 0, "queue is empty");
    try check(try scalarInt(db, "SELECT COUNT(*) FROM receipts") >= 4, "real Neverest receipts");
    pass("database integrity, foreign keys and queue receipts");
}

const Backend = struct {
    fixture: *const Fixture,
    child: std.process.Child,
    log: Io.File,
    api: Api,

    fn start(fixture: *const Fixture, server: []const u8, default_account: []const u8) !Backend {
        const arena = fixture.arena;
        const io = fixture.io;
        const token = mem.trim(u8, try fixture.command(&.{ server, "--print-token" }), " \r\n\t");
        const saved = try fixture.dir.readFileAlloc(io, "config/cairn/api-token", arena, .limited(256));
        try check(token.len > 0 and mem.eql(u8, token, mem.trim(u8, saved, " \r\n\t")), "isolated API token saved");
        var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        const port = listener.socket.address.getPort();
        listener.deinit(io);
        const log = try fixture.dir.createFile(io, "server.log", .{ .permissions = private_file });
        errdefer log.close(io);
        const authorization = try std.fmt.allocPrint(arena, "Bearer {s}", .{token});
        const child = try std.process.spawn(io, .{
            .argv = &.{ server, "--host", "127.0.0.1", "--port", try std.fmt.allocPrint(arena, "{d}", .{port}), "--store", fixture.store, "--default-account", default_account },
            .cwd = .{ .dir = fixture.dir },
            .environ_map = &fixture.environment,
            .stdin = .ignore,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
            .pgid = 0,
        });
        return .{
            .fixture = fixture,
            .child = child,
            .log = log,
            .api = .{ .arena = arena, .io = io, .port = port, .authorization = authorization },
        };
    }

    fn deinit(self: *Backend) void {
        // Kill only the fixture's own process group, including its active
        // sync children, before releasing the temporary store.
        if (self.child.id) |pid| _ = std.c.kill(-pid, .KILL);
        self.child.kill(self.fixture.io);
        self.log.close(self.fixture.io);
    }

    fn report(self: *Backend) void {
        if (self.fixture.dir.readFileAlloc(self.fixture.io, "server.log", self.fixture.arena, .limited(256 * 1024))) |message| {
            std.log.err("Isolated backend log:\n{s}", .{message});
        } else |_| {}
    }
};

fn runOutlookTest(arena: Allocator, io: Io, root: []const u8, server: []const u8, cli: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.configureOutlook();
    for (1..3) |number| try fixture.seedMessage(cli, number);
    pass("fake account and messages created in an isolated pimdir store");
    var backend = try Backend.start(&fixture, server, account);
    defer backend.deinit();
    errdefer backend.report();
    try testApi(backend.api, &fixture);
}

const imap_account = "fixture-imap";
const imap_prefix = "/accounts/" ++ imap_account;

fn waitInbox(api: Api, count: usize) ![]const Email {
    return waitMailbox(api, imap_prefix ++ "/emails?mailbox=INBOX", count);
}

fn waitMailbox(api: Api, path: []const u8, count: usize) ![]const Email {
    for (0..240) |_| {
        const inbox = try api.json(struct { emails: []const Email }, .GET, path, null);
        if (inbox.emails.len == count) return inbox.emails;
        try check(inbox.emails.len < count, "unexpected extra remote messages");
        try Io.sleep(api.io, .fromMilliseconds(250), .awake);
    }
    std.log.err("Timed out waiting for native Carillon to pull {d} fake messages", .{count});
    return error.TestFailed;
}

fn waitBody(api: Api, path: []const u8) ![]const u8 {
    for (0..240) |_| {
        const response = try api.requestResponse(.GET, path, null, true);
        if (response.status == .ok) {
            const detail = try std.json.parseFromSliceLeaky(struct { text_body: []const u8 }, api.arena, response.body, json_options);
            return detail.text_body;
        }
        try check(response.status == .not_found and mem.find(u8, response.body, "body not hydrated") != null, "only temporary hydration delay is allowed");
        try Io.sleep(api.io, .fromMilliseconds(250), .awake);
    }
    return error.MessageHydrationTimeout;
}

fn queueSnapshot(fixture: *const Fixture, expected: i64) ![]const u8 {
    const db = try Db.open(fixture.arena, fixture.database, false);
    defer db.close();
    try check(try scalarInt(db, "SELECT COUNT(*) FROM queue") == expected, "expected pending local operations");
    const stmt = try db.prepare("SELECT json_group_array(json_object('id',id,'created_at',created_at,'producer',producer,'collection',collection,'action',action,'payload',payload,'target_collection',target_collection,'object',object,'attempts',attempts,'error',error)) FROM (SELECT * FROM queue ORDER BY id)", &.{});
    defer stmt.close();
    try check(try stmt.next(), "pending queue row exists");
    return stmt.text(fixture.arena, 0);
}

fn runBackgroundTest(arena: Allocator, io: Io, root: []const u8, server: []const u8, carillon_cli: []const u8) !void {
    var remote = try fake_imap.Server.init(io);
    defer remote.deinit();
    var remote_task = try Io.concurrent(io, fake_imap.Server.serve, .{&remote});
    defer remote_task.cancel(io) catch {};
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.configureImap(remote.port());
    const cli = try fixture.command(&.{ carillon_cli, "--json", "account", "list" });
    const listed = try std.json.parseFromSliceLeaky(struct { accounts: []const struct { name: []const u8, backend: []const u8 } }, arena, cli, json_options);
    try check(listed.accounts.len == 1 and mem.eql(u8, listed.accounts[0].name, imap_account) and mem.eql(u8, listed.accounts[0].backend, "imap"), "Carillon CLI reads Cairn-owned configuration");

    var backend = try Backend.start(&fixture, server, imap_account);
    defer backend.deinit();
    errdefer backend.report();
    const api = backend.api;
    try api.waitHealth();
    const accounts = try api.json(struct { accounts: []const struct { name: []const u8 } }, .GET, "/accounts", null);
    try check(accounts.accounts.len == 1 and mem.eql(u8, accounts.accounts[0].name, imap_account), "background test sees only the fake IMAP account");
    const first = try findEmail(try waitInbox(api, 1), "Watcher message 1");
    try check(remote.idle_rounds.load(.acquire) > 0, "native watcher entered IMAP IDLE");
    const updated = try api.json(Ok, .POST, try std.fmt.allocPrint(arena, imap_prefix ++ "/emails/{d}/flags", .{first.id}), "{\"mailbox\":\"INBOX\",\"add\":[\"\\\\Seen\"],\"remove\":[]}");
    try check(updated.ok, "stage local read flag before new mail arrives");
    const before = try queueSnapshot(&fixture, 1);
    // Deliver a new remote message without asking Cairn to sync manually.
    remote.deliver();
    const inbox = try waitInbox(api, 2);
    const second = try findEmail(inbox, "Watcher message 2");
    const body = try waitBody(api, try std.fmt.allocPrint(arena, imap_prefix ++ "/emails/{d}?mailbox=INBOX", .{second.id}));
    try check(mem.find(u8, body, "Fake incoming body 2") != null, "real pull hydrates incoming message body");
    try check(hasFlag((try findEmail(inbox, first.subject)).flags, "\\Seen"), "pending local read flag survives automatic pull");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 1)), "automatic sync leaves the queue byte-for-byte unchanged");
    try check(remote.writes.load(.acquire) == 0, "the IMAP server received no write command");
    pass("native Carillon IDLE automatically receives mail through real Neverest pull-only, preserving the local queue");

    const old_rounds = remote.idle_rounds.load(.acquire);
    // Drop the existing socket and deliver mail while the watcher is offline.
    remote.dropIdleConnections();
    for (0..100) |_| {
        if (remote.disconnected.load(.acquire) > 0) break;
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    try check(remote.disconnected.load(.acquire) > 0, "existing IDLE connection disconnected");
    remote.deliver();
    _ = try findEmail(try waitInbox(api, 3), "Watcher message 3");
    try check(remote.idle_rounds.load(.acquire) > old_rounds, "native watcher reconnected and reentered IDLE");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 1)), "reconnection pull leaves pending operation intact");
    try check(remote.writes.load(.acquire) == 0, "reconnection did not push local flags");
    pass("IMAP reconnect discovers mail delivered while offline and preserves the pending queue");
}

fn runMultiAccountTest(arena: Allocator, io: Io, root: []const u8, server: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var graph = try fake_graph.Server.init(io, &tls);
    defer graph.deinit();
    var imap = try fake_imap.Server.init(io);
    defer imap.deinit();
    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, fake_graph.Server.serve, .{ &graph, false });
    try tasks.concurrent(io, fake_graph.Server.serve, .{ &graph, true });
    try tasks.concurrent(io, fake_imap.Server.serve, .{&imap});
    try fixture.configureMulti(imap.port(), &graph, tls.ca_path);
    var backend = try Backend.start(&fixture, server, account);
    defer backend.deinit();
    errdefer backend.report();
    const api = backend.api;
    try api.waitHealth();
    const graph_inbox = try api.mailboxPath(prefix ++ "/emails", .inbox);
    const first_graph = try findEmail(try waitMailbox(api, graph_inbox, 1), "Graph message 1");
    const first_imap = try findEmail(try waitInbox(api, 1), "Watcher message 1");
    try check(graph.watch_polls.load(.acquire) > 0 and graph.sync_reads.load(.acquire) > 0, "Graph watcher and Neverest use the fake Graph mailbox");
    try check(imap.idle_rounds.load(.acquire) > 0, "IMAP watcher is active alongside Graph");
    for ([_][]const u8{ prefix, imap_prefix }, [_]Email{ first_graph, first_imap }, [_][]const u8{ Mailbox.inbox.name(), "INBOX" }) |account_path, first, mailbox| {
        const update = try api.json(Ok, .POST, try std.fmt.allocPrint(arena, "{s}/emails/{d}/flags", .{ account_path, first.id }), try std.json.Stringify.valueAlloc(arena, .{ .mailbox = mailbox, .add = &.{"\\Seen"}, .remove = &.{} }, .{}));
        try check(update.ok, "stage a local flag on both accounts");
    }
    const before = try queueSnapshot(&fixture, 2);
    graph.deliver();
    imap.deliver();
    const graph_mail = try waitMailbox(api, graph_inbox, 2);
    const imap_mail = try waitInbox(api, 2);
    const second_graph = try findEmail(graph_mail, "Graph message 2");
    _ = try findEmail(imap_mail, "Watcher message 2");
    const body = try waitBody(api, try api.mailboxPath(try api.emailPath(second_graph.id, ""), .inbox));
    try check(mem.find(u8, body, "Fake Graph body 2") != null, "real Neverest hydrates the Outlook message");
    try check(hasFlag((try findEmail(graph_mail, first_graph.subject)).flags, "\\Seen") and hasFlag((try findEmail(imap_mail, first_imap.subject)).flags, "\\Seen"), "both pending flags remain visible");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 2)), "simultaneous Graph and IMAP background sync preserves the entire queue");
    try check(graph.writes.load(.acquire) == 0 and imap.writes.load(.acquire) == 0, "both remote services received only read operations");
    try check(graph.errors.load(.acquire) == 0, "fake Graph accepted every request");
    pass("Graph and IMAP automatically receive mail for separate accounts through real Neverest, preserving both queues");
}

fn concurrentFlag(api_value: Api, id: i64, flag: []const u8) !void {
    var state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer state.deinit();
    var api = api_value;
    api.arena = state.allocator();
    const response = try api.json(Ok, .POST, try api.emailPath(id, "/flags"), try std.json.Stringify.valueAlloc(api.arena, .{ .mailbox = Mailbox.inbox.name(), .add = &.{flag}, .remove = &.{} }, .{}));
    try check(response.ok, "concurrent local flag request succeeded");
}

fn concurrentCliFlag(fixture_value: Fixture, cli: []const u8, id: i64) !void {
    var state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer state.deinit();
    var fixture = fixture_value;
    fixture.arena = state.allocator();
    const raw = try fixture.command(&.{ cli, "--json", "-c", fixture.config, "-a", account, "-b", "pimdir", "flag", "add", "-m", "inbox", "-f", "flagged", try std.fmt.allocPrint(fixture.arena, "{d}", .{id}) });
    const response = try std.json.parseFromSliceLeaky(struct { queued: bool, count: usize }, fixture.arena, raw, json_options);
    try check(response.queued and response.count == 1, "standalone native CLI concurrent flag request succeeded");
}

fn crashWriter(init: std.process.Init, database: []const u8, ready_path: []const u8) !void {
    const db = try Db.open(init.arena.allocator(), database, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE; UPDATE queue SET attempts=attempts+100,error='interrupted'; UPDATE objects SET refcount=refcount+100;");
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = ready_path, .data = "ready", .flags = .{ .exclusive = true, .permissions = private_file } });
    // The parent will kill this process without committing or closing SQLite.
    try Io.sleep(init.io, .fromSeconds(30), .awake);
    return error.CrashFixtureNotTerminated;
}

fn runQueueRecoveryTest(arena: Allocator, io: Io, root: []const u8, server: []const u8, cli: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.configureOutlook();
    try fixture.seedMessage(cli, 1);
    try fixture.seedMessage(cli, 2);
    var before: []const u8 = undefined;
    var draft: Staged = undefined;
    var submitted: Staged = undefined;
    var original_token: []const u8 = undefined;
    {
        var backend = try Backend.start(&fixture, server, account);
        defer backend.deinit();
        errdefer backend.report();
        const api = backend.api;
        try api.waitHealth();
        original_token = api.authorization;
        const first = try findEmail(try api.emails(.inbox), "Fixture message 1");
        const second = try findEmail(try api.emails(.inbox), "Fixture message 2");
        {
            // Hold a write transaction while the API and standalone producer
            // start their writes, then let the independent connections race.
            const gate = try Db.open(arena, fixture.database, true);
            defer gate.close();
            try gate.exec("BEGIN IMMEDIATE");
            var a = try Io.concurrent(io, concurrentFlag, .{ api, first.id, "\\Seen" });
            defer a.cancel(io) catch {};
            var b = try Io.concurrent(io, concurrentFlag, .{ api, second.id, "\\Seen" });
            defer b.cancel(io) catch {};
            var c = try Io.concurrent(io, concurrentCliFlag, .{ fixture, cli, first.id });
            defer c.cancel(io) catch {};
            try Io.sleep(io, .fromMilliseconds(200), .awake);
            try gate.exec("COMMIT");
            try a.await(io);
            try b.await(io);
            try c.await(io);
        }
        const flags = (try findEmail(try api.emails(.inbox), first.subject)).flags;
        try check(hasFlag(flags, "\\Seen") and hasFlag(flags, "\\Flagged"), "concurrent API and CLI updates preserve both changes on the same message");
        try check(hasFlag((try findEmail(try api.emails(.inbox), second.subject)).flags, "\\Seen"), "concurrent update to a second message is preserved");
        draft = try api.json(Staged, .POST, prefix ++ "/drafts", "{\"subject\":\"Crash-safe draft\",\"body\":\"Draft body\"}");
        submitted = try api.json(Staged, .POST, prefix ++ "/send", "{\"to\":\"recipient@example.invalid\",\"subject\":\"Crash-safe send\",\"body\":\"Send body\"}");
        before = try queueSnapshot(&fixture, 5);
        // Scope exit sends SIGKILL to the isolated backend process group.
    }
    const db = try Db.open(arena, fixture.database, false);
    const pins_before = try scalarInt(db, "SELECT SUM(refcount) FROM objects");
    db.close();
    {
        const exe = try std.process.executablePathAlloc(io, arena);
        const ready = try fixture.path("crash-ready");
        var writer = try std.process.spawn(io, .{ .argv = &.{ exe, "--crash-writer", fixture.database, ready }, .environ_map = &fixture.environment, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit });
        defer writer.kill(io);
        for (0..100) |_| {
            if (fixture.dir.access(io, "crash-ready", .{})) |_| break else |_| {}
            try Io.sleep(io, .fromMilliseconds(50), .awake);
        }
        try fixture.dir.access(io, "crash-ready", .{});
        // A reader still sees committed state while the writer's transaction
        // is active. Kill the writer before allowing the backend to reopen.
        try check(mem.eql(u8, before, try queueSnapshot(&fixture, 5)), "uncommitted changes are invisible");
        writer.kill(io);
    }
    var restarted = try Backend.start(&fixture, server, account);
    defer restarted.deinit();
    errdefer restarted.report();
    const api = restarted.api;
    try api.waitHealth();
    try check(mem.eql(u8, original_token, api.authorization), "API token survives backend crash");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 5)), "committed operations survive crash and interrupted transaction rolls back");
    {
        const reopened = try Db.open(arena, fixture.database, false);
        defer reopened.close();
        try check(try scalarInt(reopened, "SELECT SUM(refcount) FROM objects") == pins_before, "interrupted transaction did not leak object pins");
    }
    for ([_]Staged{ draft, submitted }, [_][]const u8{ "Crash-safe draft", "Crash-safe send" }) |item, expected| {
        const message = try api.json(struct { subject: []const u8 }, .GET, try api.queuePath(item.handle), null);
        try check(mem.eql(u8, expected, message.subject), "pinned queued message survives restart");
    }
    try api.sync();
    const flags = (try findEmail(try api.emails(.inbox), "Fixture message 1")).flags;
    try check(hasFlag(flags, "\\Seen") and hasFlag(flags, "\\Flagged"), "concurrent flags applied after recovery");
    try check(hasFlag((try findEmail(try api.emails(.inbox), "Fixture message 2")).flags, "\\Seen"), "second message flag applied after recovery");
    _ = try api.request(.DELETE, try api.queuePath(submitted.handle), null, true, .ok);
    try check((try api.json(Queue, .GET, prefix ++ "/queue", null)).actions.len == 0, "queue drains after restart without duplicate operations");
    const recovered = try Db.open(arena, fixture.database, false);
    defer recovered.close();
    const integrity = try recovered.prepare("PRAGMA integrity_check", &.{});
    defer integrity.close();
    try check(try integrity.next() and mem.eql(u8, "ok", try integrity.text(arena, 0)), "database integrity after abrupt termination");
    try check(try scalarInt(recovered, "SELECT COUNT(*) FROM objects WHERE refcount<0") == 0, "no negative object pins");
    pass("concurrent queue writes, abrupt backend restart and interrupted SQLite transaction recover without losing actions or bodies");
}

fn runMacosUiTest(arena: Allocator, io: Io, root: []const u8, server: []const u8, cli: []const u8, driver: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.configureOutlook();
    try fixture.seedMessageType(cli, 1, true);
    try fixture.seedMessageType(cli, 2, true);
    var backend = try Backend.start(&fixture, server, account);
    defer backend.deinit();
    errdefer backend.report();
    const api = backend.api;
    try api.waitHealth();

    const Step = struct { kind: []const u8, value: ?[]const u8 = null, keyCode: ?u16 = null };
    // WebKit's DOM focus API models the default focus of clicking a body
    // inside the sandboxed iframe, including its native bridge message.
    // This also works when the fixture window cannot be foregrounded in CI.
    const body_click = "(()=>{const f=document.querySelector('#readerBody iframe.html-frame');const doc=f.contentDocument;f.contentWindow.focus();doc.body.dispatchEvent(new MouseEvent('mousedown',{bubbles:true}));doc.body.dispatchEvent(new MouseEvent('mouseup',{bubbles:true}));doc.body.dispatchEvent(new MouseEvent('click',{bubbles:true}));document.dispatchEvent(new FocusEvent('focusin',{bubbles:true}));})()";
    const frame_ready = "(()=>{const f=document.querySelector('#readerBody iframe.html-frame');return !!f?.contentDocument?.body?.textContent.includes('Fake message body') && !f.inert && getComputedStyle(f).pointerEvents !== 'none'})()";
    const frame_focused = "document.activeElement?.matches('iframe.html-frame') === true";
    const steps = [_]Step{
        .{ .kind = "wait", .value = "document.querySelectorAll('.email-row').length === 2" },
        .{ .kind = "eval", .value = "[...document.querySelectorAll('.email-row')].find(r=>r.textContent.includes('Fixture message 1')).click()" },
        .{ .kind = "wait", .value = frame_ready },
        .{ .kind = "eval", .value = body_click },
        .{ .kind = "wait", .value = frame_focused },
        .{ .kind = "frame-focus" },
        .{ .kind = "key", .value = "d", .keyCode = 2 },
        .{ .kind = "wait", .value = "document.querySelectorAll('.email-row').length === 1 && !document.querySelector('.email-row').textContent.includes('Fixture message 1')" },
        .{ .kind = "wait", .value = frame_ready },
        .{ .kind = "eval", .value = body_click },
        .{ .kind = "wait", .value = frame_focused },
        .{ .kind = "frame-focus" },
        .{ .kind = "key", .value = "e", .keyCode = 14 },
        .{ .kind = "wait", .value = "document.querySelectorAll('.email-row').length === 0" },
        .{ .kind = "eval", .value = "document.getElementById('composeBtn').click()" },
        .{ .kind = "wait", .value = "document.getElementById('composeModal').hidden === false" },
        .{ .kind = "eval", .value = "document.getElementById('composeSubject').focus();document.dispatchEvent(new FocusEvent('focusin',{bubbles:true}))" },
        .{ .kind = "key", .value = "d", .keyCode = 2 },
        .{ .kind = "wait", .value = "document.getElementById('composeSubject').value === 'd'" },
        .{ .kind = "observe", .value = "document.getElementById('composeSubject').value" },
    };
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/", .{api.port});
    const output = try std.process.run(arena, io, .{
        .argv = &.{ driver, url, api.authorization["Bearer ".len..], try std.json.Stringify.valueAlloc(arena, steps, .{}) },
        .cwd = .{ .dir = fixture.dir },
        .environ_map = &fixture.environment,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(55), .clock = .awake } },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    if (!output.term.success()) {
        std.log.err("Native WebView fixture failed: {s}\n{s}", .{ output.stderr, output.stdout });
        return error.NativeWebViewFailed;
    }
    const observed = try std.json.parseFromSliceLeaky([]const []const u8, arena, mem.trim(u8, output.stdout, "\r\n"), .{});
    const expected = [_][]const u8{ "focused", "intercepted", "focused", "intercepted", "passthrough", "d" };
    try check(observed.len == expected.len, "native keyboard fixture reported all events");
    for (observed, expected) |actual, wanted| try check(mem.eql(u8, actual, wanted), "native keyboard focus and editable field behavior");
    const queue = try api.json(Queue, .GET, prefix ++ "/queue", null);
    var moves: usize = 0;
    for (queue.actions) |action| if (mem.eql(u8, action.kind, "move")) {
        moves += 1;
    };
    try check(moves == 2, "native shortcuts staged exactly two moves");
    try api.sync();
    try onlySubject(try api.emails(.trash), "Fixture message 1");
    try onlySubject(try api.emails(.archive), "Fixture message 2");
    pass("native WKWebView mouse focus, delete and archive shortcuts, and compose text input through the real Cairn UI");
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 4 and mem.eql(u8, args[1], "--crash-writer")) return crashWriter(init, args[2], args[3]);
    var server_path: ?[]const u8 = null;
    var cli_path: ?[]const u8 = null;
    var carillon_path: ?[]const u8 = null;
    var webview_driver: ?[]const u8 = null;
    var index: usize = 1;
    while (index + 1 < args.len) : (index += 2) {
        if (std.mem.eql(u8, args[index], "--server")) {
            server_path = args[index + 1];
        } else if (std.mem.eql(u8, args[index], "--himalaya")) {
            cli_path = args[index + 1];
        } else if (std.mem.eql(u8, args[index], "--carillon")) {
            carillon_path = args[index + 1];
        } else if (std.mem.eql(u8, args[index], "--webview-driver")) {
            webview_driver = args[index + 1];
        } else return error.InvalidArgument;
    }
    if (index != args.len or server_path == null or cli_path == null or carillon_path == null) {
        std.log.err("Usage: test-isolated-e2e --server <cairn> --himalaya <himalaya> --carillon <carillon>", .{});
        return error.InvalidArgument;
    }
    const cwd = Io.Dir.cwd();
    const server = try cwd.realPathFileAlloc(io, server_path.?, arena);
    const cli = try cwd.realPathFileAlloc(io, cli_path.?, arena);
    const carillon_cli = try cwd.realPathFileAlloc(io, carillon_path.?, arena);
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const root = try std.fmt.allocPrint(arena, "/tmp/cairn-isolated-e2e-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try Io.Dir.createDirAbsolute(io, root, private_dir);
    errdefer cwd.deleteTree(io, root) catch {};
    const outlook_root = try std.fs.path.join(arena, &.{ root, "outlook" });
    const imap_root = try std.fs.path.join(arena, &.{ root, "imap" });
    const multi_root = try std.fs.path.join(arena, &.{ root, "multi" });
    const recovery_root = try std.fs.path.join(arena, &.{ root, "recovery" });
    try Io.Dir.createDirAbsolute(io, outlook_root, private_dir);
    try Io.Dir.createDirAbsolute(io, imap_root, private_dir);
    try Io.Dir.createDirAbsolute(io, multi_root, private_dir);
    try Io.Dir.createDirAbsolute(io, recovery_root, private_dir);
    try runOutlookTest(arena, io, outlook_root, server, cli);
    try runBackgroundTest(arena, io, imap_root, server, carillon_cli);
    try runMultiAccountTest(arena, io, multi_root, server);
    try runQueueRecoveryTest(arena, io, recovery_root, server, cli);
    if (webview_driver) |path| {
        const ui_root = try std.fs.path.join(arena, &.{ root, "ui" });
        try Io.Dir.createDirAbsolute(io, ui_root, private_dir);
        try runMacosUiTest(arena, io, ui_root, server, cli, try cwd.realPathFileAlloc(io, path, arena));
    }
    try cwd.deleteTree(io, root);
    pass("temporary backend stopped and fake account, token, config and database removed");
}
