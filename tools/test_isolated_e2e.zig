//! End-to-end smoke test of a built Cairn backend with a disposable pimdir store.
const std = @import("std");
const himalaya = @import("himalaya");
const native_neverest = @import("neverest_sync");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Db = himalaya.db.Db;
const http = std.http;
const fake_imap = @import("test_fixtures/fake_imap.zig");
const fake_imap_write = @import("test_fixtures/fake_imap_write.zig");
const fake_smtp = @import("test_fixtures/fake_smtp.zig");
const fake_graph = @import("test_fixtures/fake_graph.zig");
const fixture_tls = @import("test_tls");
const storage_schema = native_neverest.schema;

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
        const db = try Db.open(fixture.io, arena, fixture.database, true);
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
        const db = try Db.open(fixture.io, arena, fixture.database, true);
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
        const db = try Db.open(fixture.io, arena, fixture.database, true);
        defer db.close();
        try db.exec("INSERT INTO collections(id,account,kind,name,role) VALUES('fixture-imap/arrival/INBOX','fixture-imap','message/rfc822','INBOX','inbox');" ++
            "INSERT INTO sources(collection,source) VALUES('fixture-imap/arrival/INBOX','fixture-imap/arrival');");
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
            \\mailbox.alias.inbox = "fixture-imap/arrival/INBOX"
            \\
        , .{quoted_store}));
        try fixture.write("config/neverest/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-imap"]
            \\store.root = {s}
            \\sources.arrival.imap.server = "imap://127.0.0.1:{d}"
            \\sources.arrival.imap.starttls = false
            \\sources.arrival.imap.sasl.plain.username = "fixture@example.invalid"
            \\sources.arrival.imap.sasl.plain.password.raw = "fake-password"
            \\sources.arrival.imap.watch.idle.timeout = "10s"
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

    fn configureMulti(fixture: *const Fixture, mail_port: u16, outlook_imap_port: u16, graph_server: *const fake_graph.Server, ca_path: []const u8) !void {
        try fixture.configureOutlook();
        const arena = fixture.arena;
        const db = try Db.open(fixture.io, arena, fixture.database, true);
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
            \\imap.sasl.plain.username = "fixture@example.invalid"
            \\imap.sasl.plain.password.raw = "fake-password"
            \\
        , .{ quoted_store, graph_server.proxy.socket.address.getPort(), try std.json.Stringify.valueAlloc(arena, ca_path, .{}), quoted_store, mail_port }));
        try fixture.write("config/cairn/carillon/config.toml", try std.fmt.allocPrint(arena,
            \\[accounts."fixture-outlook"]
            \\imap.server = "imap://127.0.0.1:{d}"
            \\imap.starttls = false
            \\imap.mailbox = "INBOX"
            \\imap.sasl.xoauth2.username = "fixture@example.invalid"
            \\imap.sasl.xoauth2.token.raw = "fake-outlook-imap-token"
            \\imap.watch.idle.timeout = "2s"
            \\# Stale Graph watcher settings must not trigger polling.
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
            \\imap.watch.idle.timeout = "2s"
            \\
        , .{ outlook_imap_port, graph_server.watcher.socket.address.getPort(), mail_port }));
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
        const db = try Db.open(self.io, arena, self.database, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE");
        errdefer db.rollback();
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

fn checkNativeBackend(fixture: *const Fixture) !void {
    var temporary = try fixture.dir.openDir(fixture.io, "tmp", .{ .iterate = true });
    defer temporary.close(fixture.io);
    var entries = temporary.iterate();
    while (try entries.next(fixture.io)) |entry| {
        try check(!mem.startsWith(u8, entry.name, "cairn-tools-"), "Cairn never extracts an external synchronization executable");
    }
}

fn testApi(api: Api, fixture: *const Fixture) !void {
    // Verify the selected ephemeral listener before any mutation.
    try api.waitHealth();
    try checkNativeBackend(fixture);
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

    const db = try Db.open(fixture.io, fixture.arena, fixture.database, false);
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
    const db = try Db.open(fixture.io, fixture.arena, fixture.database, false);
    defer db.close();
    try check(try scalarInt(db, "SELECT COUNT(*) FROM queue") == expected, "expected pending local operations");
    const stmt = try db.prepare("SELECT json_group_array(json_object('id',id,'created_at',created_at,'producer',producer,'collection',collection,'action',action,'payload',payload,'target_collection',target_collection,'object',object,'attempts',attempts,'error',error)) FROM (SELECT * FROM queue ORDER BY id)", &.{});
    defer stmt.close();
    try check(try stmt.next(), "pending queue row exists");
    return stmt.text(fixture.arena, 0);
}

fn runNativePullTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var remote = try fake_imap.Server.init(io);
    defer remote.deinit();
    var task = try Io.concurrent(io, fake_imap.Server.serve, .{&remote});
    defer task.cancel(io) catch {};
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    const name = "native-fixture";
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-fixture]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\
    , .{ quoted_store, remote.port() }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    try check((try native_neverest.accountList(arena, config))[0].backends.len == 1, "native account inventory identifies its IMAP source");
    try check(try native_neverest.checkAccount(gpa, arena, io, config, name, .{}) == 1, "native IMAP connection check enumerates mailbox metadata");
    try check(try native_neverest.declareAccount(gpa, arena, io, config, name, .{}) == 1, "native account declaration initializes the shared inbox");
    try check((try producer.envelopes(arena, "inbox", 10, 0)).len == 0, "account declaration does not hydrate mail or apply producer actions");
    const first = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(first.received == 1, "Zig owner retrieved the first IMAP message");
    const rows = try producer.envelopes(arena, "inbox", 10, 0);
    try check(rows.len == 1 and mem.eql(u8, rows[0].subject, "Watcher message 1"), "Himalaya reads the Zig owner's stored summary");
    const seq = try std.fmt.parseInt(i64, rows[0].id, 10);
    const body = try producer.readMessage(arena, "inbox", seq);
    try check(mem.find(u8, body, "Fake incoming body 1") != null, "Zig owner stored the original MIME body");
    const flagged = try producer.flag(arena, "inbox", &.{seq}, &.{"flagged"}, .add);
    try check(flagged.items.len == 1 and flagged.errors.len == 0, "Himalaya staged a local flag in the shared database");
    const before = try queueSnapshot(&fixture, 1);
    remote.deliver();
    const second = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(second.received == 1 and second.updated == 1, "Zig owner adds a new UID without duplicating the old UID");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 1)), "native pull leaves pending actions byte-for-byte unchanged");
    const after = try producer.envelopes(arena, "inbox", 10, 0);
    try check(after.len == 2 and remote.writes.load(.acquire) == 0, "two messages available, no IMAP writes on pull");
    const db = try Db.open(fixture.io, arena, fixture.database, false);
    defer db.close();
    try check(try scalarInt(db, "SELECT count(*) FROM bindings") == 2, "two stable remote bindings");
    try check(try scalarInt(db, "SELECT sum(refcount) FROM objects") == 6, "body refcounts include item and both binding references");
    pass("native Zig Neverest IMAP pull shares Himalaya's configuration and store, preserves the queue and avoids duplicate messages");
}

fn runNativeFullTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var remote = try fake_imap_write.Server.init(io);
    defer remote.deinit();
    var task = try Io.concurrent(io, fake_imap_write.Server.serve, .{&remote});
    defer task.cancel(io) catch {};
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    const name = "native-full";
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-full]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\message.send.save-copy = false
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\
    , .{ quoted_store, remote.port() }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    const initial = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(initial.pull.received == 2 and initial.push.pending == 0, "native full sync enumerates all mailboxes");
    const envelopes = try producer.envelopes(arena, "inbox", 10, 0);
    try check(envelopes.len == 2, "native initial inbox");
    var first: i64 = 0;
    var second: i64 = 0;
    for (envelopes) |envelope| {
        if (mem.eql(u8, envelope.subject, "Native first")) {
            first = try std.fmt.parseInt(i64, envelope.id, 10);
        } else {
            second = try std.fmt.parseInt(i64, envelope.id, 10);
        }
    }
    try check(first > 0 and second > 0, "native message sequences");
    _ = try producer.flag(arena, "inbox", &.{first}, &.{ "Seen", "Flagged" }, .add);
    _ = try producer.refile(arena, "inbox", "sent", &.{first}, true);
    _ = try producer.refile(arena, "inbox", "archive", &.{first}, false);
    _ = try producer.delete(arena, "inbox", &.{second});
    _ = try producer.add(arena, "drafts", &.{"Draft"}, "From: fixture@example.invalid\r\nMessage-ID: <native-draft@example.invalid>\r\nSubject: Native draft\r\n\r\nDraft body\r\n");
    const submitted = try producer.send(arena, "From: fixture@example.invalid\r\nTo: recipient@example.invalid\r\nMessage-ID: <native-send@example.invalid>\r\nSubject: Stays queued\r\n\r\nSend body\r\n");
    var read_only = config;
    read_only.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{"[accounts.native-full]\none-way=true\nimap.collection.filter.include=['inbox']\n"} });
    const pending_before_policy = try queueSnapshot(&fixture, 6);
    const before_policy_writes = remote.writes.load(.acquire);
    try check(try native_neverest.imap.probe(arena, io, read_only, name, null) == 1, "legacy include filter uses the case-insensitive IMAP collection ID");
    const restricted = try native_neverest.imap.sync(gpa, arena, io, read_only, name);
    try check(restricted.queue.applied == 0 and restricted.queue.parked == 0 and remote.writes.load(.acquire) == before_policy_writes, "read-only source receives without pushing or parking queue operations");
    try check(mem.eql(u8, pending_before_policy, try queueSnapshot(&fixture, 6)), "permission changes preserve previously queued actions byte-for-byte");
    const synced = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(synced.queue.applied == 5 and synced.queue.skipped == 1 and synced.queue.parked == 0, "native owner drains the five local actions while retaining submit");
    try check(synced.push.created == 4 and synced.push.removed == 2 and synced.push.pending == 0, "native IMAP pushes placements before deleting sources");
    try check(try remote.count(.inbox) == 0 and try remote.count(.archive) == 1 and try remote.count(.trash) == 1 and try remote.count(.drafts) == 1 and try remote.count(.sent) == 1, "remote mailboxes reflect copy, move, trash and draft");
    try check(remote.copies.load(.acquire) == 3 and remote.appends.load(.acquire) == 1 and remote.expunges.load(.acquire) == 2, "native owner uses server-side COPY and UID EXPUNGE");
    const archived = try producer.envelopes(arena, "archive", 10, 0);
    try check(archived.len == 1 and hasFlag(archived[0].flags, "\\Seen") and hasFlag(archived[0].flags, "\\Flagged"), "remote copy retains local flags");
    try check(mem.eql(u8, (try producer.queueRow(arena, submitted.handle)).kind, "submit"), "unsent mail action remains queued");

    const writes = remote.writes.load(.acquire);
    const repeated = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(repeated.push.pending == 0 and remote.writes.load(.acquire) == writes, "repeated native sync performs no duplicate remote writes");

    // A permission change must also govern already-applied local edits.
    const sent = try producer.envelopes(arena, "sent", 10, 0);
    try check(sent.len == 1, "sent placement exists for policy test");
    const sent_seq = try std.fmt.parseInt(i64, sent[0].id, 10);
    _ = try producer.flag(arena, "sent", &.{sent_seq}, &.{"Flagged"}, .remove);
    const drained = try native_neverest.queue.drainAccount(gpa, arena, io, config, name);
    try check(drained.applied == 1, "flag change is owed to the remote before the policy changes");
    var no_flags = config;
    no_flags.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{"[accounts.native-full]\nimap.flag.update=false\n"} });
    const flag_hold = try native_neverest.imap.sync(gpa, arena, io, no_flags, name);
    try check(flag_hold.push.pending == 1 and remote.writes.load(.acquire) == writes, "changed flag permission protects already-applied edits from remote writes");
    const resumed = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(resumed.push.pending == 0 and resumed.push.flags == 1 and remote.writes.load(.acquire) > writes, "restoring permission resumes the retained remote flag change");

    // A remote deletion retires just that placement; the queue is untouched.
    const before = try queueSnapshot(&fixture, 1);
    try remote.removeExternal(.archive, 1);
    var capped = config;
    capped.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{"[accounts.native-full]\nimap.collection.capped=true\n"} });
    const limited = try native_neverest.imap.pullAll(gpa, arena, io, capped, name);
    try check(limited.removed == 0 and (try producer.envelopes(arena, "archive", 10, 0)).len == 1, "a capped listing preserves previously synchronized unlisted mail");
    const pull = try native_neverest.imap.pullAll(gpa, arena, io, config, name);
    try check(pull.removed == 1 and (try producer.envelopes(arena, "archive", 10, 0)).len == 0, "native complete listing discovers a remotely removed placement");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 1)), "native reconciliation preserves producer queue");

    // A successful APPEND whose tagged reply is lost must not be repeated.
    _ = try producer.add(arena, "drafts", &.{"Draft"}, "From: fixture@example.invalid\r\nMessage-ID: <native-uncertain@example.invalid>\r\nSubject: Accepted without reply\r\n\r\nUncertain body\r\n");
    remote.lose_append_reply.store(true, .release);
    if (native_neverest.imap.sync(gpa, arena, io, config, name)) |_| return error.TestFailed else |_| {}
    try check(try remote.count(.drafts) == 2, "fixture accepted APPEND before disconnecting");
    const appends = remote.appends.load(.acquire);
    const recovery = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(recovery.push.pending == 0 and remote.appends.load(.acquire) == appends and try remote.count(.drafts) == 2, "native owner lands a previously accepted delivery without APPEND replay");
    const db = try Db.open(fixture.io, arena, fixture.database, false);
    defer db.close();
    try check(try scalarInt(db, "SELECT count(*) FROM bindings WHERE substr(handle,1,1)=char(1)") == 0, "all delivered provisional handles are resolved");
    try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "native delivery and retained bodies have exact reference counts");
    pass("native Zig full IMAP sync applies queue actions, pushes remote copies and removals, and recovers ambiguous APPEND without duplication");
}

const ScopeMessages = struct {
    const floor = "2026-01-01T08:00:00Z";
    const wider = "2025-01-01";
    const old = "From: fixture@example.invalid\r\nSubject: Scope old\r\nMessage-ID: <scope-old@example.invalid>\r\nDate: Sat, 20 Dec 2025 12:00:00 +0000\r\n\r\nOlder body\r\n";
    const before = "From: fixture@example.invalid\r\nSubject: Scope before\r\nMessage-ID: <scope-before@example.invalid>\r\nDate: Thu, 1 Jan 2026 09:59:59 +0200\r\n\r\nOutside instant\r\n";
    const exact = "From: fixture@example.invalid\r\nSubject: Scope exact\r\nMessage-ID: <scope-exact@example.invalid>\r\nDate: Thu, 1 Jan 2026 10:00:00 +0200\r\n\r\nInclusive instant\r\n";
    const undated = "From: fixture@example.invalid\r\nSubject: Scope undated\r\nMessage-ID: <scope-undated@example.invalid>\r\n\r\nNo Date header\r\n";
    const fresh = "From: fixture@example.invalid\r\nSubject: Scope new\r\nMessage-ID: <scope-new@example.invalid>\r\nDate: Fri, 2 Jan 2026 12:00:00 +0000\r\n\r\nNew scoped message\r\n";
    const older_new = "From: fixture@example.invalid\r\nSubject: Scope older new\r\nMessage-ID: <scope-older-new@example.invalid>\r\nDate: Fri, 19 Dec 2025 12:00:00 +0000\r\n\r\nNewly seen old body\r\n";
    const epoch_missing = "From: fixture@example.invalid\r\nSubject: Scope epoch missing\r\nMessage-ID: <scope-epoch-missing@example.invalid>\r\nDate: Wed, 17 Dec 2025 12:00:00 +0000\r\n\r\nKeep until wider\r\n";
    const draft = "From: fixture@example.invalid\r\nSubject: Scope old draft\r\nMessage-ID: <scope-draft@example.invalid>\r\nDate: Sat, 20 Dec 2025 10:00:00 +0000\r\n\r\nPending old creation\r\n";
    const malformed = "From: fixture@example.invalid\r\nSubject: Scope malformed Date\r\nMessage-ID: <scope-malformed@example.invalid>\r\nDate: not-a-date\r\n\r\nUnknown date\r\n";
};

fn scopeConfig(arena: Allocator, config: native_neverest.Config, account_name: []const u8, since: []const u8) !native_neverest.Config {
    var result = config;
    const layer = try std.fmt.allocPrint(arena, "[accounts.{s}]\nmail.filter.since = \"{s}\"\n", .{ account_name, since });
    result.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{layer} });
    return result;
}

fn subjectPresent(producer: himalaya.Client, arena: Allocator, collection: []const u8, subject: []const u8) !bool {
    for (try producer.envelopes(arena, collection, 100, 0)) |message| if (mem.eql(u8, message.subject, subject)) return true;
    return false;
}

fn scopeCoverage(fixture: *const Fixture, collection: []const u8, expected: []const u8) !void {
    const db = try Db.open(fixture.io, fixture.arena, fixture.database, false);
    defer db.close();
    const q = try db.prepare("SELECT covered_since FROM sources WHERE collection=?1 AND covered_at IS NOT NULL AND covered_until IS NULL", &.{.{ .text = collection }});
    defer q.close();
    try check(try q.next() and mem.eql(u8, try q.text(fixture.arena, 0), expected), "scope coverage stores its exact UTC floor in storage-v1");
}

fn runNativeImapScopeTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8, cli: ?[]const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    var remote = try fake_imap_write.Server.init(io);
    defer remote.deinit();
    try remote.replaceEpoch(.inbox, 1, &.{
        .{ .uid = 1, .body = ScopeMessages.old },
        .{ .uid = 2, .body = ScopeMessages.before },
        .{ .uid = 3, .body = ScopeMessages.exact },
        .{ .uid = 4, .body = ScopeMessages.undated },
    });
    var task = try Io.concurrent(io, fake_imap_write.Server.serve, .{&remote});
    defer task.cancel(io) catch {};
    const name = "scope-imap";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.scope-imap]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\mail.filter.since = "{s}"
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\
    , .{ try std.json.Stringify.valueAlloc(arena, fixture.store, .{}), ScopeMessages.floor, remote.port() }));
    const scoped = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const wider = try scopeConfig(arena, scoped, name, ScopeMessages.wider);
    const producer = try scoped.client(arena, io, name);
    const initial = try native_neverest.imap.pullAll(gpa, arena, io, scoped, name);
    try check(initial.received == 2 and remote.body_reads.load(.acquire) == 2 and remote.header_reads.load(.acquire) == 3 and remote.scoped_searches.load(.acquire) > 0, "IMAP enumerates all UIDs, narrows candidates with sent dates, and hydrates only exact in-scope and undated messages");
    try check(try subjectPresent(producer, arena, "inbox", "Scope exact") and try subjectPresent(producer, arena, "inbox", "Scope undated") and !try subjectPresent(producer, arena, "inbox", "Scope before") and !try subjectPresent(producer, arena, "inbox", "Scope old"), "IMAP checks the RFC 5322 Date at an exact offset-normalized boundary");
    try scopeCoverage(&fixture, "scope-imap/imap/INBOX", ScopeMessages.floor);
    const widened = if (cli) |path| try std.json.parseFromSliceLeaky(native_neverest.imap.Report, arena, try fixture.command(&.{ path, "--json", "-a", name, "sync", "--pull-only", "--all-mailboxes", "--since=" ++ ScopeMessages.wider }), json_options) else try native_neverest.imap.pullAll(gpa, arena, io, wider, name);
    try check(widened.received == 2 and remote.body_reads.load(.acquire) == 4 and (try producer.envelopes(arena, "inbox", 20, 0)).len == 4, "widening via standalone Neverest's per-run scope downloads the previously excluded bodies exactly once");
    try scopeCoverage(&fixture, "scope-imap/imap/INBOX", "2025-01-01T00:00:00Z");
    try remote.removeExternal(.inbox, 1);
    try remote.removeExternal(.inbox, 3);
    const narrowed = try native_neverest.imap.pullAll(gpa, arena, io, scoped, name);
    try check(narrowed.removed == 1 and try subjectPresent(producer, arena, "inbox", "Scope old") and !try subjectPresent(producer, arena, "inbox", "Scope exact"), "unlisted out-of-scope mail survives a narrowed IMAP snapshot, while in-scope absence retires its placement");
    try scopeCoverage(&fixture, "scope-imap/imap/INBOX", ScopeMessages.floor);

    _ = try producer.add(arena, "drafts", &.{"Draft"}, ScopeMessages.draft);
    const queued = try queueSnapshot(&fixture, 1);
    _ = try remote.deliverExternal(.inbox, ScopeMessages.fresh);
    const arrival = try native_neverest.imap.pullInbox(gpa, arena, io, scoped, name);
    try check(arrival.received == 1 and mem.eql(u8, queued, try queueSnapshot(&fixture, 1)) and remote.writes.load(.acquire) == 0, "scoped auto-pull receives new mail without touching an older queued draft");
    const waiting = try native_neverest.sync(gpa, arena, io, scoped, name, .{});
    try check(waiting.queue.applied == 1 and waiting.push.pending == 1 and remote.appends.load(.acquire) == 0, "an old originless creation stays local while its Date is outside the scope");
    const resumed = try native_neverest.sync(gpa, arena, io, wider, name, .{});
    try check(resumed.pull.removed == 1 and resumed.push.created == 1 and resumed.push.pending == 0 and remote.appends.load(.acquire) == 1, "widening the scope settles the old absence and delivers the waiting draft");
    _ = try remote.deliverExternal(.inbox, ScopeMessages.epoch_missing);
    _ = try native_neverest.imap.pullInbox(gpa, arena, io, wider, name);
    const before_seq = try gmailSequence(producer, arena, "inbox", "Scope before");
    try remote.replaceEpoch(.inbox, 2, &.{
        .{ .uid = 7, .body = ScopeMessages.before },
        .{ .uid = 8, .body = ScopeMessages.older_new },
        .{ .uid = 9, .body = ScopeMessages.undated },
        .{ .uid = 10, .body = ScopeMessages.fresh },
    });
    _ = try native_neverest.imap.pullInbox(gpa, arena, io, scoped, name);
    try check(try gmailSequence(producer, arena, "inbox", "Scope before") == before_seq and !try subjectPresent(producer, arena, "inbox", "Scope older new"), "UIDVALIDITY recovery rebinds known out-of-scope identities without creating old placements");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='scope-before@example.invalid' AND b.handle='7' AND b.conflicted=0") == 1, "out-of-scope surviving mail receives a confirmed new UID rather than a stale one");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='scope-epoch-missing@example.invalid' AND i.deleted=0 AND substr(b.handle,1,2)=char(1)||char(2) AND substr(b.handle,3,11)='imap-scope:' AND b.conflicted=0 AND b.refusal IS NULL") == 1, "an absent older epoch member is retained without an invalid wire UID or a spurious conflict");
        const hash = himalaya.mail.hash(ScopeMessages.older_new);
        const unpublished = try db.prepare("SELECT count(*) FROM objects WHERE hash=?1", &.{.{ .text = &hash }});
        defer unpublished.close();
        try check(try unpublished.next() and unpublished.int(0) == 0, "the identity scan does not persist newly discovered out-of-scope MIME objects");
    }
    remote.reject_date_search.store(true, .release);
    _ = try remote.deliverExternal(.inbox, ScopeMessages.malformed);
    const fallback = try native_neverest.imap.pullInbox(gpa, arena, io, scoped, name);
    try check(fallback.received == 1 and try subjectPresent(producer, arena, "inbox", "Scope malformed Date") and !try subjectPresent(producer, arena, "inbox", "Scope older new"), "servers rejecting date search fall back to Date-header checks and retain undated members");
    const final = try native_neverest.imap.pullInbox(gpa, arena, io, wider, name);
    try check(final.received == 1 and final.removed == 1 and try subjectPresent(producer, arena, "inbox", "Scope older new") and !try subjectPresent(producer, arena, "inbox", "Scope epoch missing"), "widening an unchanged UID epoch rechecks held older identities and automatically retires the confirmed absence");
    pass("native IMAP date scopes honor exact Date, standalone overrides, old pending drafts, narrowed absence, widened coverage and UIDVALIDITY recovery");
}

fn runNativeNamedSourcesTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8, cli: ?[]const u8, server: ?[]const u8) !void {
    var work = try fake_imap_write.Server.init(io);
    defer work.deinit();
    var personal = try fake_imap_write.Server.init(io);
    defer personal.deinit();
    var smtp = try fake_smtp.Server.init(io);
    defer smtp.deinit();
    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, fake_imap_write.Server.serve, .{&work});
    try tasks.concurrent(io, fake_imap_write.Server.serve, .{&personal});
    try tasks.concurrent(io, fake_smtp.Server.serve, .{&smtp});
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    const name = "named";
    const work_inbox = "named/work.imap/INBOX";
    const personal_inbox = "named/personal/INBOX";
    const personal_archive = "named/personal/Archive";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.named]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\message.send.save-copy = "named/personal/Sent"
        \\mailbox.alias.inbox = "named/personal/INBOX"
        \\sources."work.imap".imap.server = "imap://127.0.0.1:{d}"
        \\sources."work.imap".imap.starttls = false
        \\sources."work.imap".imap.sasl.plain.username = "fixture@example.invalid"
        \\sources."work.imap".imap.sasl.plain.password.raw = "fake-password"
        \\sources."work.imap".imap.flag.update = false
        \\[accounts.named.sources.personal.imap]
        \\server = "imap://127.0.0.1:{d}"
        \\starttls = false
        \\sasl.plain.username = "fixture@example.invalid"
        \\sasl.plain.password.raw = "fake-password"
        \\[accounts.named.sources.personal.smtp]
        \\server = "smtp://127.0.0.1:{d}"
        \\starttls = false
        \\sasl.plain.username = "fixture@example.invalid"
        \\sasl.plain.password.raw = "fake-password"
        \\
    , .{ try std.json.Stringify.valueAlloc(arena, fixture.store, .{}), work.port(), personal.port(), smtp.port() }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    const accounts = try native_neverest.accountList(arena, config);
    try check(accounts.len == 1 and accounts[0].backends.len == 2, "named account lists its IMAP and SMTP protocols once");
    try check(try native_neverest.checkAccount(gpa, arena, io, config, name, .{}) == 10, "named account checks both independent servers");
    try check(try native_neverest.declareAccount(gpa, arena, io, config, name, .{}) == 10, "named source declaration retains both sets of mailbox identities");
    const initial = try native_neverest.sync(gpa, arena, io, config, name, .{});
    try check(initial.pull.received == 4 and (try producer.envelopes(arena, work_inbox, 10, 0)).len == 2 and (try producer.envelopes(arena, personal_inbox, 10, 0)).len == 2, "identical UIDs and bodies on named endpoints remain distinct placements");
    try check(mem.eql(u8, try producer.resolveMailbox(arena, "INBOX"), personal_inbox), "the user-configured default inbox alias wins over duplicate folder names");
    const work_seq = try gmailSequence(producer, arena, work_inbox, "Native first");
    const personal_seq = try gmailSequence(producer, arena, personal_inbox, "Native first");
    _ = try producer.flag(arena, work_inbox, &.{work_seq}, &.{"Seen"}, .add);
    _ = try producer.flag(arena, personal_inbox, &.{personal_seq}, &.{"Seen"}, .add);
    const pending = try queueSnapshot(&fixture, 2);
    _ = try work.deliverExternal(.inbox, "From: named@example.invalid\r\nMessage-ID: <named-arrival@example.invalid>\r\nSubject: Named arrival\r\n\r\nUnique work mail\r\n");
    const pulled = if (cli) |path| try std.json.parseFromSliceLeaky(native_neverest.imap.Report, arena, try fixture.command(&.{ path, "--json", "-a", name, "sync", "--pull-only" }), json_options) else try native_neverest.pullMail(gpa, arena, io, config, name, .{}, true);
    try check(pulled.received == 1 and mem.eql(u8, pending, try queueSnapshot(&fixture, 2)) and work.writes.load(.acquire) == 0 and personal.writes.load(.acquire) == 0, "named receive-only CLI fetches messages without applying either source's queue");
    const partial = try native_neverest.sync(gpa, arena, io, config, name, .{});
    try check(partial.queue.applied == 1 and partial.push.flags == 1 and work.writes.load(.acquire) == 0 and personal.writes.load(.acquire) > 0, "one named source's flag policy cannot affect another source with the same backend");
    _ = try queueSnapshot(&fixture, 1);
    var restored = config;
    restored.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{"[accounts.named.sources.\"work.imap\".imap.flag]\nupdate = true\n"} });
    const resumed = try native_neverest.sync(gpa, arena, io, restored, name, .{});
    try check(resumed.queue.applied == 1 and resumed.push.flags == 1 and work.writes.load(.acquire) > 0, "a named source's restored permission resumes only its pending operation");
    const sent = try producer.send(arena, try smtpMessage(arena, 1));
    const submitted = try native_neverest.drainIntents(gpa, arena, io, restored, name, .{});
    try check(submitted.sent == 1 and smtp.accepted.load(.acquire) == 1 and (try producer.showQueue(arena, sent.handle)).state == .applied, "the named SMTP channel processes only its own submission envelope");
    _ = try native_neverest.sync(gpa, arena, io, restored, name, .{});
    try check(try personal.count(.sent) == 1 and try work.count(.sent) == 0, "only the confirmed sender's destination receives the requested sent copy");
    const arrival_seq = try gmailSequence(producer, arena, work_inbox, "Named arrival");
    _ = try producer.refile(arena, work_inbox, personal_archive, &.{arrival_seq}, false);
    _ = try native_neverest.sync(gpa, arena, io, restored, name, .{});
    try check(try work.count(.inbox) == 3 and try personal.count(.archive) == 1, "cross-source move confirms its destination before removing the original");
    _ = try native_neverest.sync(gpa, arena, io, restored, name, .{});
    try check(try work.count(.inbox) == 2 and try personal.count(.archive) == 1 and try subjectPresent(producer, arena, personal_archive, "Named arrival"), "the next full sync completes the cross-source move without duplicate creation");
    var paired = restored;
    paired.documents = try mem.concat(arena, []const u8, &.{ restored.documents, &.{"[accounts.named.targets.backup.imap]\nserver = 'imap.invalid'\n"} });
    if (native_neverest.sync(gpa, arena, io, paired, name, .{})) |_| return error.TestFailed else |err| try check(err == error.UnsupportedTargetConfiguration, "unsupported target mirroring is rejected before processing a local sync");
    if (server) |backend_path| {
        var backend = try Backend.start(&fixture, backend_path, name);
        defer backend.deinit();
        errdefer backend.report();
        const api = backend.api;
        try api.waitHealth();
        const folders = try api.json(struct { mailboxes: []const struct { name: []const u8, display_name: ?[]const u8 = null } }, .GET, "/accounts/named/mailboxes", null);
        var inboxes: usize = 0;
        for (folders.mailboxes) |folder| if (folder.display_name) |display| {
            if (mem.eql(u8, display, "INBOX")) {
                try check(mem.eql(u8, folder.name, work_inbox) or mem.eql(u8, folder.name, personal_inbox), "duplicate mailbox names use distinct collection route keys");
                inboxes += 1;
            }
        };
        try check(inboxes == 2, "Cairn exposes both independently addressable inboxes");
        const response = try api.json(struct { emails: []const struct { id: i64, mailbox: []const u8 } }, .GET, "/accounts/named/emails?mailbox=" ++ work_inbox, null);
        try check(response.emails.len == 2 and mem.eql(u8, response.emails[0].mailbox, work_inbox), "the HTTP list route scopes duplicate inboxes by collection identity");
        const detail = try api.json(struct { mailbox: []const u8 }, .GET, try std.fmt.allocPrint(arena, "/accounts/named/emails/{d}?mailbox=" ++ work_inbox, .{response.emails[0].id}), null);
        try check(mem.eql(u8, detail.mailbox, work_inbox), "the HTTP reader returns the exact named endpoint's mailbox identity");
    }
    _ = try producer.delete(arena, personal_inbox, &.{personal_seq});
    _ = try native_neverest.sync(gpa, arena, io, restored, name, .{});
    try check(try personal.count(.trash) == 1 and try work.count(.trash) == 0 and try personal.count(.inbox) == 1, "delete uses the originating endpoint's Trash even when the account-wide role belongs to another source");
    const failed_uid = try work.deliverExternal(.inbox, "From: named@example.invalid\r\nMessage-ID: <named-retry@example.invalid>\r\nSubject: Named retry\r\n\r\nRetry body\r\n");
    work.fail_fetch_uid.store(failed_uid, .release);
    _ = try personal.deliverExternal(.inbox, "From: named@example.invalid\r\nMessage-ID: <named-independent@example.invalid>\r\nSubject: Named independent\r\n\r\nIndependent body\r\n");
    if (native_neverest.pullMail(gpa, arena, io, restored, name, .{}, true)) |_| return error.TestFailed else |err| try check(err != error.Canceled, "a failed endpoint reports the receive error");
    try check(try subjectPresent(producer, arena, personal_inbox, "Named independent"), "a failed source does not stop receive-only synchronization of a healthy source");
    work.fail_fetch_uid.store(0, .release);
    _ = try native_neverest.pullMail(gpa, arena, io, restored, name, .{}, true);
    try check(try subjectPresent(producer, arena, work_inbox, "Named retry"), "a later receive-only run resumes the failed source");
    pass("named Neverest sources share one configuration and store, preserve independent IDs and policies, route submissions and safely move across endpoints");
}

fn runNativeImapSearchTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var remote = try fake_imap_write.Server.init(io);
    defer remote.deinit();
    remote.omit_empty_search.store(true, .release);
    var task = try Io.concurrent(io, fake_imap_write.Server.serve, .{&remote});
    defer task.cancel(io) catch {};
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    const name = "native-search";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-search]
        \\pimdir.root = {s}
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\
    , .{ try std.json.Stringify.valueAlloc(arena, fixture.store, .{}), remote.port() }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    const initialized = try native_neverest.sync(gpa, arena, io, config, name, .{});
    try check(initialized.pull.received == 2 and remote.empty_searches.load(.acquire) == 0, "a confirmed empty mailbox completes without sending a SEARCH command that the server may omit");
    const scoped = try scopeConfig(arena, config, name, "2026-12-30T00:00:00Z");
    _ = try native_neverest.imap.pullInbox(gpa, arena, io, scoped, name);
    try check((try producer.envelopes(arena, "inbox", 10, 0)).len == 2, "missing optional date-search response falls back safely without discarding undated messages");
    remote.esearch.store(true, .release);
    const extended = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(extended.updated == 2 and extended.removed == 0, "extended UID SEARCH results enumerate the same two bindings");
    remote.omit_all_search.store(true, .release);
    const fallback = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(fallback.updated == 2 and remote.uid_list_fetches.load(.acquire) == 1, "a nonempty mailbox with no SEARCH result falls back to a verified UID listing");
    remote.omit_uid_list.store(true, .release);
    if (native_neverest.imap.pullInbox(gpa, arena, io, config, name)) |_| return error.TestFailed else |err| try check(err == error.MissingSearchResponse, "an incomplete fallback listing must fail instead of authorizing deletions");
    try check((try producer.envelopes(arena, "inbox", 10, 0)).len == 2, "failed enumeration leaves existing messages intact");
    remote.omit_uid_list.store(false, .release);
    remote.omit_all_search.store(false, .release);

    // Reproduce legacy duplicate shadow bindings. Both share their exact
    // bodies with real remote placements; only one has matching local flags.
    {
        const db = try Db.open(io, arena, fixture.database, true);
        defer db.close();
        try db.exec("BEGIN IMMEDIATE;");
        errdefer db.rollback();
        for ([_][]const u8{ "native-first@example.invalid", "native-second@example.invalid" }, [_]i64{ 0, 4 }) |link, marks| {
            const seq = try scalarInt(db, "SELECT next_seq FROM store_meta WHERE id=1");
            try db.exec("UPDATE store_meta SET next_seq=next_seq+1 WHERE id=1");
            const shadow_link = try std.fmt.allocPrint(arena, "dup:{s}#legacy-shadow", .{link});
            try db.run("INSERT INTO items(collection,link_id,seq,flags_known,marks,keywords,object,sort_key,level) SELECT collection,?1,?2,1,?3,keywords,object,sort_key,level FROM items WHERE collection='native-search/imap/INBOX' AND link_id=?4", &.{ .{ .text = shadow_link }, .{ .integer = seq }, .{ .integer = marks }, .{ .text = link } });
            const item = db.lastRow();
            try db.run("INSERT INTO bindings(item,collection,source,handle,base_present,base_flags_known,shared_object) SELECT id,collection,'native-search/imap',char(1)||?1,1,0,object FROM items WHERE id=?2", &.{ .{ .text = shadow_link }, .{ .integer = item } });
            try db.run("UPDATE objects SET refcount=refcount+2 WHERE id=(SELECT object FROM items WHERE id=?1)", &.{.{ .integer = item }});
        }
        try db.exec("COMMIT;");
    }
    const reconciled = try native_neverest.sync(gpa, arena, io, config, name, .{});
    try check(reconciled.push.pending == 1 and remote.writes.load(.acquire) == 0, "an agreeing synthetic duplicate settles locally while the divergent shadow remains pending");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items WHERE link_id='dup:native-first@example.invalid#legacy-shadow' AND deleted=1 AND retained_at IS NOT NULL AND object IS NOT NULL AND NOT EXISTS(SELECT 1 FROM bindings WHERE item=items.id)") == 1, "the resolved shadow retains its body and retires only its synthetic binding");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='dup:native-second@example.invalid#legacy-shadow' AND i.deleted=0 AND i.marks=4 AND b.owes=1") == 1, "a shadow whose flags disagree with its real peer is not automatically discarded");
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "duplicate retirement keeps exact object reference counts");
    }
    pass("IMAP handles empty and extended searches, verifies fallback membership, preserves data after failed listings, and safely settles legacy duplicate shadows");
}

fn runNativeImapFlagsTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var remote = try fake_imap_write.Server.init(io);
    defer remote.deinit();
    var task = try Io.concurrent(io, fake_imap_write.Server.serve, .{&remote});
    defer task.cancel(io) catch {};
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    const name = "native-flags";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-flags]
        \\pimdir.root = {s}
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\
    , .{ try std.json.Stringify.valueAlloc(arena, fixture.store, .{}), remote.port() }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    for (0..10) |index| {
        _ = try remote.deliverExternal(.inbox, try std.fmt.allocPrint(arena, "From: fixture@example.invalid\r\nMessage-ID: <flags-{d}@example.invalid>\r\nSubject: Flags {d}\r\n\r\nBody\r\n", .{ index, index }));
    }
    const first = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(first.received == 12 and remote.body_reads.load(.acquire) == 12, "first synchronization hydrates the twelve new messages");
    const first_seq = try gmailSequence(producer, arena, "inbox", "Native first");
    _ = try producer.flag(arena, "inbox", &.{first_seq}, &.{"Flagged"}, .add);
    const pending = try queueSnapshot(&fixture, 1);
    try remote.setFlagsExternal(.inbox, 2, 1);
    const batch = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(batch.received == 0 and batch.updated == 12 and remote.flag_fetches.load(.acquire) == 1 and remote.flag_messages.load(.acquire) == 12 and remote.body_reads.load(.acquire) == 12, "one UID FETCH command refreshes twelve known messages without re-downloading any MIME bodies");
    for (try producer.envelopes(arena, "inbox", 20, 0)) |row| if (mem.eql(u8, row.subject, "Native second")) try check(hasFlag(row.flags, "\\Seen"), "batched flags reconcile a remote read state");
    try check(mem.eql(u8, pending, try queueSnapshot(&fixture, 1)), "batched receive leaves the producer queue untouched");

    remote.condstore.store(true, .release);
    _ = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    const full_count = remote.flag_fetches.load(.acquire);
    const unchanged = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(unchanged.updated == 0 and remote.flag_fetches.load(.acquire) == full_count, "unchanged HIGHESTMODSEQ avoids all message flag requests");
    try remote.setFlagsExternal(.inbox, 2, 5);
    try remote.removeExternal(.inbox, 3);
    _ = try remote.deliverExternal(.inbox, "From: fixture@example.invalid\r\nMessage-ID: <flags-new@example.invalid>\r\nSubject: Flags new\r\n\r\nBody\r\n");
    const observed_before = remote.flag_messages.load(.acquire);
    const delta = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(delta.received == 1 and delta.updated == 1 and delta.removed == 1 and remote.changed_fetches.load(.acquire) == 1 and remote.flag_fetches.load(.acquire) == full_count + 1 and remote.flag_messages.load(.acquire) == observed_before + 2, "CONDSTORE uses one changed-since command, sees a remote flag change, hydrates new mail and retires a missing UID");
    try check(mem.eql(u8, pending, try queueSnapshot(&fixture, 1)), "CONDSTORE receive still preserves a pending local flag");
    for (try producer.envelopes(arena, "inbox", 20, 0)) |row| if (mem.eql(u8, row.subject, "Native second")) try check(hasFlag(row.flags, "\\Seen") and hasFlag(row.flags, "\\Flagged"), "CONDSTORE imports the changed flags");

    try remote.setFlagsExternal(.inbox, 2, 0);
    remote.reject_changed_since.store(true, .release);
    const fallback = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(fallback.updated == 12 and remote.changed_fetches.load(.acquire) == 2 and remote.flag_fetches.load(.acquire) == full_count + 2, "a server refusing CHANGEDSINCE falls back to a batched flag listing");
    const db = try Db.open(io, arena, fixture.database, false);
    defer db.close();
    const checkpoint = try db.prepare("SELECT checkpoint FROM sources WHERE collection='native-flags/imap/INBOX'", &.{});
    defer checkpoint.close();
    try check(try checkpoint.next(), "IMAP source checkpoint exists");
    const cursor = try checkpoint.optionalBlob(arena, 0) orelse return error.TestFailed;
    try check(mem.readInt(u64, cursor[4..12], .little) == 0, "rejected incremental support cannot publish an optimistic modseq");
    pass("native IMAP batches known flags and uses CONDSTORE checkpoints for changed UIDs while preserving pending actions and reconciling deletion");
}

fn runNativeImapEpochTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var remote = try fake_imap_write.Server.init(io);
    defer remote.deinit();
    var task = try Io.concurrent(io, fake_imap_write.Server.serve, .{&remote});
    defer task.cancel(io) catch {};
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    const name = "native-epoch";
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-epoch]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\message.send.save-copy = false
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\
    , .{ quoted_store, remote.port() }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    const initial = try native_neverest.imap.pullAll(gpa, arena, io, config, name);
    try check(initial.received == 2, "initial epoch hydrates both messages");
    const initial_messages = try producer.envelopes(arena, "inbox", 10, 0);
    var first_seq: i64 = 0;
    var second_seq: i64 = 0;
    for (initial_messages) |message| {
        if (mem.eql(u8, message.subject, "Native first")) first_seq = try std.fmt.parseInt(i64, message.id, 10);
        if (mem.eql(u8, message.subject, "Native second")) second_seq = try std.fmt.parseInt(i64, message.id, 10);
    }
    try check(first_seq > 0 and second_seq > 0, "known public sequences before mailbox rebuild");
    _ = try producer.flag(arena, "inbox", &.{first_seq}, &.{"Flagged"}, .add);
    const applied = try native_neverest.queue.drainAccount(gpa, arena, io, config, name);
    try check(applied.applied == 1, "one changed local flag is applied but remains unpushed");
    _ = try producer.flag(arena, "inbox", &.{first_seq}, &.{"Seen"}, .add);
    _ = try producer.flag(arena, "inbox", &.{second_seq}, &.{"Seen"}, .add);
    const queued = try queueSnapshot(&fixture, 2);
    const original = "From: first@example.invalid\r\nMessage-ID: <native-first@example.invalid>\r\nSubject: Native first\r\n\r\nFirst body\r\n";
    const fresh = "From: new@example.invalid\r\nMessage-ID: <epoch-new@example.invalid>\r\nSubject: Reused UID\r\n\r\nNew body\r\n";
    try remote.replaceEpoch(.inbox, 2, &.{ .{ .uid = 12, .body = original, .flags = 2 }, .{ .uid = 1, .body = fresh } });
    remote.fail_fetch_uid.store(1, .release);
    if (native_neverest.imap.pullInbox(gpa, arena, io, config, name)) |_| return error.TestFailed else |_| {}
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        const cursor = try db.prepare("SELECT checkpoint FROM sources WHERE collection='native-epoch/imap/INBOX'", &.{});
        defer cursor.close();
        try check(try cursor.next(), "old epoch checkpoint still exists after interrupted scan");
        try check(mem.readInt(u32, ((try cursor.optionalBlob(arena, 0)) orelse return error.TestFailed)[0..4], .little) == 1, "interrupted rebuild leaves the old UIDVALIDITY intact");
        try check(try scalarInt(db, "SELECT count(*) FROM bindings WHERE collection='native-epoch/imap/INBOX' AND handle IN ('1','2')") == 2, "incomplete rebuild leaves both old bindings intact");
    }
    try check(mem.eql(u8, queued, try queueSnapshot(&fixture, 2)), "interrupted rebuild leaves the producer queue byte-for-byte unchanged");
    const rebuilt = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(rebuilt.received == 1 and rebuilt.updated == 1 and rebuilt.removed == 1, "complete rebuild rebinds exact content and receives unrelated reused UIDs");
    try check(remote.writes.load(.acquire) == 0 and mem.eql(u8, queued, try queueSnapshot(&fixture, 2)), "epoch recovery as receive-only never consumes or pushes local actions");
    const rows = try producer.envelopes(arena, "inbox", 10, 0);
    for (rows) |message| {
        if (mem.eql(u8, message.subject, "Native first")) {
            try check(try std.fmt.parseInt(i64, message.id, 10) == first_seq and hasFlag(message.flags, "\\Flagged") and hasFlag(message.flags, "\\Answered"), "unique content keeps the public sequence and merges remote flags with local changes");
        } else if (mem.eql(u8, message.subject, "Reused UID")) {
            try check(try std.fmt.parseInt(i64, message.id, 10) != first_seq and !hasFlag(message.flags, "\\Flagged"), "reused old UID cannot inherit the old message's flags or sequence");
        } else return error.TestFailed;
    }
    try check(rows.len == 2, "the removed remote message does not remain visible");
    const pushed = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(pushed.queue.applied == 2 and pushed.push.flags == 1 and pushed.push.pending == 0, "manual sync applies queued flags to the surviving message and acknowledges the disappeared one");
    try check(try remote.messageFlags(.inbox, 12) == 7 and try remote.messageFlags(.inbox, 1) == 0, "manual sync changes the rebound UID exclusively");
    _ = try producer.flag(arena, "inbox", &.{first_seq}, &.{"Seen"}, .remove);
    const before_twins = try queueSnapshot(&fixture, 1);
    const writes = remote.writes.load(.acquire);
    try remote.replaceEpoch(.inbox, 3, &.{ .{ .uid = 15, .body = original, .flags = 7 }, .{ .uid = 16, .body = original, .flags = 7 }, .{ .uid = 1, .body = fresh } });
    _ = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(mem.eql(u8, before_twins, try queueSnapshot(&fixture, 1)), "ambiguous duplicate recovery leaves the queued edit intact");
    const held = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(held.push.pending > 0 and remote.writes.load(.acquire) == writes, "an ambiguous identity produces a durable hold instead of a remote flag write");
    try check(try remote.messageFlags(.inbox, 15) == 7 and try remote.messageFlags(.inbox, 16) == 7, "neither identical twin receives the ambiguous local edit");
    // A second rebuild can reuse the same numeric handles yet again. The
    // old duplicate link keys cannot collide with fresh placement identities.
    try remote.replaceEpoch(.inbox, 4, &.{ .{ .uid = 15, .body = original, .flags = 7 }, .{ .uid = 16, .body = original, .flags = 7 }, .{ .uid = 1, .body = fresh } });
    _ = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM bindings WHERE collection='native-epoch/imap/INBOX' AND conflicted=1 AND substr(handle,1,1)=char(1)") == 1, "old ambiguous base and its local action remain held after another epoch");
        try check(try scalarInt(db, "SELECT count(*) FROM bindings WHERE collection='native-epoch/imap/INBOX' AND handle IN ('1','15','16') AND conflicted=0") == 3, "all current remote members have valid independent UIDs");
        try check(try scalarInt(db, "SELECT generation FROM collections WHERE id='native-epoch/imap/INBOX'") == 4, "generation advances only after completed epoch rebuilds");
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "epoch recovery preserves all body reference counts");
    }
    pass("native IMAP UIDVALIDITY recovery preserves exact identities and pending flags, survives interrupted scans, and holds ambiguous twins without stale UID writes");
}

fn smtpMessage(arena: Allocator, sequence: usize) ![]const u8 {
    return std.fmt.allocPrint(arena, "From: custom-sender@example.invalid\r\n" ++
        "To: recipient@example.invalid\r\nBcc:\r\n hidden@example.invalid\r\n" ++
        "Message-ID: <native-smtp-{d}@example.invalid>\r\nSubject: SMTP fixture {d}\r\n" ++
        "\r\n.\r\n..last\r\n", .{ sequence, sequence });
}

fn graphCursor(fixture: *const Fixture) ![]const u8 {
    const db = try Db.open(fixture.io, fixture.arena, fixture.database, false);
    defer db.close();
    const query = try db.prepare("SELECT checkpoint FROM sources WHERE collection='native-graph/msgraph-mail/收件箱'", &.{});
    defer query.close();
    try check(try query.next(), "Graph inbox source has a checkpoint");
    return (try query.optionalBlob(fixture.arena, 0)) orelse error.TestFailed;
}

fn contactCursor(fixture: *const Fixture) ![]const u8 {
    const db = try Db.open(fixture.io, fixture.arena, fixture.database, false);
    defer db.close();
    const query = try db.prepare("SELECT checkpoint FROM sources WHERE collection='native-graph/msgraph-contact/contacts'", &.{});
    defer query.close();
    try check(try query.next(), "Graph contacts have a checkpoint");
    return (try query.optionalBlob(fixture.arena, 0)) orelse error.TestFailed;
}

fn runGraphContactPull(gpa: Allocator, arena: Allocator, fixture: *const Fixture, config: native_neverest.Config, name: []const u8, options: native_neverest.graph.Options, state: *fake_graph.pim.State, queued: []const u8) !void {
    const first = (try native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)).contacts.?;
    try check(first.received == 3 and state.contact_reads.load(.acquire) == 3, "native contact pull reads paged default and nested contact folders");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM collections WHERE kind='text/vcard'") == 3, "native contact collections use upstream ids");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id JOIN summary_value v ON v.item=i.id WHERE i.link_id='uid-c1' AND s.uid='uid-c1' AND s.title='Ada Original' AND v.value='c1@example.invalid'") == 1, "stashed UID and vCard summary are available to Cairn");
    }
    const checkpoint = try contactCursor(fixture);
    state.phase.store(2, .release);
    state.fail_page.store(true, .release);
    if (native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.GraphServerFailure, "failed contacts delta page is reported");
    try check(mem.eql(u8, checkpoint, try contactCursor(fixture)) and state.contact_reads.load(.acquire) == 3, "partial contacts delta leaves the checkpoint and bodies untouched");
    const second = (try native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)).contacts.?;
    try check(second.updated == 1 and second.removed == 1 and state.contact_reads.load(.acquire) == 4, "incremental contacts delta updates and removes precisely one resource each");
    const later = try contactCursor(fixture);
    state.hostile.store(true, .release);
    if (native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.InvalidGraphLink, "contacts reject untrusted cursor origin");
    try check(mem.eql(u8, later, try contactCursor(fixture)), "hostile contacts link leaves checkpoint unchanged");
    state.expire.store(true, .release);
    const rebuilt = (try native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)).contacts.?;
    try check(rebuilt.received == 0 and rebuilt.removed == 0 and rebuilt.unchanged == 1 and state.initial_rounds.load(.acquire) == 2 and state.contact_reads.load(.acquire) == 4, "expired contacts cursor rebuilds without downloading unchanged bodies");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE i.deleted=0 AND s.component='contact'") == 2, "native contact membership after expiration");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE i.link_id='uid-c1' AND s.title='Ada Updated'") == 1, "contact edit updated existing placement");
    }
    try check(mem.eql(u8, queued, try queueSnapshot(fixture, 1)), "contact pull preserves pending mail queue byte for byte");
    pass("native Graph contact pull preserves vCard identity, handles pagination and deletion, retries expiry, and preserves pending mail operations");
}

fn graphSeriesBody(fixture: *const Fixture, producer: himalaya.Client) ![]const u8 {
    return pimBody(fixture, producer, "local-series");
}

fn pimBody(fixture: *const Fixture, producer: himalaya.Client, link: []const u8) ![]const u8 {
    const db = try Db.open(fixture.io, fixture.arena, fixture.database, false);
    defer db.close();
    const q = try db.prepare("SELECT o.hash FROM items i JOIN objects o ON o.id=i.object WHERE i.link_id=?1 AND i.deleted=0", &.{.{ .text = link }});
    defer q.close();
    try check(try q.next(), "PIM resource is stored as a hydrated placement");
    return producer.readObject(fixture.arena, try q.text(fixture.arena, 0));
}

fn runGraphCalendarPull(gpa: Allocator, arena: Allocator, fixture: *const Fixture, contacts_config: native_neverest.Config, name: []const u8, options: native_neverest.graph.Options, state: *fake_graph.pim.State, queued: []const u8) !void {
    var config = contacts_config;
    const calendar_config = "[accounts.native-graph]\nmsgraph.calendar = true\n";
    config.documents = try mem.concat(arena, []const u8, &.{ contacts_config.documents, &.{calendar_config} });
    const producer = try config.client(arena, fixture.io, name);
    const first = try native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options);
    try check(first.contacts != null and first.calendar.?.received == 5 and state.calendar_reads.load(.acquire) == 5 and state.instance_reads.load(.acquire) == 2, "one shared Graph configuration pulls contacts and both calendars including recurring instances");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM collections WHERE kind='text/calendar'") == 2, "paged Graph calendar listing declares both collections");
        try check(try scalarInt(db, "SELECT count(*) FROM collections WHERE id='native-graph/msgraph-calendar/primary' AND role='default'") == 1, "native Graph calendar retains default upstream role and collection id");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE i.link_id='local-series' AND s.uid='local-series' AND s.title='Weekly planning' AND s.dtstart='20261026T100000' AND s.dtstart_tzid='America/New_York' AND s.recurring=1 AND i.sort_key='2026-10-26T14:00:00Z'") == 1, "calendar summary preserves stashed UID, recurring wall time and UTC sort order");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE i.link_id='uid-all-day' AND s.dtstart='20261225' AND s.dtstart_value='date' AND s.dtend='20261226'") == 1, "all-day start/end are date values");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary_value v ON v.item=i.id WHERE i.link_id='local-series' AND v.value='attendee@example.invalid' AND v.role='attendee'") == 1, "calendar attendee is indexed for Cairn");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE s.component='event' AND i.deleted=0") == 5, "ordinary instances are not separate placements");
    }
    const first_body = try graphSeriesBody(fixture, producer);
    try check(mem.find(u8, first_body, "RECURRENCE-ID;TZID=America/New_York:20261102T100000") != null and mem.find(u8, first_body, "EXDATE;TZID=America/New_York:20261109T100000") != null and mem.find(u8, first_body, "SUMMARY:Moved first") != null, "series object contains event override, cancelled occurrence and original time zone");

    state.calendar_phase.store(2, .release);
    state.fail_calendar_page.store(true, .release);
    if (native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.GraphServerFailure, "failed calendar listing page stops synchronization");
    try check(state.calendar_reads.load(.acquire) == 5 and mem.eql(u8, first_body, try graphSeriesBody(fixture, producer)), "incomplete calendar listing cannot change membership or hydrate bodies");

    state.fail_instance_page.store(true, .release);
    if (native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.GraphServerFailure, "incomplete series instance listing stops projection");
    try check(mem.eql(u8, first_body, try graphSeriesBody(fixture, producer)), "failed exception page preserves the full previous series body");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE s.component='event' AND i.deleted=0") == 5, "no removals occur before a successful complete round");
    }

    const second = (try native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)).calendar.?;
    try check(second.received == 1 and second.updated == 1 and second.removed == 2 and second.unchanged == 2, "calendar round detects changed exception, new event, omitted event and event vanished while fetching");
    try check(state.calendar_reads.load(.acquire) == 9 and state.instance_reads.load(.acquire) == 6, "unchanged standalone events skip hydration while master exceptions are refreshed");
    const second_body = try graphSeriesBody(fixture, producer);
    try check(mem.find(u8, second_body, "SUMMARY:Moved twice") != null and mem.find(u8, second_body, "DTSTART;TZID=America/New_York:20261102T120000") != null, "exception changes with an unchanged master revision update the existing series object");

    state.hostile_calendar.store(true, .release);
    if (native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.InvalidGraphLink, "calendar nextLink cannot forward OAuth token to another origin");
    try check(mem.eql(u8, second_body, try graphSeriesBody(fixture, producer)), "rejected calendar page leaves stored event unchanged");
    const third = (try native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)).calendar.?;
    try check(third.updated == 0 and third.received == 0 and third.removed == 0 and third.unchanged == 4, "identical series projection remains stable across complete rounds");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE s.component='event' AND i.deleted=0") == 4, "final calendar membership matches both remote calendars");
        try check(try scalarInt(db, "SELECT count(*) FROM sources WHERE source='native-graph/msgraph-calendar' AND covered_at IS NOT NULL AND checkpoint IS NULL AND round_started_at IS NULL") == 2, "closed calendar snapshot coverage is compatible with upstream");
    }
    state.calendar_phase.store(3, .release);
    const fourth = (try native_neverest.graph_pim.pull(gpa, arena, fixture.io, config, name, options)).calendar.?;
    try check(fourth.collections_removed == 1 and fourth.collections_held == 0, "a clean calendar missing from a complete collection listing is retired");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM collections WHERE id='native-graph/msgraph-calendar/other'") == 0, "removed Graph calendar is gone from the collection list");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE s.component='event' AND i.deleted=0") == 3, "removed calendar no longer contributes event placements");
    }
    try check(mem.eql(u8, queued, try queueSnapshot(fixture, 1)), "calendar pull preserves pending mail queue byte for byte");
    pass("native Graph calendar pulls paginated calendars and series, projects all-day and zoned recurrence, handles exceptions, incomplete pages and deletion, and preserves pending mail operations");
}

fn runNativeGraphTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var state = try fake_graph.native.State.init(io);
    var pim_state: fake_graph.pim.State = .{};
    var remote = try fake_graph.Server.init(io, &tls);
    defer remote.deinit();
    remote.native_state = &state;
    remote.pim_state = &pim_state;
    var task = try Io.concurrent(io, fake_graph.Server.serve, .{ &remote, true });
    defer task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{
        .protocol = .plain,
        .host = .{ .bytes = "127.0.0.1" },
        .port = remote.proxy.socket.address.getPort(),
        .authorization = null,
        .supports_connect = true,
    };
    const options: native_neverest.graph.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const name = "native-graph";
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-graph]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\imap.server = "imaps://imap.example.invalid"
        \\imap.sasl.xoauth2.username = "fixture@example.invalid"
        \\imap.sasl.xoauth2.token.raw = "distinct-imap-token"
        \\msgraph.user-id = "me"
        \\msgraph.mail = true
        \\msgraph.contact = true
        \\msgraph.auth.token.command = ["/usr/bin/printf", "%s", "fake-graph-token"]
        \\msgraph.proxy.url = "http://127.0.0.1:{d}"
        \\msgraph.tls.cert = {s}
        \\
    , .{ quoted_store, remote.proxy.socket.address.getPort(), try std.json.Stringify.valueAlloc(arena, tls.ca_path, .{}) }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    try check(try native_neverest.checkAccount(gpa, arena, io, config, name, .{}) == 10, "Graph account check uses the configured HTTP proxy and trusted CA for mail and contact folders");
    try check(try native_neverest.declareAccount(gpa, arena, io, config, name, .{}) == 10, "Graph account declaration discovers all enabled collections through the shared configuration");
    try check(state.mime_reads.load(.acquire) == 0 and pim_state.contact_reads.load(.acquire) == 0, "Graph account declaration never fetches mail or contact content");
    const initial = try native_neverest.graph.pullInbox(gpa, arena, io, config, name, options);
    try check(initial.received == 2 and state.delta_initial.load(.acquire) == 1 and state.delta_pages.load(.acquire) == 1, "native Graph follows all pages of the localized inbox");
    try check(state.mime_reads.load(.acquire) == 2 and mem.startsWith(u8, try graphCursor(&fixture), "ids https://graph.microsoft.com/"), "native Graph hydrates bodies and writes the compatible ids cursor");
    const inbox = try producer.envelopes(arena, "inbox", 10, 0);
    try check(inbox.len == 2, "Himalaya reads the native Graph inbox");
    var first: i64 = 0;
    for (inbox) |row| {
        if (mem.eql(u8, row.subject, "Native Graph 1")) first = try std.fmt.parseInt(i64, row.id, 10);
    }
    try check(first > 0 and mem.find(u8, try producer.readMessage(arena, "inbox", first), "Native Graph body 1") != null, "Graph MIME body and public id are available to Himalaya");
    _ = try producer.flag(arena, "inbox", &.{first}, &.{"Flagged"}, .add);
    const before = try queueSnapshot(&fixture, 1);
    try runGraphContactPull(gpa, arena, &fixture, config, name, options, &pim_state, before);
    try runGraphCalendarPull(gpa, arena, &fixture, config, name, options, &pim_state, before);

    // Exercise an upstream summary cursor as well as the native ids cursor.
    {
        const db = try Db.open(io, arena, fixture.database, true);
        defer db.close();
        try db.exec("UPDATE sources SET checkpoint=CAST('summary '||substr(CAST(checkpoint AS TEXT),5) AS BLOB) WHERE collection='native-graph/msgraph-mail/收件箱';");
    }
    const previous_cursor = try graphCursor(&fixture);
    try state.externalSeen(1, true);
    _ = try state.deliver(fake_graph.native.fixtureBody(4));
    state.fail_next_page.store(true, .release);
    if (native_neverest.graph.pullInbox(gpa, arena, io, config, name, options)) |_| {
        return error.TestFailed;
    } else |err| try check(err == error.GraphServerFailure, "failed Graph page reports a retryable server error");
    try check(mem.eql(u8, previous_cursor, try graphCursor(&fixture)) and (try producer.envelopes(arena, "inbox", 10, 0)).len == 2, "failed Graph page does not advance the cursor or change membership");
    const incremental = try native_neverest.graph.pullInbox(gpa, arena, io, config, name, options);
    try check(incremental.received == 1 and incremental.updated == 1 and state.mime_reads.load(.acquire) == 3, "Graph incremental round hydrates only the new message and updates existing flags");
    try check(mem.startsWith(u8, try graphCursor(&fixture), "summary ") and mem.eql(u8, before, try queueSnapshot(&fixture, 1)), "Graph preserves a legacy summary cursor tag and every pending producer action");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE b.handle='m1' AND (i.marks&1)=1") == 1, "remote read flag lands independently of queued local flag");
    }
    try state.externalDelete(2);
    const deleted = try native_neverest.graph.pullInbox(gpa, arena, io, config, name, options);
    try check(deleted.removed == 1 and (try producer.envelopes(arena, "inbox", 10, 0)).len == 2, "explicit Graph deletion retires the correct placement");
    state.expire_next.store(true, .release);
    const rebuilt = try native_neverest.graph.pullInbox(gpa, arena, io, config, name, options);
    try check(rebuilt.received == 0 and rebuilt.removed == 0 and state.delta_initial.load(.acquire) == 2, "expired Graph cursor safely rebuilds the complete listing");
    try check(state.mime_reads.load(.acquire) == 3 and mem.startsWith(u8, try graphCursor(&fixture), "ids "), "cursor rebuild reuses hydrated bodies");

    const held_cursor = try graphCursor(&fixture);
    state.hostile_next.store(true, .release);
    if (native_neverest.graph.pullInbox(gpa, arena, io, config, name, options)) |_| {
        return error.TestFailed;
    } else |err| try check(err == error.InvalidGraphLink, "cross-origin delta page is rejected before forwarding OAuth token");
    try check(mem.eql(u8, held_cursor, try graphCursor(&fixture)), "invalid nextLink leaves the checkpoint unchanged");
    const all = try native_neverest.graph.pullAll(gpa, arena, io, config, name, options);
    try check(all.received == 1 and (try producer.envelopes(arena, "native-graph/msgraph-mail/A%2FB%25/子文件夹", 10, 0)).len == 1, "all-folder Graph pull traverses paged folders and escaped nested names");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 1)) and state.writes.load(.acquire) == 0 and remote.errors.load(.acquire) == 0, "Graph pull-only never performs a remote write or consumes the local queue");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM sources WHERE checkpoint IS NOT NULL AND source='native-graph/msgraph-mail'") == 7, "all seven Graph folder cursors are persisted");
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "Graph import and removal preserve object pins");
    }
    pass("native Graph shares Himalaya configuration, authenticates over HTTPS, follows persisted delta and folder pages, recovers cursor expiration, and preserves pending mail actions");

    const flagged = try native_neverest.graph.sync(gpa, arena, io, config, name, options);
    try check(flagged.queue.applied == 1 and flagged.push.flags == 1 and state.patches.load(.acquire) == 1, "full Graph sync applies the staged flag through a PATCH");
    const current = try producer.envelopes(arena, "inbox", 10, 0);
    var fourth: i64 = 0;
    for (current) |row| {
        if (mem.eql(u8, row.subject, "Native Graph 1")) try check(hasFlag(row.flags, "\\Seen") and hasFlag(row.flags, "\\Flagged"), "Graph merges remote read and local follow-up flags");
        if (mem.eql(u8, row.subject, "Native Graph 4")) fourth = try std.fmt.parseInt(i64, row.id, 10);
    }
    try check(fourth > 0, "second live Graph message has a stable public id");
    _ = try producer.refile(arena, "inbox", "sent", &.{first}, true);
    _ = try producer.refile(arena, "inbox", "archive", &.{first}, false);
    _ = try producer.delete(arena, "inbox", &.{fourth});
    _ = try producer.add(arena, "drafts", &.{"Draft"}, fake_graph.native.fixtureBody(5));
    const sent = try producer.send(arena, fake_graph.native.fixtureBody(6));
    try check(sent.copy and sent.copyRow == null, "Graph send uses the provider's automatic Sent Items filing");
    const changed = try native_neverest.graph.sync(gpa, arena, io, config, name, options);
    try check(changed.queue.applied == 4 and changed.send.sent == 1 and changed.push.created == 4 and changed.push.pending == 0, "native Graph full sync applies every queued mail action");
    try check(state.copies.load(.acquire) == 1 and state.moves.load(.acquire) == 2 and state.drafts.load(.acquire) == 1 and state.sends.load(.acquire) == 1, "Graph uses remote copy and move plus MIME draft creation and sendMail");
    try check(try state.count(.inbox) == 0 and try state.count(.sent) == 2 and try state.count(.archive) == 1 and try state.count(.trash) == 1 and try state.count(.drafts) == 1, "Graph remote folders reflect exact requested placements without duplicate sends");
    try check((try producer.showQueue(arena, sent.handle)).state == .applied, "Graph submission has a durable receipt");
    const writes = state.writes.load(.acquire);
    const repeat = try native_neverest.graph.sync(gpa, arena, io, config, name, options);
    try check(repeat.push.pending == 0 and state.writes.load(.acquire) == writes, "incremental Graph reconciliation after writes produces no duplicate remote writes");
    const original_drafts = try producer.envelopes(arena, "drafts", 10, 0);
    try check(original_drafts.len == 1, "locally created Graph draft has one placement");
    const draft_seq = try std.fmt.parseInt(i64, original_drafts[0].id, 10);
    try state.externalEditDraft("From: sender@example.invalid\r\nTo: fixture@example.invalid\r\nMessage-ID: <native-graph-5@example.invalid>\r\nSubject: Edited Graph draft\r\n\r\nDraft edited on another device\r\n");
    _ = try native_neverest.graph.pullAll(gpa, arena, io, config, name, options);
    const edited_drafts = try producer.envelopes(arena, "drafts", 10, 0);
    try check(edited_drafts.len == 1 and mem.eql(u8, edited_drafts[0].id, original_drafts[0].id) and mem.eql(u8, edited_drafts[0].subject, "Edited Graph draft"), "remote draft edits preserve the original local public id");
    try check(mem.find(u8, try producer.readMessage(arena, "drafts", draft_seq), "Draft edited on another device") != null and state.writes.load(.acquire) == writes, "uncontested Graph draft updates update local MIME without remote writes");
    const trash = try producer.envelopes(arena, "trash", 10, 0);
    try check(trash.len == 1, "Graph trash contains the moved message");
    _ = try producer.delete(arena, "trash", &.{try std.fmt.parseInt(i64, trash[0].id, 10)});
    const removed = try native_neverest.graph.sync(gpa, arena, io, config, name, options);
    try check(removed.push.removed == 1 and state.deletes.load(.acquire) == 1 and try state.count(.trash) == 0, "native Graph removes a message from Trash");

    const nested = try producer.envelopes(arena, "native-graph/msgraph-mail/A%2FB%25/子文件夹", 10, 0);
    const nested_seq = try std.fmt.parseInt(i64, nested[0].id, 10);
    _ = try producer.refile(arena, "native-graph/msgraph-mail/A%2FB%25/子文件夹", "archive", &.{nested_seq}, true);
    state.lose_create_reply.store(true, .release);
    const uncertain_copy = try native_neverest.graph.sync(gpa, arena, io, config, name, options);
    try check(uncertain_copy.push.pending == 1 and try state.count(.archive) == 2 and state.copies.load(.acquire) == 2, "Graph copy accepted without its response remains durably pending");
    const copy_recovery = try native_neverest.graph.sync(gpa, arena, io, config, name, options);
    try check(copy_recovery.push.pending == 0 and state.copies.load(.acquire) == 2 and try state.count(.archive) == 2, "Graph delta discovers an accepted copy and never replays it");
    _ = try producer.flag(arena, "native-graph/msgraph-mail/A%2FB%25/子文件夹", &.{nested_seq}, &.{"Flagged"}, .add);
    const retry = try producer.send(arena, fake_graph.native.fixtureBody(7));
    state.send_status.store(429, .release);
    const throttled = try native_neverest.graph.drainIntents(gpa, arena, io, config, name, options);
    try check(throttled.retryable == 1 and (try producer.showQueue(arena, retry.handle)).state == .pending, "Graph throttled send remains retryable");
    state.send_status.store(202, .release);
    try check((try native_neverest.graph.drainIntents(gpa, arena, io, config, name, options)).sent == 1 and state.sends.load(.acquire) == 2, "Graph retries a definitive temporary refusal exactly once");
    const refused = try producer.send(arena, fake_graph.native.fixtureBody(8));
    state.send_status.store(400, .release);
    try check((try native_neverest.graph.drainIntents(gpa, arena, io, config, name, options)).parked == 1 and (try producer.showQueue(arena, refused.handle)).state == .parked, "Graph definitive send refusal parks the submit intent");
    const uncertain = try producer.send(arena, fake_graph.native.fixtureBody(9));
    state.send_status.store(202, .release);
    state.lose_send_reply.store(true, .release);
    const lost = try native_neverest.graph.drainIntents(gpa, arena, io, config, name, options);
    try check(lost.unconfirmed == 1 and (try producer.showQueue(arena, uncertain.handle)).state == .unconfirmed and state.sends.load(.acquire) == 3, "Graph lost accepted submission is durably unconfirmed");
    const pending = try queueSnapshot(&fixture, 3);
    _ = try native_neverest.graph.drainIntents(gpa, arena, io, config, name, options);
    _ = try native_neverest.graph.pullAll(gpa, arena, io, config, name, options);
    try check(mem.eql(u8, pending, try queueSnapshot(&fixture, 3)) and state.sends.load(.acquire) == 3, "intent-only and pull-only preserve unrelated, refused and unconfirmed actions");
    const final_db = try Db.open(io, arena, fixture.database, false);
    defer final_db.close();
    try check(try scalarInt(final_db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "Graph writes, receipts and unconfirmed sends preserve exact object pins");
    try check(remote.errors.load(.acquire) == 0, "all native Graph requests match the fixture protocol");
    pass("native Graph full sync pushes flags, copies, moves, drafts and deletions, and handles accepted, refused, throttled and unconfirmed submissions");
}

fn runNativeSmtpTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var imap = try fake_imap_write.Server.init(io);
    defer imap.deinit();
    var imap_task = try Io.concurrent(io, fake_imap_write.Server.serve, .{&imap});
    defer imap_task.cancel(io) catch {};
    var smtp = try fake_smtp.Server.init(io);
    defer smtp.deinit();
    var smtp_task = try Io.concurrent(io, fake_smtp.Server.serve, .{&smtp});
    defer smtp_task.cancel(io) catch {};
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    const name = "native-smtp";
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    const common = try std.fmt.allocPrint(arena,
        \\[accounts.native-smtp]
        \\default = true
        \\pimdir.root = {s}
        \\email = "custom-sender@example.invalid"
        \\message.send.save-copy = true
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\smtp.server = "smtp://127.0.0.1:{d}"
        \\smtp.starttls = false
        \\
    , .{ quoted_store, imap.port(), smtp.port() });
    try fixture.write("config/cairn/himalaya/config.toml", try mem.concat(arena, u8, &.{
        common,
        "smtp.sasl.plain.username = \"fixture@example.invalid\"\nsmtp.sasl.plain.password.raw = \"fake-password\"\n",
    }));
    const home = try fixture.path("home");
    const xdg = try fixture.path("config");
    var config = try native_neverest.Config.load(arena, io, &.{}, home, xdg);
    const producer = try config.client(arena, io, name);
    _ = try native_neverest.imap.sync(gpa, arena, io, config, name);

    const first = try producer.send(arena, try smtpMessage(arena, 1));
    try check(first.copy and first.copyRow == null, "native SMTP declares submit and deferred copy capabilities");
    const before = try queueSnapshot(&fixture, 1);
    _ = try native_neverest.imap.pullInbox(gpa, arena, io, config, name);
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 1)) and smtp.handovers.load(.acquire) == 0, "pull-only does not send or apply the submit queue");
    const first_pass = try native_neverest.imap.sync(gpa, arena, io, config, name);
    if (first_pass.send.sent != 1 or first_pass.queue.applied != 1) {
        std.log.err("SMTP first pass: {any}, queue: {any}", .{ first_pass, try producer.queueList(arena, null) });
    }
    try check(first_pass.send.sent == 1 and first_pass.queue.applied == 1, "successful native SMTP submission queues and applies one sent copy");
    try check(smtp.accepted.load(.acquire) == 1 and try imap.count(.sent) == 1, "one delivered message and exactly one remote sent copy");
    try check((try producer.showQueue(arena, first.handle)).state == .applied, "submitted intent has a durable receipt");

    // Switch to the same shared OAuth credential form used by IMAP, but
    // independently resolve the SMTP token command.
    try fixture.replace("config/cairn/himalaya/config.toml", try mem.concat(arena, u8, &.{
        common,
        "smtp.sasl.xoauth2.username = \"fixture@example.invalid\"\nsmtp.sasl.xoauth2.token.command = [\"/usr/bin/printf\", \"%s\", \"fixture-oauth-token\"]\n",
    }));
    config = try native_neverest.Config.load(arena, io, &.{}, home, xdg);
    const retry = try producer.send(arena, try smtpMessage(arena, 2));
    smtp.setMode(.defer_body);
    const deferred = try native_neverest.smtp.drainAccount(gpa, arena, io, config, name);
    try check(deferred.retryable == 1 and deferred.sent == 0, "definitive SMTP 451 clears the handover mark for retry");
    try check((try producer.queueRow(arena, retry.handle)).attempts == 1 and (try producer.showQueue(arena, retry.handle)).state == .pending, "a temporary rejection stays pending");
    try check(try imap.count(.sent) == 1 and smtp.accepted.load(.acquire) == 1, "temporarily rejected message creates no copy");
    smtp.setMode(.accept);
    const retried = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(retried.send.sent == 1 and smtp.accepted.load(.acquire) == 2 and try imap.count(.sent) == 2, "OAuth retry delivers and files one copy");

    const rejected = try producer.send(arena, try smtpMessage(arena, 3));
    smtp.setMode(.reject_body);
    const refused = try native_neverest.smtp.drainAccount(gpa, arena, io, config, name);
    try check(refused.parked == 1 and (try producer.showQueue(arena, rejected.handle)).state == .parked, "permanent SMTP DATA refusal parks the intent");
    const partial = try producer.send(arena, try smtpMessage(arena, 4));
    smtp.setMode(.reject_recipient);
    const handovers = smtp.handovers.load(.acquire);
    const refuse_recipient = try native_neverest.smtp.drainAccount(gpa, arena, io, config, name);
    try check(refuse_recipient.parked == 1 and (try producer.showQueue(arena, partial.handle)).state == .parked and smtp.handovers.load(.acquire) == handovers, "partial recipient rejection never sends the body");

    const uncertain = try producer.send(arena, try smtpMessage(arena, 5));
    smtp.setMode(.lose_reply);
    const lost = try native_neverest.smtp.drainAccount(gpa, arena, io, config, name);
    try check(lost.unconfirmed == 1 and (try producer.showQueue(arena, uncertain.handle)).state == .unconfirmed, "accepted SMTP body without final response remains unconfirmed");
    try check(smtp.accepted.load(.acquire) == 3 and try imap.count(.sent) == 2, "ambiguous submission is not filed as confirmed");
    const snapshot = try queueSnapshot(&fixture, 3);
    smtp.setMode(.accept);
    const repeated = try native_neverest.imap.sync(gpa, arena, io, config, name);
    try check(repeated.send.sent == 0 and smtp.accepted.load(.acquire) == 3 and mem.eql(u8, snapshot, try queueSnapshot(&fixture, 3)), "repeat sync neither resends nor consumes parked and unconfirmed submissions");
    try check(smtp.plain_auth.load(.acquire) == 1 and smtp.oauth_auth.load(.acquire) == 5 and smtp.errors.load(.acquire) == 0, "SMTP fixture validates credentials, custom envelope sender, Bcc privacy and dot stuffing");
    const db = try Db.open(io, arena, fixture.database, false);
    defer db.close();
    try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "native SMTP receipts and copies preserve exact object reference counts");
    pass("native SMTP uses shared credentials and custom sender, strips Bcc, files confirmed copies, retries definitive transient refusals, and prevents duplicate unconfirmed sends");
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
    try fixture.dir.deleteFile(io, "config/cairn/carillon/config.toml");

    var backend = try Backend.start(&fixture, server, imap_account);
    defer backend.deinit();
    errdefer backend.report();
    const api = backend.api;
    try api.waitHealth();
    const accounts = try api.json(struct { accounts: []const struct { name: []const u8 } }, .GET, "/accounts", null);
    try check(accounts.accounts.len == 1 and mem.eql(u8, accounts.accounts[0].name, imap_account), "background test sees only the fake IMAP account");
    const first = try findEmail(try waitInbox(api, 1), "Watcher message 1");
    try check(remote.idle_rounds.load(.acquire) > 0, "native watcher entered IMAP IDLE using the shared named source configuration");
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
    var outlook_imap = try fake_imap.Server.init(io);
    defer outlook_imap.deinit();
    outlook_imap.oauth_token = "fake-outlook-imap-token";
    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, fake_graph.Server.serve, .{ &graph, false });
    try tasks.concurrent(io, fake_graph.Server.serve, .{ &graph, true });
    try tasks.concurrent(io, fake_imap.Server.serve, .{&imap});
    try tasks.concurrent(io, fake_imap.Server.serve, .{&outlook_imap});
    try fixture.configureMulti(imap.port(), outlook_imap.port(), &graph, tls.ca_path);
    var backend = try Backend.start(&fixture, server, account);
    defer backend.deinit();
    errdefer backend.report();
    const api = backend.api;
    try api.waitHealth();
    const graph_inbox = try api.mailboxPath(prefix ++ "/emails", .inbox);
    const first_graph = try findEmail(try waitMailbox(api, graph_inbox, 1), "Graph message 1");
    const first_imap = try findEmail(try waitInbox(api, 1), "Watcher message 1");
    try check(graph.watch_polls.load(.acquire) == 0 and graph.sync_reads.load(.acquire) > 0, "Neverest syncs Graph without Graph polling");
    try check(outlook_imap.authentications.load(.acquire) > 0 and outlook_imap.idle_rounds.load(.acquire) > 0, "Outlook authenticates with its IMAP token and enters IDLE");
    try check(imap.idle_rounds.load(.acquire) > 0, "both accounts use IMAP IDLE");
    for ([_][]const u8{ prefix, imap_prefix }, [_]Email{ first_graph, first_imap }, [_][]const u8{ Mailbox.inbox.name(), "INBOX" }) |account_path, first, mailbox| {
        const update = try api.json(Ok, .POST, try std.fmt.allocPrint(arena, "{s}/emails/{d}/flags", .{ account_path, first.id }), try std.json.Stringify.valueAlloc(arena, .{ .mailbox = mailbox, .add = &.{"\\Seen"}, .remove = &.{} }, .{}));
        try check(update.ok, "stage a local flag on both accounts");
    }
    const before = try queueSnapshot(&fixture, 2);
    // Observe multiple IDLE renewals with unchanged remote mailboxes. A
    // protocol keepalive must not reconnect or start a Neverest pull.
    const graph_reads = graph.sync_reads.load(.acquire);
    const imap_connections = imap.connections.load(.acquire);
    const outlook_connections = outlook_imap.connections.load(.acquire);
    const imap_rounds = imap.idle_rounds.load(.acquire);
    const outlook_rounds = outlook_imap.idle_rounds.load(.acquire);
    for (0..100) |_| {
        if (imap.idle_rounds.load(.acquire) >= imap_rounds + 2 and outlook_imap.idle_rounds.load(.acquire) >= outlook_rounds + 2) break;
        try Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    try check(imap.idle_rounds.load(.acquire) >= imap_rounds + 2 and outlook_imap.idle_rounds.load(.acquire) >= outlook_rounds + 2, "both watchers renew IDLE while inactive");
    try check(graph.sync_reads.load(.acquire) == graph_reads and imap.connections.load(.acquire) == imap_connections and outlook_imap.connections.load(.acquire) == outlook_connections, "idle renewal did not start a remote pull or reconnect");
    try check(graph.watch_polls.load(.acquire) == 0 and outlook_imap.polls.load(.acquire) == 0, "no Graph or IMAP polling during idle renewals");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 2)), "idle renewal preserves queued operations");
    pass("unchanged remote mailboxes renew IMAP IDLE without initiating a pull");
    graph.deliver();
    outlook_imap.deliver();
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
    try check(graph.watch_polls.load(.acquire) == 0 and outlook_imap.polls.load(.acquire) == 0, "Outlook receives arrivals through IDLE without Graph or IMAP polling");
    try check(outlook_imap.writes.load(.acquire) == 0, "Outlook IMAP watcher did not write to the mailbox");
    pass("both accounts use IMAP IDLE; Outlook syncs through real Graph without polling, preserving both queues");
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
    const db = try Db.open(init.io, init.arena.allocator(), database, true);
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
            const gate = try Db.open(fixture.io, arena, fixture.database, true);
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
    const db = try Db.open(fixture.io, arena, fixture.database, false);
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
        const reopened = try Db.open(fixture.io, arena, fixture.database, false);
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
    const recovered = try Db.open(fixture.io, arena, fixture.database, false);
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

fn newTestRoot(arena: Allocator, io: Io) ![]const u8 {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const root = try std.fmt.allocPrint(arena, "/tmp/cairn-isolated-e2e-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try Io.Dir.createDirAbsolute(io, root, private_dir);
    return root;
}

fn googleCursor(fixture: *const Fixture, collection: []const u8) ![]const u8 {
    const db = try Db.open(fixture.io, fixture.arena, fixture.database, false);
    defer db.close();
    const q = try db.prepare("SELECT checkpoint FROM sources WHERE collection=?1", &.{.{ .text = collection }});
    defer q.close();
    try check(try q.next(), "Google collection has coverage");
    return (try q.optionalBlob(fixture.arena, 0)) orelse error.TestFailed;
}

fn gmailSequence(producer: himalaya.Client, arena: Allocator, collection: []const u8, subject: []const u8) !i64 {
    for (try producer.envelopes(arena, collection, 20, 0)) |item| {
        if (mem.eql(u8, item.subject, subject)) return std.fmt.parseInt(i64, item.id, 10);
    }
    return error.TestFailed;
}

fn runNativeHttpScopeTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var graph_state = try fake_graph.native.State.init(io);
    var gmail_state = try fake_graph.gmail.State.init(io);
    const graph_old = try graph_state.deliver(ScopeMessages.old);
    const graph_before = try graph_state.deliver(ScopeMessages.before);
    const graph_exact = try graph_state.deliver(ScopeMessages.exact);
    _ = try graph_state.deliver(ScopeMessages.undated);
    const gmail_old = try gmail_state.deliverRaw(ScopeMessages.old);
    const gmail_before = try gmail_state.deliverRaw(ScopeMessages.before);
    const gmail_exact = try gmail_state.deliverRaw(ScopeMessages.exact);
    _ = try gmail_state.deliverRaw(ScopeMessages.undated);
    var remote = try fake_graph.Server.init(io, &tls);
    defer remote.deinit();
    remote.native_state = &graph_state;
    remote.gmail_state = &gmail_state;
    var task = try Io.concurrent(io, fake_graph.Server.serve, .{ &remote, true });
    defer task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{ .protocol = .plain, .host = .{ .bytes = "127.0.0.1" }, .port = remote.proxy.socket.address.getPort(), .authorization = null, .supports_connect = true };
    const options: native_neverest.remote_http.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.scope-graph]
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\mail.filter.since = "{s}"
        \\msgraph.mail = true
        \\msgraph.auth.token.raw = "fake-graph-token"
        \\[accounts.scope-gmail]
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\mail.filter.since = "{s}"
        \\gmail.auth.token.raw = "fake-gmail-token"
        \\gmail.units-per-minute = 12000
        \\
    , .{ quoted_store, ScopeMessages.floor, quoted_store, ScopeMessages.floor }));
    const scoped = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const wider = try scopeConfig(arena, try scopeConfig(arena, scoped, "scope-graph", ScopeMessages.wider), "scope-gmail", ScopeMessages.wider);
    const graph_producer = try scoped.client(arena, io, "scope-graph");
    const gmail_producer = try scoped.client(arena, io, "scope-gmail");
    const graph_first = try native_neverest.graph.pullAll(gpa, arena, io, scoped, "scope-graph", options);
    const gmail_first = try native_neverest.gmail.pullAll(gpa, arena, io, scoped, "scope-gmail", options);
    try check(graph_first.received == 5 and graph_state.mime_reads.load(.acquire) == 5 and graph_state.date_reads.load(.acquire) == 7, "Graph reads exact internet Date headers but never downloads old MIME outside the scope");
    try check(gmail_first.received == 7 and gmail_state.raw_reads.load(.acquire) == 6 and gmail_state.date_reads.load(.acquire) == 8, "Gmail shares Date-header observations across labels and fetches raw MIME only in scope");
    for ([_]himalaya.Client{ graph_producer, gmail_producer }) |producer| {
        try check(try subjectPresent(producer, arena, "inbox", "Scope exact") and try subjectPresent(producer, arena, "inbox", "Scope undated") and !try subjectPresent(producer, arena, "inbox", "Scope before") and !try subjectPresent(producer, arena, "inbox", "Scope old"), "HTTPS connectors compare the same RFC 5322 Date and inclusive UTC boundary as IMAP");
    }
    try scopeCoverage(&fixture, "scope-graph/msgraph-mail/收件箱", ScopeMessages.floor);
    try scopeCoverage(&fixture, "scope-gmail/gmail/INBOX", ScopeMessages.floor);
    const graph_widened = try native_neverest.graph.pullAll(gpa, arena, io, wider, "scope-graph", options);
    const gmail_widened = try native_neverest.gmail.pullAll(gpa, arena, io, wider, "scope-gmail", options);
    try check(graph_widened.received == 2 and graph_state.mime_reads.load(.acquire) == 7 and gmail_widened.received == 2 and gmail_state.raw_reads.load(.acquire) == 8, "widening beyond coverage rebuilds the HTTPS membership and imports newly included old mail");

    const graph_lists = graph_state.delta_initial.load(.acquire);
    const gmail_lists = gmail_state.lists.load(.acquire);
    _ = try native_neverest.graph.pullAll(gpa, arena, io, scoped, "scope-graph", options);
    _ = try native_neverest.gmail.pullAll(gpa, arena, io, scoped, "scope-gmail", options);
    try check(graph_state.delta_initial.load(.acquire) == graph_lists and gmail_state.lists.load(.acquire) == gmail_lists, "narrowing a coverage keeps valid Graph delta and Gmail history cursors instead of repeating a whole-folder scan");
    try scopeCoverage(&fixture, "scope-graph/msgraph-mail/收件箱", ScopeMessages.floor);
    try scopeCoverage(&fixture, "scope-gmail/gmail/INBOX", ScopeMessages.floor);

    try graph_state.externalDelete(graph_old);
    try graph_state.externalDelete(graph_exact);
    graph_state.expire_next.store(true, .release);
    try gmail_state.removeExternally(gmail_old, null);
    try gmail_state.removeExternally(gmail_exact, null);
    try gmail_state.expireHistory();
    const graph_rebuilt = try native_neverest.graph.pullInbox(gpa, arena, io, scoped, "scope-graph", options);
    const gmail_rebuilt = try native_neverest.gmail.pullInbox(gpa, arena, io, scoped, "scope-gmail", options);
    try check(graph_rebuilt.removed == 1 and gmail_rebuilt.removed == 1 and graph_state.mime_reads.load(.acquire) == 7 and gmail_state.raw_reads.load(.acquire) == 8, "expired HTTPS cursors rebuild scope coverage without re-downloading known bodies or inferring old absences");
    for ([_]himalaya.Client{ graph_producer, gmail_producer }) |producer| {
        try check(try subjectPresent(producer, arena, "inbox", "Scope old") and !try subjectPresent(producer, arena, "inbox", "Scope exact"), "narrowed complete HTTPS listings preserve the out-of-scope old placement");
    }
    try graph_state.externalDelete(graph_before);
    graph_state.full_tombstone.store(graph_before, .release);
    graph_state.expire_next.store(true, .release);
    try gmail_state.removeExternally(gmail_before, null);
    const graph_removed = try native_neverest.graph.pullInbox(gpa, arena, io, scoped, "scope-graph", options);
    graph_state.full_tombstone.store(0, .release);
    const gmail_removed = try native_neverest.gmail.pullInbox(gpa, arena, io, scoped, "scope-gmail", options);
    try check(graph_removed.removed == 1 and gmail_removed.removed == 1, "explicit Graph full-round and Gmail delta removal notices settle known identities outside the narrowed Date scope");

    _ = try graph_producer.add(arena, "drafts", &.{"Draft"}, ScopeMessages.draft);
    _ = try gmail_producer.add(arena, "drafts", &.{}, ScopeMessages.draft);
    const pending = try queueSnapshot(&fixture, 2);
    _ = try graph_state.deliver(ScopeMessages.fresh);
    _ = try gmail_state.deliverRaw(ScopeMessages.fresh);
    const graph_arrival = try native_neverest.graph.pullInbox(gpa, arena, io, scoped, "scope-graph", options);
    const gmail_arrival = try native_neverest.gmail.pullInbox(gpa, arena, io, scoped, "scope-gmail", options);
    try check(graph_arrival.received == 1 and gmail_arrival.received == 1 and mem.eql(u8, pending, try queueSnapshot(&fixture, 2)) and graph_state.writes.load(.acquire) == 0 and gmail_state.writes.load(.acquire) == 0, "date-scoped HTTPS receiving accepts new mail while both fake accounts' producer queues remain byte-for-byte pending");
    const graph_waiting = try native_neverest.sync(gpa, arena, io, scoped, "scope-graph", options);
    const gmail_waiting = try native_neverest.sync(gpa, arena, io, scoped, "scope-gmail", options);
    try check(graph_waiting.queue.applied == 1 and graph_waiting.push.pending == 1 and gmail_waiting.queue.applied == 1 and gmail_waiting.push.pending == 1 and graph_state.drafts.load(.acquire) == 0 and gmail_state.imports.load(.acquire) == 0, "Graph and Gmail retain an older originless creation until a round covers its Date");
    const graph_resumed = try native_neverest.sync(gpa, arena, io, wider, "scope-graph", options);
    const gmail_resumed = try native_neverest.sync(gpa, arena, io, wider, "scope-gmail", options);
    try check(graph_resumed.pull.removed == 1 and graph_resumed.push.created == 1 and gmail_resumed.pull.removed == 1 and gmail_resumed.push.created == 1 and graph_state.drafts.load(.acquire) == 1 and gmail_state.imports.load(.acquire) == 1, "expanded HTTPS coverage retires the previously protected old absence and delivers the local draft");
    const gmail_draft_id = blk: {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        const query = try db.prepare("SELECT b.handle FROM bindings b JOIN items i ON i.id=b.item WHERE b.collection='scope-gmail/gmail/DRAFT' AND i.link_id='scope-draft@example.invalid' AND b.base_present=1", &.{});
        defer query.close();
        try check(try query.next(), "confirmed Gmail draft has its provider identity");
        const handle = try query.text(arena, 0);
        try check(mem.startsWith(u8, handle, "g"), "fixture Gmail ID shape");
        break :blk try std.fmt.parseInt(u32, handle[1..], 10);
    };
    try gmail_state.expireHistory();
    gmail_state.disappear_on_read.store(gmail_draft_id, .release);
    const vanished_draft = try native_neverest.gmail.pullAll(gpa, arena, io, scoped, "scope-gmail", options);
    try check(vanished_draft.removed == 1 and !try subjectPresent(gmail_producer, arena, "drafts", "Scope old draft"), "a Gmail message explicitly vanishing after full enumeration is removed even when its Date is outside coverage");
    try check(remote.errors.load(.acquire) == 0, "scoped Graph and Gmail requests use only the authenticated fake HTTPS service");
    pass("native Graph and Gmail date scopes use RFC 5322 metadata, preserve out-of-scope mail and queues, reuse narrower cursors, and recover widened coverage");
}

fn runNativeGmailTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var state = try fake_graph.gmail.State.init(io);
    var remote = try fake_graph.Server.init(io, &tls);
    defer remote.deinit();
    remote.gmail_state = &state;
    var task = try Io.concurrent(io, fake_graph.Server.serve, .{ &remote, true });
    defer task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{ .protocol = .plain, .host = .{ .bytes = "127.0.0.1" }, .port = remote.proxy.socket.address.getPort(), .authorization = null, .supports_connect = true };
    const options: native_neverest.remote_http.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const name = "native-gmail-api";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-gmail-api]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\gmail.user-id = "me"
        \\gmail.auth.token.command = ["/usr/bin/printf", "%s", "fake-gmail-token"]
        \\gmail.units-per-minute = 12000
        \\
    , .{try std.json.Stringify.valueAlloc(arena, fixture.store, .{})}));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const producer = try config.client(arena, io, name);
    const accounts = try native_neverest.accountList(arena, config);
    try check(accounts.len == 1 and accounts[0].backends.len == 1 and mem.eql(u8, accounts[0].backends[0], "gmail"), "native account listing selects Gmail REST from the shared config");
    try check(try native_neverest.declareAccount(gpa, arena, io, config, name, options) == 7 and state.raw_reads.load(.acquire) == 0, "Gmail probe declares user labels and five system collections without reading messages");
    const first = try native_neverest.gmail.pullAll(gpa, arena, io, config, name, options);
    try check(first.received == 5 and state.raw_reads.load(.acquire) == 4, "Gmail downloads each distinct MIME body once across label placements");
    const work = "native-gmail-api/gmail/Projects/Quarter";
    const inbox = try producer.envelopes(arena, "inbox", 10, 0);
    try check(inbox.len == 2 and (try producer.envelopes(arena, work, 10, 0)).len == 2 and (try producer.envelopes(arena, "trash", 10, 0)).len == 1, "Gmail preserves upstream collection IDs and excludes trash from ordinary labels");
    var queued_seq: i64 = 0;
    for (inbox) |item| if (mem.eql(u8, item.subject, "Gmail fixture 2")) {
        queued_seq = try std.fmt.parseInt(i64, item.id, 10);
        break;
    };
    try check(queued_seq != 0, "local queue target exists");
    _ = try producer.flag(arena, "inbox", &.{queued_seq}, &.{"Flagged"}, .add);
    const pending = try queueSnapshot(&fixture, 1);
    const lists = state.lists.load(.acquire);
    try state.flagsExternally(1);
    const delivered = try state.deliver();
    const delta = try native_neverest.gmail.pullAll(gpa, arena, io, config, name, options);
    try check(delta.received == 1 and state.lists.load(.acquire) == lists and state.raw_reads.load(.acquire) == 5 and state.history_reads.load(.acquire) == 2, "one paginated mailbox history serves all labels and hydrates only the newly arrived message");
    const changed = try producer.envelopes(arena, work, 10, 0);
    for (changed) |item| if (mem.eql(u8, item.subject, "Gmail fixture 1")) {
        try check(hasFlag(item.flags, "\\Seen") and hasFlag(item.flags, "\\Flagged") and hasFlag(item.flags, "$Important"), "Gmail label projections share remote read, starred and important state");
    };
    try check(mem.eql(u8, pending, try queueSnapshot(&fixture, 1)) and state.writes.load(.acquire) == 0, "Gmail automatic receiving preserves the entire local queue and avoids remote writes");
    try state.removeExternally(1, .INBOX);
    try state.removeExternally(delivered, null);
    const removed = try native_neverest.gmail.pullInbox(gpa, arena, io, config, name, options);
    try check(removed.removed == 2 and (try producer.envelopes(arena, "inbox", 10, 0)).len == 1 and (try producer.envelopes(arena, work, 10, 0)).len == 2, "Gmail history distinguishes removal from one label and permanent deletion");
    try state.expireHistory();
    const before_rebuild = state.raw_reads.load(.acquire);
    _ = try native_neverest.gmail.pullAll(gpa, arena, io, config, name, options);
    try check(state.lists.load(.acquire) > lists and state.raw_reads.load(.acquire) == before_rebuild and mem.eql(u8, pending, try queueSnapshot(&fixture, 1)), "expired Gmail history rebuilds memberships without re-downloading or changing the queued action");
    const cursor = try googleCursor(&fixture, "native-gmail-api/gmail/INBOX");
    try check(cursor.len > 0 and (std.fmt.parseInt(u64, cursor, 10) catch 0) > 100, "Gmail stores the compatible decimal history checkpoint");

    var read_only = config;
    read_only.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{"[accounts.native-gmail-api]\ngmail.flag.update=false\n"} });
    const restricted = try native_neverest.sync(gpa, arena, io, read_only, name, options);
    try check(restricted.queue.applied == 0 and state.writes.load(.acquire) == 0 and mem.eql(u8, pending, try queueSnapshot(&fixture, 1)), "Gmail honors an existing flag permission without consuming or parking pending edits");
    const flagged = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(flagged.queue.applied == 1 and flagged.push.flags == 1 and try state.hasLabel(2, .STARRED), "manual Gmail sync consumes the retained local flag action");
    _ = try producer.refile(arena, "inbox", work, &.{queued_seq}, true);
    const copied = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(copied.push.created == 1 and state.imports.load(.acquire) == 0 and try state.hasLabel(2, .INBOX) and try state.hasLabel(2, .Label_1), "Gmail copies within one account by adding a label to the same remote id");
    const work_seq = try gmailSequence(producer, arena, work, "Gmail fixture 2");
    _ = try producer.flag(arena, work, &.{work_seq}, &.{ "Seen", "Flagged" }, .remove);
    const shared = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(shared.push.flags == 1 and try state.hasLabel(2, .UNREAD) and !try state.hasLabel(2, .STARRED), "one remote flag operation updates all Gmail label placements");
    const inbox_held = try producer.envelopes(arena, "inbox", 10, 0);
    try check(inbox_held.len == 1 and !hasFlag(inbox_held[0].flags, "\\Seen") and !hasFlag(inbox_held[0].flags, "\\Flagged"), "shared Gmail flags are immediately reflected in the other local label");
    try state.flagsExternally(2);
    const readonly_writes = state.writes.load(.acquire);
    _ = try native_neverest.gmail.pullInbox(gpa, arena, io, config, name, options);
    for (try producer.envelopes(arena, work, 20, 0)) |item| if (mem.eql(u8, item.subject, "Gmail fixture 2")) {
        try check(hasFlag(item.flags, "\\Seen") and hasFlag(item.flags, "\\Flagged") and hasFlag(item.flags, "$Important"), "inbox-only pull reconciles already-known Gmail peers without reading their label history");
    };
    try check(state.writes.load(.acquire) == readonly_writes, "shared Gmail flags on receive-only sync never issue remote writes");
    _ = try producer.refile(arena, "inbox", work, &.{queued_seq}, false);
    const moved = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(moved.queue.applied == 1 and moved.push.removed == 1 and !try state.hasLabel(2, .INBOX) and try state.hasLabel(2, .Label_1) and (try producer.envelopes(arena, work, 20, 0)).len == 3, "moving to a label that already holds the message neither creates a duplicate nor deletes it globally");

    const first_work_seq = try gmailSequence(producer, arena, work, "Gmail fixture 1");
    _ = try producer.delete(arena, work, &.{first_work_seq});
    _ = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(try state.hasLabel(1, .TRASH) and !try state.hasLabel(1, .Label_1), "moving Gmail mail to trash uses a mailbox-wide label transition");
    const restore_seq = try gmailSequence(producer, arena, "trash", "Gmail fixture 1");
    _ = try producer.refile(arena, "trash", "inbox", &.{restore_seq}, false);
    _ = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(try state.hasLabel(1, .INBOX) and !try state.hasLabel(1, .TRASH), "moving from Gmail Trash restores the same id without a permanent deletion");
    const third = try gmailSequence(producer, arena, "trash", "Gmail fixture 3");
    _ = try producer.delete(arena, "trash", &.{third});
    _ = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(!try state.hasLabel(3, .TRASH) and !try state.hasLabel(3, .Label_1) and (try producer.envelopes(arena, "trash", 20, 0)).len == 0, "only an explicit removal from Trash permanently deletes the message");

    const draft = "From: fixture@example.invalid\r\nTo: receiver@example.invalid\r\nSubject: Gmail draft\r\nMessage-ID: <gmail-draft@example.invalid>\r\n\r\nLocal draft\r\n";
    _ = try producer.add(arena, "drafts", &.{}, draft);
    const imported = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(imported.push.created == 1 and state.imports.load(.acquire) == 1 and try state.count(.DRAFT) == 1, "Gmail imports a local draft into the DRAFT label");
    _ = try producer.add(arena, "drafts", &.{}, "From: fixture@example.invalid\r\nSubject: Gmail uncertain import\r\nMessage-ID: <gmail-lost-import@example.invalid>\r\n\r\nLost reply fixture\r\n");
    state.lost_import.store(true, .release);
    const uncertain = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(uncertain.push.pending == 1 and state.imports.load(.acquire) == 2, "an accepted Gmail import with a lost reply leaves a durable hold");
    const recovered = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(recovered.push.pending == 0 and state.imports.load(.acquire) == 2 and try state.count(.DRAFT) == 2, "Gmail history confirms the uncertain import without a duplicate POST");

    _ = try producer.send(arena, "From: fixture@example.invalid\r\nTo: receiver@example.invalid\r\nBcc: hidden@example.invalid\r\nSubject: Gmail delivered\r\nMessage-ID: <gmail-send@example.invalid>\r\n\r\nSend fixture\r\n");
    const sent = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(sent.send.sent == 1 and state.sends.load(.acquire) == 1 and state.imports.load(.acquire) == 2 and try state.count(.SENT) == 1, "Gmail messages.send files directly in Sent without another import");
    var custom_copy = producer;
    custom_copy.save_copy = work;
    const custom = try custom_copy.send(arena, "From: fixture@example.invalid\r\nTo: receiver@example.invalid\r\nSubject: Gmail additional label\r\nMessage-ID: <gmail-copy-send@example.invalid>\r\n\r\nCustom sent copy\r\n");
    state.lost_modify.store(true, .release);
    const incomplete_copy = try native_neverest.sync(gpa, arena, io, config, name, options);
    const accepted_copy = try producer.queueRow(arena, custom.handle);
    try check(incomplete_copy.send.unconfirmed == 1 and state.sends.load(.acquire) == 2 and accepted_copy.unconfirmed and mem.startsWith(u8, accepted_copy.@"error" orelse "", "unconfirmed: Gmail accepted message "), "a lost label response records the already-accepted Gmail send identity");
    const copied_send = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(copied_send.send.sent == 1 and state.sends.load(.acquire) == 2 and state.imports.load(.acquire) == 2 and try state.count(.SENT) == 2, "resuming an accepted sent copy never repeats the delivery or creates a second message");
    _ = try gmailSequence(producer, arena, work, "Gmail additional label");
    _ = try producer.send(arena, "From: fixture@example.invalid\r\nTo: receiver@example.invalid\r\nSubject: Gmail uncertain send\r\nMessage-ID: <gmail-lost-send@example.invalid>\r\n\r\nUnconfirmed fixture\r\n");
    state.lost_send.store(true, .release);
    const lost_send = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(lost_send.send.unconfirmed == 1 and state.sends.load(.acquire) == 3, "an ambiguous Gmail send is parked before transmission");
    _ = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(state.sends.load(.acquire) == 3, "an unconfirmed send cannot be automatically retransmitted");

    _ = try producer.add(arena, "drafts", &.{}, "From: fixture@example.invalid\r\nSubject: Gmail divergent import\r\nMessage-ID: <gmail-divergent@example.invalid>\r\n\r\nKeep both bodies\r\n");
    state.altered_import.store(true, .release);
    _ = try native_neverest.sync(gpa, arena, io, config, name, options);
    _ = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(state.imports.load(.acquire) == 3, "server-assigned identity prevents replay even if Gmail returns a different MIME body");
    _ = try state.duplicate(4, .INBOX);
    _ = try native_neverest.gmail.pullAll(gpa, arena, io, config, name, options);
    const duplicate_seq = try gmailSequence(producer, arena, "inbox", "Gmail fixture 4");
    _ = try producer.refile(arena, "inbox", "native-gmail-api/gmail/Second", &.{duplicate_seq}, true);
    const writes_before_ambiguity = state.writes.load(.acquire);
    _ = try native_neverest.sync(gpa, arena, io, config, name, options);
    try check(state.writes.load(.acquire) == writes_before_ambiguity and try state.count(.Label_2) == 0, "identical MIME content with distinct Gmail ids never causes an ambiguous label mutation");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON i.id=b.item WHERE i.link_id='gmail-divergent@example.invalid' AND b.conflicted=1 AND b.base_present=1 AND i.object=b.base_object AND b.conflict_object<>i.object") == 1, "a divergent accepted import keeps both local and observed message bodies atomically");
        try check(try scalarInt(db, "SELECT count(*) FROM bindings WHERE refusal='Multiple Gmail message identities match this requested placement'") == 1, "ambiguous Gmail placement remains held with its local body");
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "all Gmail label operations and submission holds preserve exact object references");
        try check(try scalarInt(db, "SELECT count(*) FROM queue WHERE action='submit'") == 1, "only the uncertain submission remains queued");
    }
    try check(remote.errors.load(.acquire) == 0, "Gmail fixture received only expected authenticated requests");
    pass("native Gmail REST shares credentials and compatible history, reconciles global flags and label moves, restores trash, imports drafts, and recovers interrupted deliveries without repetition");
}

fn runNativeGoogleTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var state: fake_graph.google.State = .{};
    var remote = try fake_graph.Server.init(io, &tls);
    defer remote.deinit();
    remote.google_state = &state;
    var task = try Io.concurrent(io, fake_graph.Server.serve, .{ &remote, true });
    defer task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{
        .protocol = .plain,
        .host = .{ .bytes = "127.0.0.1" },
        .port = remote.proxy.socket.address.getPort(),
        .authorization = null,
        .supports_connect = true,
    };
    const options: native_neverest.remote_http.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const name = "native-google";
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-google]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\gpeople.auth.token.command = ["/usr/bin/printf", "%s", "fake-google-people-token"]
        \\gcal.auth.token.raw = "fake-google-calendar-token"
        \\
    , .{quoted_store}));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const store = try native_neverest.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    {
        const owner = try store.acquireOwner(arena);
        defer owner.close();
        const inbox: native_neverest.store.Collection = .{ .source = "imap", .remote_id = "INBOX", .name = "INBOX", .role = "inbox" };
        try owner.declare(arena, &.{inbox});
        _ = try owner.importMail(arena, inbox, .{ .handle = "1", .flags = &.{}, .body = "From: sender@example.invalid\r\nTo: fixture@example.invalid\r\nMessage-ID: <google-mail@fixture>\r\nSubject: Existing mail\r\n\r\nBody\r\n" });
    }
    const producer = try config.client(arena, io, name);
    const mail = try producer.envelopes(arena, "inbox", 10, 0);
    try check(mail.len == 1, "Google PIM fixture shares the existing mail database");
    _ = try producer.flag(arena, "inbox", &.{try std.fmt.parseInt(i64, mail[0].id, 10)}, &.{"Flagged"}, .add);
    const before = try queueSnapshot(&fixture, 1);

    const first = try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options);
    try check(first.contacts.?.received == 2 and first.calendar.?.received == 4, "native Google People and Calendar first full listings hydrate all live contact and event resources");
    try check(state.batch_reads.load(.acquire) == 1 and state.single_reads.load(.acquire) == 1 and state.master_reads.load(.acquire) == 0, "People batches, falls back for an unanswered person, and Calendar groups the complete listing without extra GETs");
    const contacts_id = "native-google/gpeople/contacts";
    const calendar_id = "native-google/gcal/primary";
    try check(mem.eql(u8, try googleCursor(&fixture, contacts_id), "people+1/&") and mem.eql(u8, try googleCursor(&fixture, calendar_id), "calendar+1/&"), "Google sync tokens are persisted verbatim");
    const original_series = try pimBody(&fixture, producer, "series@fixture");
    try check(mem.find(u8, original_series, "SUMMARY:Moved first") != null and mem.find(u8, original_series, "STATUS:CANCELLED") != null, "Google master, override and cancelled occurrence share a single body");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id JOIN summary_value v ON v.item=i.id WHERE i.link_id='local-c1' AND s.title='Ada Original' AND v.value='c1@example.invalid'") == 1, "People stored old Cardamum UID and indexed email fields");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE i.link_id='series@fixture' AND s.dtstart_tzid='America/New_York' AND s.dtstart='20261026T100000' AND i.sort_key='2026-10-26T14:00:00Z'") == 1, "Google UTC event retains the correct recurring IANA wall time");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='series@fixture' AND b.base_revision='master-one ex-one ex-cancelled'") == 1, "Google series revision joins master and sorted exception etags in upstream format");
        try check(try scalarInt(db, "SELECT count(*) FROM collections WHERE kind='text/calendar'") == 2, "Google calendar list includes hidden calendars and every page");
    }

    state.people_phase.store(2, .release);
    state.fail_people_page.store(true, .release);
    if (native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.RemoteServerFailure, "failed Google People page reports server failure");
    try check(mem.eql(u8, try googleCursor(&fixture, contacts_id), "people+1/&") and state.batch_reads.load(.acquire) == 1, "partial People delta advances neither token nor bodies");
    const people_update = try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options);
    try check(people_update.contacts.?.updated == 1 and people_update.contacts.?.received == 1 and people_update.contacts.?.removed == 1, "People delta applies one change, new contact and explicit removal");
    try check(people_update.calendar.?.received == 0 and people_update.calendar.?.updated == 0 and state.master_reads.load(.acquire) == 0, "unchanged Calendar token requires no event body requests");

    state.calendar_phase.store(2, .release);
    state.fail_calendar_page.store(true, .release);
    if (native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.RemoteServerFailure, "failed Google Calendar page reports failure");
    try check(mem.eql(u8, try googleCursor(&fixture, calendar_id), "calendar+1/&") and state.master_reads.load(.acquire) == 0, "incomplete Calendar delta keeps token and avoids hydration");
    state.fail_series_page.store(true, .release);
    if (native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.RemoteServerFailure, "failed Google recurring instance page reports failure");
    try check(mem.eql(u8, original_series, try pimBody(&fixture, producer, "series@fixture")) and mem.eql(u8, try googleCursor(&fixture, calendar_id), "calendar+1/&"), "failed partial-series refetch preserves the prior complete resource and delta token");
    const calendar_update = try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options);
    try check(calendar_update.calendar.?.updated == 1 and calendar_update.calendar.?.removed == 1 and state.master_reads.load(.acquire) == 2 and state.series_pages.load(.acquire) == 4, "exception-only delta reloads the full master and all its exception pages before committing");
    const new_series = try pimBody(&fixture, producer, "series@fixture");
    try check(mem.find(u8, new_series, "SUMMARY:Moved twice") != null and mem.find(u8, new_series, "STATUS:CANCELLED") != null, "updated override and unchanged cancelled occurrence are both retained");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='series@fixture' AND b.base_revision='master-one ex-two ex-cancelled'") == 1, "series revision is updated without splitting its public identity");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE s.component='event' AND i.deleted=0") == 4, "Google calendar membership matches the remote after changes");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN summary s ON s.item=i.id WHERE s.component='contact' AND i.deleted=0") == 2, "Google contact membership matches the remote after changes");
    }

    const batches = state.batch_reads.load(.acquire);
    state.expire_people.store(true, .release);
    state.expire_calendar.store(true, .release);
    const rebuilt = try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options);
    try check(rebuilt.contacts.?.unchanged == 2 and rebuilt.calendar.?.unchanged == 3 and state.people_full_rounds.load(.acquire) == 2 and state.calendar_full_rounds.load(.acquire) == 2 and state.batch_reads.load(.acquire) == batches and state.master_reads.load(.acquire) == 2, "expired Google tokens rebuild full listings and reuse unchanged vCards and complete series");
    try check(mem.eql(u8, new_series, try pimBody(&fixture, producer, "series@fixture")) and mem.eql(u8, before, try queueSnapshot(&fixture, 1)) and remote.errors.load(.acquire) == 0, "Google PIM requests stay on their TLS credential origins and preserve pending mail operations");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "Google contact and calendar body pins are exact");
    }
    pass("native Google People and Calendar share configuration and store, use distinct OAuth credentials, follow sync tokens and pages, recover expired tokens, preserve series and pending mail operations");
}

fn runNativeDavTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var state: fake_graph.dav.State = .{};
    var remote = try fake_graph.Server.init(io, &tls);
    defer remote.deinit();
    remote.dav_state = &state;
    remote.dav_plain = true;
    var secure_task = try Io.concurrent(io, fake_graph.Server.serve, .{ &remote, true });
    defer secure_task.cancel(io) catch {};
    var plain_task = try Io.concurrent(io, fake_graph.Server.serve, .{ &remote, false });
    defer plain_task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{
        .protocol = .plain,
        .host = .{ .bytes = "127.0.0.1" },
        .port = remote.proxy.socket.address.getPort(),
        .authorization = null,
        .supports_connect = true,
    };
    const options: native_neverest.remote_http.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const name = "native-dav";
    const quoted_store = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-dav]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\carddav.server = "https://contacts.icloud.com/"
        \\carddav.auth.basic.username = "fixture@example.invalid"
        \\carddav.auth.basic.password.command = ["/usr/bin/printf", "%s", "fake-dav-password"]
        \\caldav.server = "https://caldav.icloud.com/"
        \\caldav.auth.basic.username = "fixture@example.invalid"
        \\caldav.auth.basic.password.command = ["/usr/bin/printf", "%s", "fake-dav-password"]
        \\
    , .{quoted_store}));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const store = try native_neverest.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    {
        const owner = try store.acquireOwner(arena);
        defer owner.close();
        const inbox: native_neverest.store.Collection = .{ .source = "imap", .remote_id = "INBOX", .name = "INBOX", .role = "inbox" };
        try owner.declare(arena, &.{inbox});
        _ = try owner.importMail(arena, inbox, .{ .handle = "1", .flags = &.{}, .body = "From: sender@example.invalid\r\nTo: fixture@example.invalid\r\nMessage-ID: <dav-mail@fixture>\r\nSubject: Existing mail\r\n\r\nBody\r\n" });
    }
    const producer = try config.client(arena, io, name);
    const mail = try producer.envelopes(arena, "inbox", 10, 0);
    try check(mail.len == 1, "DAV fixture shares the existing mail database");
    _ = try producer.flag(arena, "inbox", &.{try std.fmt.parseInt(i64, mail[0].id, 10)}, &.{"Flagged"}, .add);
    const before = try queueSnapshot(&fixture, 1);
    const contacts_id = "native-dav/carddav/Book%20One";
    const calendar_id = "native-dav/caldav/calendar";
    const first = try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options);
    try check(first.contacts.?.received == 3 and first.calendar.?.received == 3, "DAV discovery through iCloud shard and well-known endpoints imports both kinds of collections");
    try check(state.card_reports.load(.acquire) == 2 and state.cal_reports.load(.acquire) == 1 and state.card_batches.load(.acquire) == 2 and state.cal_batches.load(.acquire) == 2 and state.singles.load(.acquire) == 2, "DAV partial report continues, multiget batches, fallback PROPFIND and single GET all execute");
    try check(mem.eql(u8, try googleCursor(&fixture, contacts_id), "card&1") and mem.eql(u8, try googleCursor(&fixture, calendar_id), "cal&1"), "DAV sync tokens are decoded and persisted verbatim");
    const original_card = try pimBody(&fixture, producer, "uid-a");
    const original_series = try pimBody(&fixture, producer, "series@dav");
    try check(mem.find(u8, original_card, "FN:Ada Original") != null and mem.find(u8, original_series, "SUMMARY:Moved first") != null and mem.find(u8, original_series, "EXDATE:20261208T130000Z") != null, "DAV bodies preserve vCard and complete recurring calendar document");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM collections WHERE id='native-dav/carddav/Book%20One' AND name='Book & One'") == 1, "collection retains served percent-encoded id and XML-unescaped display name");
        try check(try scalarInt(db, "SELECT count(*) FROM collections WHERE id='native-dav/caldav//shared/calendar/events'") == 1, "calendar outside home set retains upstream path identity");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='uid-a' AND b.handle='urn%3Auuid%3Aa.vcf' AND b.base_revision='a-one'") == 1, "DAV canonicalizes encoded and raw member colons and stores unquoted etag");
    }
    _ = try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options);
    try check(state.card_reports.load(.acquire) == 2 and state.cal_reports.load(.acquire) == 1 and state.card_batches.load(.acquire) == 2 and state.cal_batches.load(.acquire) == 2, "matching discovery token skips REPORT and unchanged fallback members skip body retrieval");

    state.card_phase.store(2, .release);
    state.fail_card_page.store(true, .release);
    if (native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.RemoteServerFailure, "failed truncated CardDAV continuation stops the round");
    try check(mem.eql(u8, try googleCursor(&fixture, contacts_id), "card&1") and mem.eql(u8, original_card, try pimBody(&fixture, producer, "uid-a")), "truncated CardDAV round does not advance token or change existing body");
    const changed_card = (try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)).contacts.?;
    try check(changed_card.updated == 1 and changed_card.received == 1 and changed_card.removed == 1 and mem.eql(u8, try googleCursor(&fixture, contacts_id), "card&2"), "CardDAV incremental round changes, adds and removes exact resources");
    try check(mem.find(u8, try pimBody(&fixture, producer, "uid-a"), "FN:Ada Updated") != null, "CardDAV updates existing vCard without duplicate identity");

    state.cal_phase.store(2, .release);
    state.fail_cal_member.store(true, .release);
    if (native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.IncompleteDavMembership, "CalDAV unreadable multistatus member aborts complete listing");
    try check(mem.eql(u8, try googleCursor(&fixture, calendar_id), "cal&1") and mem.eql(u8, original_series, try pimBody(&fixture, producer, "series@dav")), "member error leaves CalDAV checkpoint and complete previous series untouched");
    const changed_cal = (try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)).calendar.?;
    try check(changed_cal.updated == 1 and changed_cal.received == 1 and changed_cal.removed == 1 and mem.eql(u8, try googleCursor(&fixture, calendar_id), "cal&2"), "CalDAV delta applies changed series, new event and explicit deletion");
    try check(mem.find(u8, try pimBody(&fixture, producer, "series@dav"), "SUMMARY:Moved twice") != null and mem.find(u8, try pimBody(&fixture, producer, "outside@dav"), "SUMMARY:Shared") != null, "sibling tombstone cannot delete a same-named member of another calendar");

    const card_batches = state.card_batches.load(.acquire);
    const cal_batches = state.cal_batches.load(.acquire);
    state.expire_card.store(true, .release);
    state.expire_cal.store(true, .release);
    const rebuilt = try native_neverest.pim_pull.pull(gpa, arena, io, config, name, options);
    try check(rebuilt.contacts.?.unchanged == 3 and rebuilt.calendar.?.unchanged == 3 and state.card_batches.load(.acquire) == card_batches and state.cal_batches.load(.acquire) == cal_batches, "DAV valid-sync-token precondition restarts full listing while reusing hydrated unchanged bodies");
    try check(mem.eql(u8, try googleCursor(&fixture, contacts_id), "card&2") and mem.eql(u8, try googleCursor(&fixture, calendar_id), "cal&2"), "expired DAV token is replaced by a complete fresh one");

    state.hostile_card.store(true, .release);
    if (native_neverest.pim_pull.pull(gpa, arena, io, config, name, options)) |_| return error.TestFailed else |err| try check(err == error.UntrustedDavOrigin, "DAV does not forward the platform Basic credential to an unrelated redirect");
    try check(mem.eql(u8, before, try queueSnapshot(&fixture, 1)) and remote.errors.load(.acquire) == 0, "iCloud pull preserves mail queue and never attempts an untrusted proxy target");

    // The explicit home path skips discovery, and a configured trusted
    // HTTP endpoint uses native raw methods without CONNECT or TLS.
    const plain_document = try std.fmt.allocPrint(arena,
        \\[accounts.direct-dav]
        \\pimdir.root = {s}
        \\carddav.home = "http://127.0.0.1:{d}/direct-home/"
        \\carddav.auth.bearer.token.raw = "fake-dav-token"
        \\
    , .{ quoted_store, remote.watcher.socket.address.getPort() });
    var direct_config = config;
    direct_config.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{plain_document} });
    const before_declare_gets = state.singles.load(.acquire);
    try check(try native_neverest.checkAccount(gpa, arena, io, direct_config, "direct-dav", .{}) == 1 and try native_neverest.declareAccount(gpa, arena, io, direct_config, "direct-dav", .{}) == 1, "native account check and declaration support a DAV-only account");
    try check(state.singles.load(.acquire) == before_declare_gets, "DAV account declaration enumerates collections without fetching bodies");
    const direct = try native_neverest.pim_pull.pull(gpa, arena, io, direct_config, "direct-dav", .{});
    try check(direct.contacts.?.received == 1 and direct.calendar == null, "explicit trusted HTTP home supports Bearer and fallback direct DAV without discovery");
    const direct_producer = try direct_config.client(arena, io, "direct-dav");
    try check(mem.find(u8, try pimBody(&fixture, direct_producer, "plain@dav"), "FN:Direct DAV") != null, "direct DAV raw GET body stored correctly");
    {
        const db = try Db.open(io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "DAV imports and retirements preserve exact body pins");
    }
    pass("native CardDAV/CalDAV discovery, shard redirects, XML reports, truncation, delta tokens, multiget and direct HTTP share the pimdir store and preserve the mail queue");
    const full_direct = try native_neverest.sync(gpa, arena, io, direct_config, "direct-dav", .{});
    try check(full_direct.pim.?.carddav.?.created == 0 and full_direct.pim.?.pull.contacts.?.unchanged == 1, "standalone full sync can run a PIM-only account with the shared configuration");

    const write_document = try std.fmt.allocPrint(arena,
        \\[accounts.write-dav]
        \\pimdir.root = {s}
        \\carddav.home = "http://127.0.0.1:{d}/write-home/"
        \\carddav.auth.bearer.token.raw = "fake-dav-token"
        \\caldav.home = "http://127.0.0.1:{d}/write-cal-home/"
        \\caldav.auth.bearer.token.raw = "fake-dav-token"
        \\
    , .{ quoted_store, remote.watcher.socket.address.getPort(), remote.watcher.socket.address.getPort() });
    var write_config = config;
    write_config.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{write_document} });
    const write_store = try native_neverest.Store.fromConfig(write_config, arena, io, "write-dav");
    _ = try write_store.initialize(arena);
    const owner = try write_store.acquireOwner(arena);
    defer owner.close();
    var card_client = try native_neverest.dav.Client.init(gpa, arena, io, write_config, "write-dav", .card, .{});
    defer card_client.deinit();
    var cal_client = try native_neverest.dav.Client.init(gpa, arena, io, write_config, "write-dav", .cal, .{});
    defer cal_client.deinit();
    _ = try native_neverest.dav.pull(gpa, arena, owner, &card_client);
    _ = try native_neverest.dav.pull(gpa, arena, owner, &cal_client);
    const old_col = "write-dav/carddav/a";
    const new_col = "write-dav/carddav/b";
    const cal_col = "write-dav/caldav/calendar";
    const new_card = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:new\r\nFN:New\r\nEMAIL:fixture@example.invalid\r\nEND:VCARD\r\n";
    const edited_card = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:new\r\nFN:Edited\r\nEMAIL:fixture@example.invalid\r\nEND:VCARD\r\n";
    const edited_event = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:event\r\nSUMMARY:Edited\r\nDTSTART;VALUE=DATE:20261225\r\nDTEND;VALUE=DATE:20261226\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, write_store, old_col, "add", null, new_card);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue creates a vCard placement");
    state.lose_create_reply.store(true, .release);
    if (native_neverest.dav.sync(gpa, arena, owner, &card_client)) |_| return error.TestFailed else |_| {}
    try check(state.write_new.load(.acquire) == 4 and state.writes.load(.acquire) == 1, "conditional DAV create was accepted before response loss");
    const seq: i64 = blk: {
        const db = try write_store.open(arena, true);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.collection='write-dav/carddav/a' AND i.link_id='new' AND b.base_present=0 AND b.handle='new.vcf' AND b.refusal LIKE 'unconfirmed:%' AND b.shared_object=i.object") == 1, "uncertain deterministic DAV create holds exact transmitted body and address");
        break :blk try scalarInt(db, "SELECT seq FROM items WHERE collection='write-dav/carddav/a' AND link_id='new'");
    };
    // A newer local edit can arrive while the earlier upload is uncertain.
    try enqueuePimBody(arena, write_store, old_col, "update", seq, edited_card);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "queue applies a newer contact edit while a create is held");
    const recovered = try native_neverest.dav.sync(gpa, arena, owner, &card_client);
    try check(recovered.push.updated == 1 and state.write_new.load(.acquire) == 2 and state.writes.load(.acquire) == 2, "pull settles the first accepted create and sends only the newer edit with If-Match");
    {
        const db = try write_store.open(arena, true);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.collection='write-dav/carddav/a' AND i.link_id='new' AND s.title='Edited' AND b.base_present=1 AND b.base_object=i.object AND b.refusal IS NULL") == 1, "create recovery retains the original local sequence and the new summary");
        const old_seq = try scalarInt(db, "SELECT seq FROM items WHERE collection='write-dav/carddav/a' AND link_id='old'");
        const move_json = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = old_seq, .to = new_col }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload,target_collection) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'test',?1,'move',?2,?3)", &.{ .{ .text = old_col }, .{ .text = move_json }, .{ .text = new_col } });
    }
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native contacts move queue applies a destination and a tombstone");
    const moved = try native_neverest.dav.sync(gpa, arena, owner, &card_client);
    try check(moved.push.created == 1 and moved.push.removed == 1 and state.write_old.load(.acquire) == 0 and state.write_moved.load(.acquire) == 1, "DAV move creates the destination before deleting the source with If-Match");
    const event_seq: i64 = blk: {
        const db = try write_store.open(arena, false);
        defer db.close();
        break :blk try scalarInt(db, "SELECT seq FROM items WHERE collection='write-dav/caldav/calendar' AND link_id='event'");
    };
    try enqueuePimBody(arena, write_store, cal_col, "update", event_seq, edited_event);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue applies a calendar edit and updates its summary");
    state.write_race.store(true, .release);
    const raced = try native_neverest.dav.sync(gpa, arena, owner, &cal_client);
    try check(raced.push.held == 1 and state.write_event.load(.acquire) == 3, "DAV 412 preserves the independent server calendar edit");
    {
        const db = try write_store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.collection='write-dav/caldav/calendar' AND s.title='Edited' AND b.conflicted=1 AND b.conflict_object IS NOT NULL AND b.conflict_revision='rev-3'") == 1, "DAV conflict has both remote and local content while keeping the old revision");
    }
    // A server reversion to the old base resolves the divergence safely.
    state.write_event.store(1, .release);
    const resolved = try native_neverest.dav.sync(gpa, arena, owner, &cal_client);
    try check(resolved.push.updated == 1 and state.write_event.load(.acquire) == 2, "a reverted remote calendar edit clears the conflict and safely pushes the local edit");
    {
        const db = try write_store.open(arena, true);
        defer db.close();
        const remove_json = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = event_seq }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'remove',?2)", &.{ .{ .text = cal_col }, .{ .text = remove_json } });
        const tag_json = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = seq, .flags = &.{"$pinned"} }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'set-flags',?2)", &.{ .{ .text = old_col }, .{ .text = tag_json } });
    }
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 2, "calendar removal and local-only contact tag apply through the shared queue");
    state.write_event.store(3, .release);
    const deleting_conflict = try native_neverest.dav.sync(gpa, arena, owner, &cal_client);
    try check(deleting_conflict.push.held == 1 and state.write_event.load(.acquire) == 3, "remote edit racing a local deletion is held instead of deleting the newer resource");
    state.write_event.store(0, .release);
    const converged = try native_neverest.dav.sync(gpa, arena, owner, &cal_client);
    try check(converged.pull.removed == 1 and state.deletes.load(.acquire) == 1, "remote deletion resolves the held local removal without an additional DELETE");
    const writes_before_tag = state.writes.load(.acquire);
    _ = try native_neverest.dav.sync(gpa, arena, owner, &card_client);
    try check(state.writes.load(.acquire) == writes_before_tag, "local contact tags do not cause DAV writes");
    {
        const db = try write_store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "DAV create, update, move and conflict state preserve all object pins");
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.collection LIKE 'write-dav/%' AND b.owes=1") == 0, "DAV confirmed mutations leave no outstanding binding changes");
    }
    try check(remote.errors.load(.acquire) == 0, "all fake DAV mutation requests matched fixture expectations");
    pass("native DAV applies contact and calendar queues, confirms conditional creates and moves, recovers lost responses, detects ETag races and automatically resolves safe reversions");
}

fn enqueuePimBody(arena: Allocator, store: native_neverest.Store, collection: []const u8, action: []const u8, seq: ?i64, body: []const u8) !void {
    const db = try store.open(arena, true);
    defer db.close();
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const hash = himalaya.mail.hash(body);
    const object = try native_neverest.store.publishBody(store, db, arena, body, &hash);
    const payload = if (seq) |value|
        try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = value, .object = @as([]const u8, &hash) }, .{})
    else
        try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .object = @as([]const u8, &hash) }, .{});
    try db.run("INSERT INTO queue(created_at,producer,collection,action,payload,object) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,?2,?3,?4)", &.{ .{ .text = collection }, .{ .text = action }, .{ .text = payload }, .{ .integer = object } });
    try native_neverest.store.pin(db, object, 1);
    try db.exec("COMMIT;");
}

fn runNativeContactWritesTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8, graph: bool) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var state: fake_graph.contacts.State = .{ .kind = if (graph) .graph else .google };
    var remote = try fake_graph.Server.init(io, &tls);
    defer remote.deinit();
    if (graph) remote.graph_contacts = &state else remote.google_contacts = &state;
    var task = try Io.concurrent(io, fake_graph.Server.serve, .{ &remote, true });
    defer task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{ .protocol = .plain, .host = .{ .bytes = "127.0.0.1" }, .port = remote.proxy.socket.address.getPort(), .authorization = null, .supports_connect = true };
    const options: native_neverest.remote_http.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const name = "write-contacts";
    const collection = if (graph) "write-contacts/msgraph-contact/contacts" else "write-contacts/gpeople/contacts";
    const backend = if (graph) "msgraph.auth.token.raw = \"fake-graph-token\"\nmsgraph.contact = true" else "gpeople.auth.token.raw = \"fake-google-people-token\"";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena, "[accounts.write-contacts]\ndefault=true\npimdir.root={s}\nemail=\"fixture@example.invalid\"\n{s}\n", .{ try std.json.Stringify.valueAlloc(arena, fixture.store, .{}), backend }));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const store = try native_neverest.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    const first = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:local-created\r\nFN:Alice Created\r\nEMAIL;TYPE=work:alice@example.invalid\r\nTEL;TYPE=cell:+15550100\r\nX-FIXTURE:original\r\nEND:VCARD\r\n";
    const edited = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:local-created\r\nFN:Edited while offline\r\nEMAIL;TYPE=work:alice@example.invalid\r\nTEL;TYPE=cell:+15550100\r\nX-FIXTURE:changed\r\nEND:VCARD\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, first);
    const initial_queue = try queueSnapshot(&fixture, 1);
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    try check(mem.eql(u8, initial_queue, try queueSnapshot(&fixture, 1)) and state.creates.load(.acquire) == 0, "cloud contact auto pull does not consume local queue or issue writes");
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue applied contact create");
    var restricted_config = config;
    const create_permission = if (graph) "[accounts.write-contacts.msgraph.contact.item]\ncreate=false\n" else "[accounts.write-contacts.gpeople.item]\ncreate=false\n";
    restricted_config.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{create_permission} });
    var restricted_owner = owner;
    restricted_owner.store = try native_neverest.Store.fromConfig(restricted_config, arena, io, name);
    const restricted = try native_neverest.pim_pull.syncOwned(gpa, arena, restricted_owner, restricted_config, name, options);
    try check((if (graph) restricted.graph_contacts.? else restricted.google_contacts.?).held == 1 and state.creates.load(.acquire) == 0, "legacy contact create permission holds an already-applied edit without a remote POST");
    const seq = blk: {
        const db = try store.open(arena, false);
        defer db.close();
        break :blk try scalarInt(db, "SELECT seq FROM items WHERE link_id='local-created'");
    };
    state.lost.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostContactResponse else |_| {}
    try check(state.creates.load(.acquire) == 1, "fake provider accepted one create before losing its response");
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM bindings WHERE base_present=0 AND shared_object IS NOT NULL AND refusal LIKE 'unconfirmed:%'") == 1, "contact POST reservation survived transport failure");
    }
    try enqueuePimBody(arena, store, collection, "update", seq, edited);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "newer contact edit applied while previous create is uncertain");
    const recovered = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    try check(recovered.contacts.?.received == 1 and state.creates.load(.acquire) == 1, "pull recovers the server identity from its creation marker without another POST");
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.link_id='local-created' AND s.title='Edited while offline' AND b.handle='fixture-1' AND b.base_present=1 AND b.base_object<>i.object AND b.refusal IS NULL") == 1, "create recovery preserves the newer body and the existing sequence");
    }
    const update_permission = if (graph) "[accounts.write-contacts.msgraph.contact.item]\nupdate=false\n" else "[accounts.write-contacts.gpeople.item]\nupdate=false\n";
    restricted_config.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{update_permission} });
    restricted_owner.store = try native_neverest.Store.fromConfig(restricted_config, arena, io, name);
    const update_held = try native_neverest.pim_pull.syncOwned(gpa, arena, restricted_owner, restricted_config, name, options);
    try check((if (graph) update_held.graph_contacts.? else update_held.google_contacts.?).held == 1 and state.updates.load(.acquire) == 0, "legacy contact update permission prevents an owed remote body replacement");
    const synced = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    const pushed = if (graph) synced.graph_contacts.? else synced.google_contacts.?;
    try check(pushed.updated == 1 and pushed.held == 0 and state.updates.load(.acquire) == 1, "cloud contact update confirmed against the current revision");
    if (!graph) try check(state.unrelated_preserved.load(.acquire), "People masked update preserved another application's clientData");
    const producer = try config.client(arena, io, name);
    const raw = try pimBody(&fixture, producer, "local-created");
    try check(mem.find(u8, raw, "EMAIL;TYPE=work:alice@example.invalid") != null and mem.find(u8, raw, "X-FIXTURE:changed") != null and mem.find(u8, raw, "X-CAIRN-") == null, "round trip preserves typed email and custom line while hiding private creation markers");
    const lost_edit = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:local-created\r\nFN:Confirmed by pull\r\nX-FIXTURE:changed\r\nEMAIL;TYPE=work:alice@example.invalid\r\nEND:VCARD\r\n";
    try enqueuePimBody(arena, store, collection, "update", seq, lost_edit);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    state.lost_update.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostContactResponse else |_| {}
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.link_id='local-created' AND s.title='Confirmed by pull' AND b.conflicted=0 AND b.base_object=i.object AND b.owes=0") == 1 and state.updates.load(.acquire) == 2, "a lost update response converges by comparing canonical contact content on pull");
    }
    const race_body = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:local-created\r\nFN:My local edit\r\nEMAIL;TYPE=work:alice@example.invalid\r\nEND:VCARD\r\n";
    try enqueuePimBody(arena, store, collection, "update", seq, race_body);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "cloud contact local change applied before revision race");
    state.race.store(true, .release);
    const raced = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check((if (graph) raced.graph_contacts.? else raced.google_contacts.?).held == 1 and state.updates.load(.acquire) == 2, "server-side revision race refuses the stale contact patch");
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.link_id='local-created' AND s.title='My local edit' AND b.conflicted=1 AND b.conflict_object IS NOT NULL") == 1, "contact conflict retains both bodies");
    }
    const disposable = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:disposable\r\nFN:Disposable\r\nEND:VCARD\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, disposable);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const created = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check((if (graph) created.graph_contacts.? else created.google_contacts.?).created == 1 and state.creates.load(.acquire) == 2, "unrelated contact creates succeed while another conflict is held");
    {
        const db = try store.open(arena, true);
        defer db.close();
        const remove_seq = try scalarInt(db, "SELECT seq FROM items WHERE link_id='disposable'");
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = remove_seq }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'remove',?2)", &.{ .{ .text = collection }, .{ .text = payload } });
    }
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const removed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check((if (graph) removed.graph_contacts.? else removed.google_contacts.?).removed == 1 and state.removes.load(.acquire) == 1, "confirmed contact deletion retires remote binding");
    const lossy = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:must-preserve\r\nFN:Must preserve\r\nX-FIXTURE:important data\r\nEND:VCARD\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, lossy);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    state.strip_stash.store(true, .release);
    _ = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='must-preserve' AND b.handle='fixture-3' AND b.conflicted=1 AND b.conflict_object IS NOT NULL") == 1, "a server that drops a contact stash preserves the original body and its confirmed remote identity as a conflict");
        try check(try scalarInt(db, "SELECT count(*) FROM items WHERE link_id='fixture-3'") == 0 and state.creates.load(.acquire) == 3, "known remote identity prevents a second import or a duplicate creation after data loss");
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "cloud contact writes and conflict recovery preserve object pins");
    }
    try check(remote.errors.load(.acquire) == 0, "cloud contact fixture saw only expected authenticated requests");
    pass(if (graph) "native Graph contact writes and lost-response recovery preserve identity, newer local edits, conflicts and reference counts" else "native People contact writes and lost-response recovery preserve identity, newer local edits, masked metadata, conflicts and reference counts");
}

fn runNativeGoogleCalendarWritesTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var state: fake_graph.calendar_write.State = .{};
    var server = try fake_graph.Server.init(io, &tls);
    defer server.deinit();
    server.google_calendar_write = &state;
    var task = try Io.concurrent(io, fake_graph.Server.serve, .{ &server, true });
    defer task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{ .protocol = .plain, .host = .{ .bytes = "127.0.0.1" }, .port = server.proxy.socket.address.getPort(), .authorization = null, .supports_connect = true };
    const options: native_neverest.remote_http.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const name = "write-calendar";
    const collection = "write-calendar/gcal/fixture";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena, "[accounts.write-calendar]\ndefault=true\npimdir.root={s}\nemail=\"fixture@example.invalid\"\ngcal.auth.token.raw=\"fake-google-calendar-token\"\n", .{try std.json.Stringify.valueAlloc(arena, fixture.store, .{})}));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const store = try native_neverest.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    const first = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:Fixture\r\nBEGIN:VEVENT\r\nUID:local-single\r\nDTSTART;VALUE=DATE:20261227\r\nDURATION:P2D\r\nSUMMARY:All-day created\r\nX-FIXTURE:preserve\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const edited = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:Fixture\r\nBEGIN:VEVENT\r\nUID:local-single\r\nDTSTART;VALUE=DATE:20261227\r\nDTEND;VALUE=DATE:20261229\r\nSUMMARY:Newer local event\r\nX-FIXTURE:changed\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, first);
    const queued = try queueSnapshot(&fixture, 1);
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    try check(mem.eql(u8, queued, try queueSnapshot(&fixture, 1)) and state.creates.load(.acquire) == 0, "Google calendar pull leaves its local producer queue intact");
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue applies an all-day calendar create");
    const seq = blk: {
        const db = try store.open(arena, false);
        defer db.close();
        break :blk try scalarInt(db, "SELECT seq FROM items WHERE link_id='local-single'");
    };
    state.lost_create.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    try check(state.creates.load(.acquire) == 1, "Google accepted the all-day event before the POST response was lost");
    try enqueuePimBody(arena, store, collection, "update", seq, edited);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "local event edited during an uncertain create");
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.link_id='local-single' AND s.title='Newer local event' AND b.handle='event-1' AND b.base_present=1 AND b.base_object<>i.object AND b.refusal IS NULL") == 1, "calendar creation marker lands the original item while retaining its newer local edit");
    }
    state.lost_update.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    try check(state.creates.load(.acquire) == 1 and state.master_updates.load(.acquire) == 1 and state.unrelated_preserved.load(.acquire), "a lost update response settles without duplicating the event or removing third-party extended properties");
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='local-single' AND b.conflicted=0 AND b.base_object=i.object AND b.owes=0") == 1, "confirmed calendar update settles its local binding");
    }
    const producer = try config.client(arena, io, name);
    const single = try pimBody(&fixture, producer, "local-single");
    try check(mem.find(u8, single, "DTEND;VALUE=DATE:20261229") != null and mem.find(u8, single, "X-FIXTURE:changed") != null and mem.find(u8, single, "X-WR-CALNAME:Fixture") != null, "all-day duration and opaque calendar and event properties round trip");
    const series = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nRRULE:FREQ=DAILY;COUNT=3\r\nSUMMARY:Scheduled series\r\nATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:friend@example.invalid\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T150000Z\r\nDTEND:20261228T153000Z\r\nSUMMARY:Moved occurrence\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nRECURRENCE-ID:20261229T130000Z\r\nSTATUS:CANCELLED\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, series);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue applies a scheduled recurring calendar series");
    const series_seq = blk: {
        const db = try store.open(arena, false);
        defer db.close();
        break :blk try scalarInt(db, "SELECT seq FROM items WHERE link_id='local-series-write'");
    };
    state.lost_override.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    try check(state.creates.load(.acquire) == 2 and state.instance_updates.load(.acquire) == 1 and state.invites.load(.acquire) == 0 and state.quiet_created.load(.acquire), "series creation holds invitations while an override response is lost");
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='local-series-write' AND b.handle='event-2' AND b.base_present=0 AND b.refusal LIKE 'unconfirmed:%' AND b.conflicted=0") == 1, "receive-only recovery recognizes the incomplete series without importing a duplicate or applying a write");
    }
    const resumed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(resumed.google_calendar.?.created == 1 and state.creates.load(.acquire) == 2 and state.instance_updates.load(.acquire) == 1 and state.cancellations.load(.acquire) == 1 and state.invites.load(.acquire) == 1, "series creation resumes only missing overrides and invites exactly once after the series lands");
    const received = try pimBody(&fixture, producer, "local-series-write");
    try check(mem.find(u8, received, "SUMMARY:Moved occurrence") != null and mem.find(u8, received, "STATUS:CANCELLED") != null and mem.find(u8, received, "ATTENDEE") != null, "completed series contains the moved and cancelled occurrence and its invitee");
    const modified = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nRRULE:FREQ=DAILY;COUNT=3\r\nSUMMARY:Edited series\r\nATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:friend@example.invalid\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T160000Z\r\nDTEND:20261228T163000Z\r\nSUMMARY:Moved again\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nRECURRENCE-ID:20261229T130000Z\r\nSTATUS:CANCELLED\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "update", series_seq, modified);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue edits a master and an exception together");
    const master_before = state.master_updates.load(.acquire);
    state.lost_update.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='local-series-write' AND b.base_present=1 AND b.conflicted=0 AND b.owes=1") == 1, "pull recognizes that the series master landed but still owes its modified exception");
    }
    const changed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(changed.google_calendar.?.updated == 1 and state.master_updates.load(.acquire) == master_before + 1 and state.instance_updates.load(.acquire) == 2, "partial update resumes the exception without repeating the acknowledged master change");
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='local-series-write' AND b.conflicted=0 AND b.base_object=i.object AND b.owes=0 AND b.base_revision LIKE '% % %'") == 1, "series mutation commits the joined revision and confirmed canonical body");
    }
    const exclusion = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nRRULE:FREQ=DAILY;COUNT=3\r\nEXDATE:20261229T130000Z\r\nSUMMARY:Edited series\r\nATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:friend@example.invalid\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:local-series-write\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T160000Z\r\nDTEND:20261228T163000Z\r\nSUMMARY:Moved again\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "update", series_seq, exclusion);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const excluded = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(excluded.google_calendar.?.updated == 1 and state.cancellations.load(.acquire) == 1, "an explicit EXDATE converges with the already cancelled occurrence without a duplicate deletion");
    // Delete a completed series through its conditional master revision.
    {
        const db = try store.open(arena, true);
        defer db.close();
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = series_seq }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'remove',?2)", &.{ .{ .text = collection }, .{ .text = payload } });
    }
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const removed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(removed.google_calendar.?.removed == 1 and state.removes.load(.acquire) == 1, "series deletion confirms the complete revision before conditional deletion");
    const abandoned = try std.mem.replaceOwned(u8, arena, series, "local-series-write", "cancel-before-invite");
    try enqueuePimBody(arena, store, collection, "add", null, abandoned);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    state.lost_override.store(true, .release);
    const invites_before = state.invites.load(.acquire);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    {
        const db = try store.open(arena, true);
        defer db.close();
        const item_seq = try scalarInt(db, "SELECT seq FROM items WHERE link_id='cancel-before-invite'");
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = item_seq }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'remove',?2)", &.{ .{ .text = collection }, .{ .text = payload } });
    }
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "a partially uploaded series can be locally deleted before invitations are sent");
    const abandoned_removed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(abandoned_removed.google_calendar.?.removed == 1 and state.removes.load(.acquire) == 2 and state.invites.load(.acquire) == invites_before, "abandoned quiet series is deleted without finishing or sending invitations");
    const race_edit = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:local-single\r\nDTSTART;VALUE=DATE:20261227\r\nDTEND;VALUE=DATE:20261229\r\nSUMMARY:My local event edit\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "update", seq, race_edit);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    state.race.store(true, .release);
    const raced = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(raced.google_calendar.?.held == 1, "conditional Google Calendar patch holds an independent event change");
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.link_id='local-single' AND s.title='My local event edit' AND b.conflicted=1 AND b.conflict_object IS NOT NULL") == 1, "calendar conflict preserves both local and server bodies");
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "Google Calendar series operations preserve every object pin");
    }
    try check(server.errors.load(.acquire) == 0, "Google calendar fixture received only expected authenticated requests");
    pass("native Google Calendar creates, edits, cancels and deletes single and recurring events, resumes interrupted series, notifies once and preserves independent edits");
}

fn runNativeGraphCalendarWritesTest(gpa: Allocator, arena: Allocator, io: Io, root: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var state: fake_graph.graph_calendar.State = .{};
    var server = try fake_graph.Server.init(io, &tls);
    defer server.deinit();
    server.graph_calendar_write = &state;
    var task = try Io.concurrent(io, fake_graph.Server.serve, .{ &server, true });
    defer task.cancel(io) catch {};
    var proxy: http.Client.Proxy = .{ .protocol = .plain, .host = .{ .bytes = "127.0.0.1" }, .port = server.proxy.socket.address.getPort(), .authorization = null, .supports_connect = true };
    const options: native_neverest.remote_http.Options = .{ .https_proxy = &proxy, .extra_ca = tls.ca_path };
    const name = "write-graph-calendar";
    const collection = "write-graph-calendar/msgraph-calendar/fixture";
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena, "[accounts.write-graph-calendar]\ndefault=true\npimdir.root={s}\nemail=\"fixture@example.invalid\"\nmsgraph.auth.token.raw=\"fake-graph-token\"\nmsgraph.calendar=true\n", .{try std.json.Stringify.valueAlloc(arena, fixture.store, .{})}));
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const store = try native_neverest.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    const original = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:Fixture\r\nBEGIN:VEVENT\r\nUID:graph-single\r\nDTSTART;VALUE=DATE:20261227\r\nDURATION:P2D\r\nSUMMARY:All-day Outlook\r\nX-FIXTURE:opaque\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const edited = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:Fixture\r\nBEGIN:VEVENT\r\nUID:graph-single\r\nDTSTART;VALUE=DATE:20261227\r\nDTEND;VALUE=DATE:20261229\r\nSUMMARY:Newer Outlook edit\r\nX-FIXTURE:changed\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, original);
    const pending = try queueSnapshot(&fixture, 1);
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    try check(mem.eql(u8, pending, try queueSnapshot(&fixture, 1)) and state.creates.load(.acquire) == 0, "Outlook event pull preserves the pending local producer queue");
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue applies an Outlook all-day event");
    const seq = blk: {
        const db = try store.open(arena, false);
        defer db.close();
        break :blk try scalarInt(db, "SELECT seq FROM items WHERE link_id='graph-single'");
    };
    state.lost_create.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    try check(state.creates.load(.acquire) == 1, "Outlook accepted one POST before losing its response");
    try enqueuePimBody(arena, store, collection, "update", seq, edited);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "newer local event edit while Graph create is uncertain");
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.link_id='graph-single' AND s.title='Newer Outlook edit' AND b.handle='graph-event-1' AND b.base_present=1 AND b.base_object<>i.object AND b.refusal IS NULL") == 1, "Graph event creation marker recovers the original identity and newer edit");
    }
    state.omit_etag.store(true, .release);
    state.lost_update.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    state.omit_etag.store(false, .release);
    try check(state.creates.load(.acquire) == 1 and state.updates.load(.acquire) == 1 and state.preserved.load(.acquire), "Graph changeKey preflight and semantic recovery confirm a lost PATCH without rewriting unrelated properties");
    const producer = try config.client(arena, io, name);
    const single = try pimBody(&fixture, producer, "graph-single");
    try check(mem.find(u8, single, "DTEND;VALUE=DATE:20261229") != null and mem.find(u8, single, "X-FIXTURE:changed") != null and mem.find(u8, single, "X-WR-CALNAME:Fixture") != null, "Outlook all-day dates and calendar/event stashes round trip");
    const recurring = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nRRULE:FREQ=DAILY;COUNT=3\r\nSUMMARY:Scheduled Outlook series\r\nATTENDEE:mailto:friend@example.invalid\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T150000Z\r\nDTEND:20261228T153000Z\r\nSUMMARY:Moved occurrence\r\nATTENDEE:mailto:friend@example.invalid\r\nX-FIXTURE:exception\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nRECURRENCE-ID:20261229T130000Z\r\nSTATUS:CANCELLED\r\nX-FIXTURE:cancelled detail\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, recurring);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue accepts a Graph recurring series with moved and cancelled instances");
    const series_seq = blk: {
        const db = try store.open(arena, false);
        defer db.close();
        break :blk try scalarInt(db, "SELECT seq FROM items WHERE link_id='graph-series'");
    };
    state.lost_override.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    try check(state.creates.load(.acquire) == 2 and state.instance_updates.load(.acquire) == 1 and state.invites.load(.acquire) == 0 and state.quiet_created.load(.acquire), "Outlook series defers invitations while an occurrence response is lost");
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='graph-series' AND b.handle='graph-event-2' AND b.base_present=0 AND b.refusal LIKE 'unconfirmed:%' AND b.conflicted=0") == 1, "pull identifies an incomplete Outlook series without another POST or a duplicate event");
    }
    // Lose the final attendee PATCH response as well. Receiving the full
    // series must acknowledge it without inviting the inherited attendee
    // again on either the master or the occurrence.
    state.lost_update.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    _ = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(state.creates.load(.acquire) == 2 and state.instance_updates.load(.acquire) == 1 and state.cancellations.load(.acquire) == 1 and state.invites.load(.acquire) == 1, "Graph resumes missing cancellation and confirms a lost final invitation response without inviting twice");
    const series_body = try pimBody(&fixture, producer, "graph-series");
    try check(mem.find(u8, series_body, "SUMMARY:Moved occurrence") != null and mem.find(u8, series_body, "EXDATE:20261229T130000Z") != null and mem.find(u8, series_body, "X-FIXTURE:exception") != null and mem.find(u8, series_body, "X-FIXTURE:cancelled detail") != null, "Graph series retains moved and cancelled occurrence data through the master stash");
    const modified = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nRRULE:FREQ=DAILY;COUNT=3\r\nSUMMARY:Edited Outlook series\r\nATTENDEE:mailto:friend@example.invalid\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T160000Z\r\nDTEND:20261228T163000Z\r\nSUMMARY:Moved again\r\nATTENDEE:mailto:friend@example.invalid\r\nX-FIXTURE:edited exception\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nRECURRENCE-ID:20261229T130000Z\r\nSTATUS:CANCELLED\r\nX-FIXTURE:cancelled detail\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "update", series_seq, modified);
    try check((try native_neverest.queue.drain(gpa, arena, owner)).applied == 1, "native queue edits an Outlook series master and its exception");
    const masters_before = state.updates.load(.acquire);
    state.lost_update.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    _ = try native_neverest.pim_pull.pullOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='graph-series' AND b.base_present=1 AND b.conflicted=0 AND b.owes=1") == 1, "master patch and updated occurrence stash landed but the instance remains owed");
    }
    const changed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(changed.graph_calendar.?.updated == 1 and state.updates.load(.acquire) == masters_before + 1 and state.instance_updates.load(.acquire) == 2, "partial Outlook series update resumes the instance without repeating the master PATCH");
    const exclusion = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nRRULE:FREQ=DAILY;COUNT=3\r\nEXDATE:20261229T130000Z\r\nSUMMARY:Edited Outlook series\r\nATTENDEE:mailto:friend@example.invalid\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:graph-series\r\nRECURRENCE-ID:20261228T130000Z\r\nDTSTART:20261228T160000Z\r\nDTEND:20261228T163000Z\r\nSUMMARY:Moved again\r\nATTENDEE:mailto:friend@example.invalid\r\nX-FIXTURE:edited exception\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "update", series_seq, exclusion);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const excluded = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(excluded.graph_calendar.?.updated == 1 and state.cancellations.load(.acquire) == 1, "Graph preserves an explicit EXDATE without deleting the already cancelled instance again");
    // A remote change to just the exception must block a local deletion
    // even when the master changeKey is exactly the one previously read.
    {
        const db = try store.open(arena, true);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='graph-series' AND b.conflicted=0 AND b.base_object=i.object AND b.owes=0") == 1, "completed Outlook recurring series is fully settled");
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = series_seq }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'remove',?2)", &.{ .{ .text = collection }, .{ .text = payload } });
    }
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    state.external_instance_edit.store(true, .release);
    _ = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(state.removes.load(.acquire) == 0 and try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id WHERE i.link_id='graph-series' AND b.conflicted=1 AND b.conflict_object IS NOT NULL") == 1, "independent exception edit with unchanged master changeKey prevents series deletion");
    }
    // A separate, confirmed event can be deleted normally while the series
    // conflict remains held.
    const disposable = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:graph-disposable\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nSUMMARY:Disposable\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, disposable);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    _ = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, true);
        defer db.close();
        const remove_seq = try scalarInt(db, "SELECT seq FROM items WHERE link_id='graph-disposable'");
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = remove_seq }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'remove',?2)", &.{ .{ .text = collection }, .{ .text = payload } });
    }
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const removed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(removed.graph_calendar.?.removed == 1 and state.removes.load(.acquire) == 1, "Graph confirmed event deletion uses its remote revision");
    const abandoned = try std.mem.replaceOwned(u8, arena, recurring, "graph-series", "graph-abandoned");
    try enqueuePimBody(arena, store, collection, "add", null, abandoned);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const invites_before = state.invites.load(.acquire);
    state.lost_override.store(true, .release);
    if (native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options)) |_| return error.ExpectedLostCalendarResponse else |_| {}
    {
        const db = try store.open(arena, true);
        defer db.close();
        const remove_seq = try scalarInt(db, "SELECT seq FROM items WHERE link_id='graph-abandoned'");
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .v = 1, .seq = remove_seq }, .{});
        try db.run("INSERT INTO queue(created_at,producer,collection,action,payload) VALUES(strftime('%Y-%m-%dT%H:%M:%fZ','now'),'fixture',?1,'remove',?2)", &.{ .{ .text = collection }, .{ .text = payload } });
    }
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const abandoned_removed = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(abandoned_removed.graph_calendar.?.removed == 1 and state.removes.load(.acquire) == 2 and state.invites.load(.acquire) == invites_before, "an abandoned Graph quiet series is deleted without sending invitations");
    const race_edit = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:graph-single\r\nDTSTART;VALUE=DATE:20261227\r\nDTEND;VALUE=DATE:20261229\r\nSUMMARY:My local Graph edit\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "update", seq, race_edit);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    state.race.store(true, .release);
    _ = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    {
        const db = try store.open(arena, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM items i JOIN bindings b ON b.item=i.id JOIN summary s ON s.item=i.id WHERE i.link_id='graph-single' AND s.title='My local Graph edit' AND b.conflicted=1 AND b.conflict_object IS NOT NULL") == 1, "Graph ETag race preserves local and remote event bodies");
        try check(try scalarInt(db, "SELECT count(*) FROM objects o WHERE refcount<>(SELECT count(*) FROM items WHERE object=o.id)+(SELECT count(*) FROM items WHERE conflict_object=o.id)+(SELECT count(*) FROM bindings WHERE base_object=o.id)+(SELECT count(*) FROM bindings WHERE shared_object=o.id)+(SELECT count(*) FROM bindings WHERE conflict_object=o.id)+(SELECT count(*) FROM queue WHERE object=o.id)") == 0, "Graph event and series operations preserve object pins");
    }
    const silent = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:graph-silent\r\nDTSTART:20261227T130000Z\r\nDTEND:20261227T133000Z\r\nSUMMARY:Silent import\r\nATTENDEE;SCHEDULE-AGENT=NONE:mailto:friend@example.invalid\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try enqueuePimBody(arena, store, collection, "add", null, silent);
    _ = try native_neverest.queue.drain(gpa, arena, owner);
    const creates_before = state.creates.load(.acquire);
    _ = try native_neverest.pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    try check(state.creates.load(.acquire) == creates_before, "Graph's unsupported silent meeting request is held before sending invitations");
    try check(server.errors.load(.acquire) == 0, "Graph calendar fixture received only expected authenticated requests");
    pass("native Outlook Calendar synchronizes events and recurring series, resumes interrupted exceptions and invitations, and blocks master and instance conflicts");
}

fn runNativeTests(gpa: Allocator, arena: Allocator, io: Io, root: []const u8, neverest_cli: ?[]const u8, server: ?[]const u8) !void {
    const native_root = try std.fs.path.join(arena, &.{ root, "native-neverest" });
    const native_full_root = try std.fs.path.join(arena, &.{ root, "native-neverest-full" });
    const smtp_root = try std.fs.path.join(arena, &.{ root, "native-neverest-smtp" });
    const graph_root = try std.fs.path.join(arena, &.{ root, "native-neverest-graph" });
    const gmail_root = try std.fs.path.join(arena, &.{ root, "native-neverest-gmail" });
    const imap_scope_root = try std.fs.path.join(arena, &.{ root, "native-imap-scope" });
    const http_scope_root = try std.fs.path.join(arena, &.{ root, "native-http-scope" });
    const named_root = try std.fs.path.join(arena, &.{ root, "native-named-sources" });
    const flags_root = try std.fs.path.join(arena, &.{ root, "native-imap-flags" });
    const search_root = try std.fs.path.join(arena, &.{ root, "native-imap-search" });
    const google_root = try std.fs.path.join(arena, &.{ root, "native-neverest-google" });
    const dav_root = try std.fs.path.join(arena, &.{ root, "native-neverest-dav" });
    const epoch_root = try std.fs.path.join(arena, &.{ root, "native-neverest-epoch" });
    const graph_contacts_root = try std.fs.path.join(arena, &.{ root, "native-neverest-graph-contacts" });
    const google_contacts_root = try std.fs.path.join(arena, &.{ root, "native-neverest-google-contacts" });
    const google_calendar_root = try std.fs.path.join(arena, &.{ root, "native-neverest-google-calendar-write" });
    const graph_calendar_root = try std.fs.path.join(arena, &.{ root, "native-neverest-graph-calendar-write" });
    try Io.Dir.createDirAbsolute(io, native_root, private_dir);
    try Io.Dir.createDirAbsolute(io, native_full_root, private_dir);
    try Io.Dir.createDirAbsolute(io, smtp_root, private_dir);
    try Io.Dir.createDirAbsolute(io, graph_root, private_dir);
    try Io.Dir.createDirAbsolute(io, gmail_root, private_dir);
    try Io.Dir.createDirAbsolute(io, imap_scope_root, private_dir);
    try Io.Dir.createDirAbsolute(io, http_scope_root, private_dir);
    try Io.Dir.createDirAbsolute(io, named_root, private_dir);
    try Io.Dir.createDirAbsolute(io, flags_root, private_dir);
    try Io.Dir.createDirAbsolute(io, search_root, private_dir);
    try Io.Dir.createDirAbsolute(io, google_root, private_dir);
    try Io.Dir.createDirAbsolute(io, dav_root, private_dir);
    try Io.Dir.createDirAbsolute(io, epoch_root, private_dir);
    try Io.Dir.createDirAbsolute(io, graph_contacts_root, private_dir);
    try Io.Dir.createDirAbsolute(io, google_contacts_root, private_dir);
    try Io.Dir.createDirAbsolute(io, google_calendar_root, private_dir);
    try Io.Dir.createDirAbsolute(io, graph_calendar_root, private_dir);
    try runNativePullTest(gpa, arena, io, native_root);
    try runNativeFullTest(gpa, arena, io, native_full_root);
    try runNativeImapScopeTest(gpa, arena, io, imap_scope_root, neverest_cli);
    try runNativeNamedSourcesTest(gpa, arena, io, named_root, neverest_cli, server);
    try runNativeImapFlagsTest(gpa, arena, io, flags_root);
    try runNativeImapSearchTest(gpa, arena, io, search_root);
    try runNativeImapEpochTest(gpa, arena, io, epoch_root);
    try runNativeSmtpTest(gpa, arena, io, smtp_root);
    try runNativeGraphTest(gpa, arena, io, graph_root);
    try runNativeGmailTest(gpa, arena, io, gmail_root);
    try runNativeHttpScopeTest(gpa, arena, io, http_scope_root);
    try runNativeGoogleTest(gpa, arena, io, google_root);
    try runNativeDavTest(gpa, arena, io, dav_root);
    try runNativeContactWritesTest(gpa, arena, io, graph_contacts_root, true);
    try runNativeContactWritesTest(gpa, arena, io, google_contacts_root, false);
    try runNativeGoogleCalendarWritesTest(gpa, arena, io, google_calendar_root);
    try runNativeGraphCalendarWritesTest(gpa, arena, io, graph_calendar_root);
}

fn runServerFullTest(arena: Allocator, io: Io, root: []const u8, server: []const u8) !void {
    var fixture = try Fixture.init(arena, io, root);
    defer fixture.deinit();
    var imap = try fake_imap_write.Server.init(io);
    defer imap.deinit();
    var task = try Io.concurrent(io, fake_imap_write.Server.serve, .{&imap});
    defer task.cancel(io) catch {};
    try fixture.dir.createDir(io, "tls", private_dir);
    var tls_dir = try fixture.dir.openDir(io, "tls", .{});
    defer tls_dir.close(io);
    var tls = try fixture_tls.Context.init(arena, io, tls_dir);
    defer tls.deinit();
    var dav_state: fake_graph.dav.State = .{};
    var dav_server = try fake_graph.Server.init(io, &tls);
    defer dav_server.deinit();
    var gmail_state = try fake_graph.gmail.State.init(io);
    dav_server.dav_state = &dav_state;
    dav_server.dav_plain = true;
    dav_server.gmail_state = &gmail_state;
    var dav_task = try Io.concurrent(io, fake_graph.Server.serve, .{ &dav_server, false });
    defer dav_task.cancel(io) catch {};
    var gmail_task = try Io.concurrent(io, fake_graph.Server.serve, .{ &dav_server, true });
    defer gmail_task.cancel(io) catch {};
    const dav_port = dav_server.watcher.socket.address.getPort();
    const name = "native-server";
    const base = "/accounts/native-server";
    const store_path = try std.json.Stringify.valueAlloc(arena, fixture.store, .{});
    try fixture.write("config/cairn/himalaya/config.toml", try std.fmt.allocPrint(arena,
        \\[accounts.native-server]
        \\default = true
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\mail.filter.since = "2026-01-01"
        \\message.send.save-copy = false
        \\imap.server = "imap://127.0.0.1:{d}"
        \\imap.starttls = false
        \\imap.sasl.plain.username = "fixture@example.invalid"
        \\imap.sasl.plain.password.raw = "fake-password"
        \\sources.contacts.carddav.home = "http://127.0.0.1:{d}/write-home/"
        \\sources.contacts.carddav.auth.bearer.token.raw = "fake-dav-token"
        \\sources.agenda.caldav.home = "http://127.0.0.1:{d}/write-cal-home/"
        \\sources.agenda.caldav.auth.bearer.token.raw = "fake-dav-token"
        \\[accounts.pim-only]
        \\pimdir.root = {s}
        \\sources.people.carddav.home = "http://127.0.0.1:{d}/direct-home/"
        \\sources.people.carddav.auth.bearer.token.raw = "fake-dav-token"
        \\[accounts.gmail-rest]
        \\pimdir.root = {s}
        \\email = "fixture@example.invalid"
        \\sources.google.gmail.auth.token.raw = "fake-gmail-token"
        \\sources.google.gmail.proxy.url = "http://127.0.0.1:{d}"
        \\sources.google.gmail.tls.cert = {s}
        \\sources.google.gmail.units-per-minute = 12000
        \\
    , .{ store_path, imap.port(), dav_port, dav_port, store_path, dav_port, store_path, dav_server.proxy.socket.address.getPort(), try std.json.Stringify.valueAlloc(arena, tls.ca_path, .{}) }));
    var backend = try Backend.start(&fixture, server, name);
    defer backend.deinit();
    errdefer backend.report();
    const api = backend.api;
    try api.waitHealth();
    try checkNativeBackend(&fixture);
    const verified = try api.json(struct { verified: bool }, .POST, base ++ "/check", "{}");
    try check(verified.verified, "Cairn checks IMAP and DAV sources using its native shared configuration");
    const initialized = try api.json(struct { ready: bool }, .POST, "/setup/initialize", "{\"account\":\"native-server\"}");
    try check(initialized.ready, "Cairn declares mail and PIM collections through the native account initializer");
    const initial = try api.json(struct { emails: []const Email }, .GET, base ++ "/emails?mailbox=INBOX", null);
    try check(initial.emails.len == 0, "account initialization does not fetch message bodies");
    const staged_draft = try api.json(Staged, .POST, base ++ "/drafts", "{\"subject\":\"Before first sync\",\"body\":\"Local draft\"}");
    try check(staged_draft.handle.len != 0, "a draft can be queued immediately after native declaration");
    const first_sync = try api.json(Ok, .POST, base ++ "/sync", null);
    try check(first_sync.ok and try imap.count(.drafts) == 1, "Cairn HTTP full sync retrieves the combined account and delivers its draft before an initial UIDVALIDITY checkpoint exists");
    const messages = (try api.json(struct { emails: []const Email }, .GET, base ++ "/emails?mailbox=INBOX", null)).emails;
    const first = try findEmail(messages, "Native first");
    const contacts = try api.json(struct { total: usize }, .GET, "/pim/contacts", null);
    const calendar = try api.json(struct { total: usize }, .GET, "/pim/calendar", null);
    try check(messages.len == 2 and contacts.total == 1 and calendar.total == 1, "one account sync hydrates mail, contact and calendar collections for the UI");
    {
        const db = try Db.open(fixture.io, arena, fixture.database, false);
        defer db.close();
        try check(try scalarInt(db, "SELECT count(*) FROM sources s JOIN collections c ON c.id=s.collection WHERE c.account='native-server' AND c.kind IN ('text/vcard','text/calendar') AND s.covered_at IS NOT NULL AND s.covered_since IS NULL") == 3, "a combined account's mail Date scope leaves both address books and its calendar coverage unbounded");
    }
    _ = try api.request(.POST, try std.fmt.allocPrint(arena, base ++ "/emails/{d}/flags", .{first.id}), "{\"mailbox\":\"INBOX\",\"add\":[\"\\\\Seen\"]}", true, .ok);
    _ = try api.request(.POST, try std.fmt.allocPrint(arena, base ++ "/emails/{d}/move", .{first.id}), "{\"from\":\"INBOX\",\"to\":\"Archive\"}", true, .ok);
    const config = try native_neverest.Config.load(arena, io, &.{}, try fixture.path("home"), try fixture.path("config"));
    const owner_store = try native_neverest.Store.fromConfig(config, arena, io, name);
    try enqueuePimBody(arena, owner_store, "native-server/contacts/a", "add", null, "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:new\r\nFN:New\r\nEMAIL:fixture@example.invalid\r\nEND:VCARD\r\n");
    const pushed = try api.json(Ok, .POST, base ++ "/sync", null);
    try check(pushed.ok and try imap.count(.archive) == 1 and try imap.count(.inbox) == 1 and dav_state.write_new.load(.acquire) == 4, "Cairn native full sync applies and pushes the queued mail move and DAV contact creation");
    const archive = (try api.json(struct { emails: []const Email }, .GET, base ++ "/emails?mailbox=Archive", null)).emails;
    try check(archive.len == 1 and hasFlag(archive[0].flags, "\\Seen"), "confirmed remote move preserves the newly set read flag");
    const pim_only = try api.json(Ok, .POST, "/pim/sync", "{\"account\":\"pim-only\"}");
    try check(pim_only.ok, "Cairn PIM sync supports a configured account without an IMAP or Graph mail source");
    const all_contacts = try api.json(struct { total: usize, items: []const struct { id: i64, account: []const u8, title: []const u8 } }, .GET, "/pim/contacts", null);
    try check(all_contacts.total == 3, "Cairn exposes both accounts' synchronized vCards");
    for (all_contacts.items) |contact| {
        if (!mem.eql(u8, contact.account, "pim-only")) continue;
        const detail = try api.json(struct { body: []const u8 }, .GET, try std.fmt.allocPrint(arena, "/pim/contacts/{d}", .{contact.id}), null);
        try check(mem.find(u8, detail.body, "FN:Direct DAV") != null, "PIM-only contact body is readable through the Cairn API");
        break;
    } else return error.TestFailed;
    const gmail_verified = try api.json(struct { verified: bool }, .POST, "/accounts/gmail-rest/check", "{}");
    try check(gmail_verified.verified, "Cairn checks Gmail REST using its source-specific proxy and CA settings");
    const gmail_initialized = try api.json(struct { ready: bool }, .POST, "/setup/initialize", "{\"account\":\"gmail-rest\"}");
    try check(gmail_initialized.ready, "the Cairn settings initializer declares Gmail label roles");
    const gmail_draft = try api.json(Staged, .POST, "/accounts/gmail-rest/drafts", "{\"subject\":\"REST UI draft\",\"body\":\"Local Gmail draft\"}");
    try check(gmail_draft.handle.len != 0, "the shared Cairn draft route resolves Gmail's DRAFT collection by its role");
    const gmail_synced = try api.json(Ok, .POST, "/accounts/gmail-rest/sync", null);
    try check(gmail_synced.ok and try gmail_state.count(.DRAFT) == 1 and (try api.json(struct { emails: []const Email }, .GET, "/accounts/gmail-rest/emails?mailbox=INBOX", null)).emails.len == 2, "Cairn backend full sync hydrates Gmail REST mail and delivers queued drafts");
    try check(dav_server.errors.load(.acquire) == 0, "native server DAV requests match the fake service");
    pass("Cairn's integrated Zig Neverest initializes accounts, fully synchronizes IMAP, Gmail REST and DAV, pushes queued changes and serves PIM-only accounts");
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 4 and mem.eql(u8, args[1], "--crash-writer")) return crashWriter(init, args[2], args[3]);
    if ((args.len == 2 or args.len == 3) and mem.eql(u8, args[1], "--native-only")) {
        const root = try newTestRoot(arena, io);
        defer Io.Dir.cwd().deleteTree(io, root) catch {};
        const neverest_cli = if (args.len == 3) try Io.Dir.cwd().realPathFileAlloc(io, args[2], arena) else null;
        return runNativeTests(init.gpa, arena, io, root, neverest_cli, null);
    }
    var server_path: ?[]const u8 = null;
    var cli_path: ?[]const u8 = null;
    var carillon_path: ?[]const u8 = null;
    var neverest_path: ?[]const u8 = null;
    var webview_driver: ?[]const u8 = null;
    var index: usize = 1;
    while (index + 1 < args.len) : (index += 2) {
        if (std.mem.eql(u8, args[index], "--server")) {
            server_path = args[index + 1];
        } else if (std.mem.eql(u8, args[index], "--himalaya")) {
            cli_path = args[index + 1];
        } else if (std.mem.eql(u8, args[index], "--carillon")) {
            carillon_path = args[index + 1];
        } else if (mem.eql(u8, args[index], "--neverest")) {
            neverest_path = args[index + 1];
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
    const neverest_cli = if (neverest_path) |path| try cwd.realPathFileAlloc(io, path, arena) else null;
    const root = try newTestRoot(arena, io);
    errdefer cwd.deleteTree(io, root) catch {};
    const outlook_root = try std.fs.path.join(arena, &.{ root, "outlook" });
    const imap_root = try std.fs.path.join(arena, &.{ root, "imap" });
    const multi_root = try std.fs.path.join(arena, &.{ root, "multi" });
    const recovery_root = try std.fs.path.join(arena, &.{ root, "recovery" });
    const full_server_root = try std.fs.path.join(arena, &.{ root, "server-full" });
    try Io.Dir.createDirAbsolute(io, outlook_root, private_dir);
    try Io.Dir.createDirAbsolute(io, imap_root, private_dir);
    try Io.Dir.createDirAbsolute(io, multi_root, private_dir);
    try Io.Dir.createDirAbsolute(io, recovery_root, private_dir);
    try Io.Dir.createDirAbsolute(io, full_server_root, private_dir);
    try runNativeTests(init.gpa, arena, io, root, neverest_cli, server);
    try runOutlookTest(arena, io, outlook_root, server, cli);
    try runBackgroundTest(arena, io, imap_root, server, carillon_cli);
    try runMultiAccountTest(arena, io, multi_root, server);
    try runServerFullTest(arena, io, full_server_root, server);
    try runQueueRecoveryTest(arena, io, recovery_root, server, cli);
    if (webview_driver) |path| {
        const ui_root = try std.fs.path.join(arena, &.{ root, "ui" });
        try Io.Dir.createDirAbsolute(io, ui_root, private_dir);
        try runMacosUiTest(arena, io, ui_root, server, cli, try cwd.realPathFileAlloc(io, path, arena));
    }
    try cwd.deleteTree(io, root);
    pass("temporary backend stopped and fake account, token, config and database removed");
}
