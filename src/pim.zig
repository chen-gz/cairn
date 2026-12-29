//! Contacts and calendar data in Neverest's shared pimdir store.
//! The local SQLite connection is read-only; Neverest owns synchronization.
const std = @import("std");
const neverest = @import("neverest.zig");
const cairn_config = @import("cairn_config.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    contacts,
    calendar,

    fn media(self: Kind) []const u8 {
        return switch (self) {
            .contacts => "text/vcard",
            .calendar => "text/calendar",
        };
    }
};

pub const Account = struct {
    name: []const u8,
    contacts: bool = false,
    calendar: bool = false,
};

pub const Collection = struct {
    id: []const u8,
    account: []const u8,
    name: []const u8,
    kind: []const u8,
    total: usize,
};

pub const Overview = struct {
    accounts: []const Account = &.{},
    collections: []const Collection = &.{},
};

pub const Item = struct {
    id: u64,
    collection: []const u8,
    account: []const u8,
    title: []const u8,
    component: []const u8,
    org: []const u8,
    location: []const u8,
    dtstart: []const u8,
    dtstart_tzid: []const u8,
    dtstart_value: []const u8,
    dtend: []const u8,
    recurring: u8,
    status: []const u8,
    hydrated: u8,
};

pub const List = struct {
    total: usize = 0,
    items: []const Item = &.{},
    offset: usize,
    limit: usize,
};

pub const Detail = struct {
    id: u64,
    body: []const u8,
};

fn hasDatabase(store: neverest.Store, arena: Allocator) !bool {
    const path = try store.dbPath(arena);
    _ = Io.Dir.cwd().statFile(store.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn configuredAccounts(store: neverest.Store, arena: Allocator) ![]const Account {
    const files = try store.configFiles(arena, "neverest");
    if (files.base == null and files.managed == null) return &.{};
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ store.neverest_bin, "--json", "--log-level", "off" });
    try files.appendArgs(arena, &argv);
    try argv.appendSlice(arena, &.{ "account", "list" });
    const result = try std.process.run(arena, store.io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    if (result.term != .exited or result.term.exited != 0) return error.SetupConfigInvalid;
    const Parsed = struct { accounts: []const struct {
        name: []const u8,
        backends: []const []const u8 = &.{},
    } };
    const parsed = try std.json.parseFromSliceLeaky(Parsed, arena, result.stdout, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    var found: std.ArrayList(Account) = .empty;
    const loaded = try cairn_config.load(arena, store.io, store.home_dir, store.xdg_config_home);
    const definitions = try cairn_config.merge(arena, loaded);
    for (parsed.accounts) |row| {
        var account: Account = .{ .name = row.name };
        for (row.backends) |backend| {
            if (std.mem.eql(u8, backend, "carddav") or std.mem.eql(u8, backend, "gpeople") or std.mem.eql(u8, backend, "msgraph")) account.contacts = true;
            if (std.mem.eql(u8, backend, "caldav") or std.mem.eql(u8, backend, "gcal") or std.mem.eql(u8, backend, "msgraph")) account.calendar = true;
        }
        for (definitions) |definition| {
            if (definition.provider == .outlook and std.mem.eql(u8, definition.name, row.name)) {
                account.contacts = definition.sync_contacts;
                account.calendar = definition.sync_calendar;
                break;
            }
        }
        if (account.contacts or account.calendar) try found.append(arena, account);
    }
    return found.items;
}

pub fn overview(store: neverest.Store, arena: Allocator) !Overview {
    const accounts = try configuredAccounts(store, arena);
    if (!try hasDatabase(store, arena)) return .{ .accounts = accounts };
    const json = try store.queryJson(arena,
        \\SELECT c.id, c.account, coalesce(c.name, c.id) AS name, c.kind,
        \\       (SELECT count(*) FROM items i WHERE i.collection = c.id AND i.deleted = 0) AS total
        \\FROM collections c
        \\WHERE c.kind IN ('text/vcard', 'text/calendar') AND c.account IS NOT NULL
        \\ORDER BY c.account, c.name, c.id;
    );
    return .{
        .accounts = accounts,
        .collections = try std.json.parseFromSliceLeaky([]const Collection, arena, json, .{ .allocate = .alloc_always }),
    };
}

pub fn list(store: neverest.Store, arena: Allocator, kind: Kind, collection: ?[]const u8, query: ?[]const u8, limit: usize, offset: usize) !List {
    if (limit == 0 or limit > 200) return error.InvalidArg;
    if (!try hasDatabase(store, arena)) return .{ .limit = limit, .offset = offset };
    const collection_clause = if (collection) |id| try std.fmt.allocPrint(arena, " AND c.id = {s}", .{try neverest.sqlQuote(arena, id)}) else "";
    const search_clause = if (query) |value| blk: {
        const pattern = try neverest.sqlLikePattern(arena, value);
        break :blk try std.fmt.allocPrint(arena, " AND (s.title LIKE {s} ESCAPE '\\' OR s.org LIKE {s} ESCAPE '\\' OR s.location LIKE {s} ESCAPE '\\')", .{ pattern, pattern, pattern });
    } else "";
    const from = try std.fmt.allocPrint(arena,
        \\ FROM items i JOIN collections c ON c.id = i.collection
        \\ LEFT JOIN summary s ON s.item = i.id
        \\ WHERE c.kind = '{s}' AND c.account IS NOT NULL AND i.deleted = 0 {s} {s}
    , .{ kind.media(), collection_clause, search_clause });
    const count_json = try store.queryJson(arena, try std.fmt.allocPrint(arena, "SELECT count(*) AS total {s}", .{from}));
    const counts = try std.json.parseFromSliceLeaky([]struct { total: usize }, arena, count_json, .{});
    const order = switch (kind) {
        .contacts => "lower(coalesce(s.title, '')), i.id",
        .calendar => "coalesce(nullif(s.dtstart, ''), i.sort_key, '') DESC, i.id",
    };
    const sql = try std.fmt.allocPrint(arena,
        \\SELECT i.id, c.id AS collection, c.account,
        \\  coalesce(s.title, '') AS title, coalesce(s.component, '') AS component,
        \\  coalesce(s.org, '') AS org, coalesce(s.location, '') AS location,
        \\  coalesce(s.dtstart, '') AS dtstart, coalesce(s.dtstart_tzid, '') AS dtstart_tzid,
        \\  coalesce(s.dtstart_value, '') AS dtstart_value, coalesce(s.dtend, '') AS dtend,
        \\  coalesce(s.recurring, 0) AS recurring, coalesce(s.status, '') AS status,
        \\  (i.object IS NOT NULL) AS hydrated
        \\{s} ORDER BY {s} LIMIT {d} OFFSET {d};
    , .{ from, order, limit, offset });
    const json = try store.queryJson(arena, sql);
    return .{
        .total = counts[0].total,
        .items = try std.json.parseFromSliceLeaky([]const Item, arena, json, .{ .allocate = .alloc_always }),
        .offset = offset,
        .limit = limit,
    };
}

pub fn detail(store: neverest.Store, arena: Allocator, kind: Kind, id: u64) !?Detail {
    if (!try hasDatabase(store, arena)) return null;
    const sql = try std.fmt.allocPrint(arena,
        \\SELECT o.hash AS hash FROM items i
        \\JOIN collections c ON c.id = i.collection
        \\LEFT JOIN objects o ON o.id = i.object
        \\WHERE i.id = {d} AND i.deleted = 0 AND c.kind = '{s}' AND c.account IS NOT NULL LIMIT 1;
    , .{ id, kind.media() });
    const json = try store.queryJson(arena, sql);
    const rows = try std.json.parseFromSliceLeaky([]struct { hash: ?[]const u8 }, arena, json, .{ .allocate = .alloc_always });
    if (rows.len == 0) return null;
    const hash = rows[0].hash orelse return error.BodyNotHydrated;
    const path = try store.objectPath(arena, hash);
    const body = Io.Dir.cwd().readFileAlloc(store.io, path, arena, .limited(neverest.max_object_bytes)) catch |err| switch (err) {
        error.FileNotFound => return error.BodyNotHydrated,
        else => return err,
    };
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidPimBody;
    return .{ .id = id, .body = body };
}

pub fn sync(store: neverest.Store, arena: Allocator, account: []const u8) ![]u8 {
    const accounts = try configuredAccounts(store, arena);
    for (accounts) |candidate| {
        if (std.mem.eql(u8, candidate.name, account)) {
            _ = try Io.Dir.cwd().createDirPathStatus(store.io, store.store_root, .fromMode(0o700));
            return store.syncPimAccount(arena, account);
        }
    }
    return error.AccountNotFound;
}

test "contacts and calendars are separately paged and object reads stay within their media kind" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store: neverest.Store = .{ .io = io, .store_root = root, .home_dir = root, .xdg_config_home = root };
    try neverest.sqlite.seedTestDatabase(arena, try store.dbPath(arena),
        \\CREATE TABLE collections (id TEXT, account TEXT, kind TEXT, name TEXT);
        \\CREATE TABLE items (id INTEGER, collection TEXT, deleted INTEGER, object INTEGER, sort_key TEXT);
        \\CREATE TABLE objects (id INTEGER, hash TEXT);
        \\CREATE TABLE summary (item INTEGER, title TEXT, component TEXT, org TEXT, location TEXT,
        \\dtstart TEXT, dtstart_tzid TEXT, dtstart_value TEXT, dtend TEXT, recurring INTEGER, status TEXT);
        \\INSERT INTO collections VALUES ('a/cards','a','text/vcard','Family'), ('a/events','a','text/calendar','Calendar'), ('a/inbox','a','message/rfc822','Inbox');
        \\INSERT INTO items VALUES (1,'a/cards',0,1,'Alice'), (2,'a/events',0,NULL,'20261203'), (3,'a/cards',1,NULL,'Deleted'), (4,'a/inbox',0,NULL,'Mail');
        \\INSERT INTO summary (item,title,component,org) VALUES (1,'Alice','VCARD','Example');
        \\INSERT INTO summary (item,title,component,dtstart,recurring) VALUES (2,'Meeting','VEVENT','20261203T120000Z',1);
        \\INSERT INTO objects VALUES (1,'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
    );
    try tmp.dir.createDirPath(io, "objects/aa");
    try tmp.dir.writeFile(io, .{ .sub_path = "objects/aa/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .data = "BEGIN:VCARD\r\nFN:Alice\r\nEND:VCARD\r\n" });
    const info = try overview(store, arena);
    try std.testing.expectEqual(@as(usize, 2), info.collections.len);
    const cards = try list(store, arena, .contacts, "a/cards", "Example", 1, 0);
    try std.testing.expectEqual(@as(usize, 1), cards.total);
    try std.testing.expectEqualStrings("Alice", cards.items[0].title);
    const events = try list(store, arena, .calendar, null, null, 10, 0);
    try std.testing.expectEqual(@as(usize, 1), events.total);
    try std.testing.expectEqual(@as(u8, 1), events.items[0].recurring);
    try std.testing.expect((try list(store, arena, .contacts, null, "100%_", 10, 0)).items.len == 0);
    try std.testing.expect((try detail(store, arena, .calendar, 1)) == null);
    try std.testing.expectError(error.BodyNotHydrated, detail(store, arena, .calendar, 2));
    try std.testing.expectEqualStrings("BEGIN:VCARD\r\nFN:Alice\r\nEND:VCARD\r\n", (try detail(store, arena, .contacts, 1)).?.body);
}

test "configured PIM-only accounts can initialize and sync through Neverest" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "neverest");
    try tmp.dir.writeFile(io, .{ .sub_path = "neverest/config.toml", .data = try std.fmt.allocPrint(arena, "[accounts.dav]\nstore.root = \"{s}\"\n", .{root}) });
    const script =
        \\#!/bin/sh
        \\case " $* " in
        \\  *" account list "*) printf '%s' '{"accounts":[{"name":"dav","backends":["caldav","carddav"]},{"name":"mail","backends":["imap"]}]}' ;;
        \\  *" -a dav sync --init "*) printf '%s' '{"accounts":[]}' ;;
        \\  *) exit 1 ;;
        \\esac
    ;
    const file = try tmp.dir.createFile(io, "neverest-fixture", .{ .permissions = .fromMode(0o700) });
    try file.writeStreamingAll(io, script);
    file.close(io);
    const store: neverest.Store = .{
        .io = io,
        .store_root = root,
        .home_dir = root,
        .xdg_config_home = root,
        .neverest_bin = try std.fs.path.join(arena, &.{ root, "neverest-fixture" }),
    };
    const info = try overview(store, arena);
    try std.testing.expectEqual(@as(usize, 1), info.accounts.len);
    try std.testing.expect(info.accounts[0].calendar and info.accounts[0].contacts);
    try std.testing.expectError(error.AccountNotFound, sync(store, arena, "mail"));
    const result = try std.json.parseFromSliceLeaky(struct { ok: bool }, arena, try sync(store, arena, "dav"), .{ .ignore_unknown_fields = true });
    try std.testing.expect(result.ok);
}
