const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const mem = std.mem;
const ascii = std.ascii;
const Allocator = mem.Allocator;

const neverest = @import("neverest.zig");
const watcher = @import("watcher.zig");

pub const web_assets = struct {
    pub const index_html = @embedFile("web/index.html");
    pub const styles_css = @embedFile("web/styles.css");
    pub const mobile_css = @embedFile("web/mobile.css");
    pub const app_js =
        "(() => {\n" ++
        @embedFile("web/js/01-core.js") ++
        @embedFile("web/js/02-reader.js") ++
        @embedFile("web/js/03-queue.js") ++
        @embedFile("web/js/04-actions.js") ++
        @embedFile("web/js/05-layout.js") ++
        @embedFile("web/js/06-search-modal.js") ++
        @embedFile("web/js/07-shortcuts.js") ++
        @embedFile("web/js/08-compose.js") ++
        @embedFile("web/js/09-settings-init.js") ++
        "})();\n";
};
const max_request_body: usize = 1024 * 1024; // 1 MiB
const max_concurrent_conns: usize = 64;
const max_sse_conns: usize = 16;
const sse_heartbeat_secs: i64 = 25;
const socket_io_timeout_ms: i32 = 30_000;

pub const RequestHeaders = struct {
    authorization: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    host: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};

pub fn isLoopbackHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (Io.net.IpAddress.parseIp4(host, 0)) |addr| {
        return addr.ip4.bytes[0] == 127;
    } else |_| {}
    const v6 = if (host[0] == '[') blk: {
        if (host.len < 3 or host[host.len - 1] != ']') return false;
        break :blk host[1 .. host.len - 1];
    } else host;
    if (Io.net.IpAddress.parseIp6(v6, 0)) |addr| {
        const ipv6_loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        return mem.eql(u8, &addr.ip6.bytes, &ipv6_loopback);
    } else |_| {}
    return false;
}

pub fn normalizeListenHost(host: []const u8) []const u8 {
    if (ascii.eqlIgnoreCase(host, "localhost")) return "127.0.0.1";
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        return host[1 .. host.len - 1];
    }
    return host;
}

pub const ServerConfig = struct {
    listen_host: []const u8 = "127.0.0.1",
    listen_port: u16 = 3579,
    allowed_hosts: []const u8 = "",
    store_root: []const u8,
    home_dir: []const u8 = "",
    xdg_config_home: []const u8 = "",
    default_account: ?[]const u8 = null,
    api_token: ?[]const u8 = null,
    neverest_bin: []const u8 = "neverest",
    himalaya_bin: []const u8 = "himalaya",
};

pub const MailboxesResult = struct {
    account: []const u8,
    mailboxes: []neverest.MailboxInfo,
};

pub const FlagUpdateBody = struct {
    mailbox: []const u8 = "INBOX",
    add: []const []const u8 = &.{},
    remove: []const []const u8 = &.{},
};

pub const MoveEmailBody = struct {
    from: []const u8 = "INBOX",
    to: []const u8,
};

pub const Route = union(enum) {
    index,
    styles_css,
    mobile_css,
    app_js,
    health,
    events,
    accounts,
    sync: struct {
        account: ?[]const u8,
        mode: neverest.SyncMode,
    },
    mailboxes: struct {
        account: ?[]const u8,
    },
    list_emails: struct {
        account: ?[]const u8,
        mailbox: []const u8,
        limit: usize,
        offset: usize,
        query: ?[]const u8,
        scope: neverest.SearchScope,
    },
    get_email: struct {
        account: ?[]const u8,
        mailbox: ?[]const u8,
        id: u64,
    },
    update_flags: struct {
        account: ?[]const u8,
        id: u64,
    },
    move_email: struct {
        account: ?[]const u8,
        id: u64,
    },
    delete_email: struct {
        account: ?[]const u8,
        mailbox: []const u8,
        id: u64,
    },
    list_queue: struct {
        account: ?[]const u8,
    },
    get_queue_email: struct {
        account: ?[]const u8,
        row: []const u8,
    },
    cancel_queue: struct {
        account: ?[]const u8,
        row: []const u8,
    },
    send_email: struct {
        account: ?[]const u8,
    },
    save_draft: struct {
        account: ?[]const u8,
    },
    not_found,
    bad_request: []const u8,
};

pub const Response = struct {
    status: http.Status,
    body: []const u8,
    content_type: []const u8 = "application/json; charset=utf-8",
};

pub const Backend = struct {
    ctx: *anyopaque,
    list_accounts: *const fn (ctx: *anyopaque, arena: Allocator) anyerror![]neverest.AccountInfo,
    list_mailboxes: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8) anyerror!MailboxesResult,
    sync_store: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mode: neverest.SyncMode) anyerror![]u8,
    list_emails: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, limit: usize, offset: usize, query: ?[]const u8, scope: neverest.SearchScope) anyerror!neverest.ListResult,
    get_email: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: ?[]const u8, id: u64) anyerror!?neverest.EmailResponse,
    update_flags: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, id: u64, add: []const []const u8, remove: []const []const u8) anyerror![]u8,
    move_email: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, from_mb: []const u8, to_mb: []const u8, id: u64) anyerror![]u8,
    delete_email: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, id: u64) anyerror![]u8,
    list_queue: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8) anyerror![]u8,
    get_queue_email: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, row: []const u8) anyerror!?neverest.QueueEmailResponse,
    cancel_queue: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, row: []const u8) anyerror![]u8,
    send_email: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, req: neverest.SendEmailRequest) anyerror![]u8,
    save_draft: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, req: neverest.SendEmailRequest) anyerror![]u8,
};

pub const NeverestBackend = struct {
    store: neverest.Store,
    home_dir: []const u8 = "",

    pub fn backend(self: *NeverestBackend) Backend {
        return .{
            .ctx = self,
            .list_accounts = listAccountsImpl,
            .list_mailboxes = listMailboxesImpl,
            .sync_store = syncStoreImpl,
            .list_emails = listEmailsImpl,
            .get_email = getEmailImpl,
            .update_flags = updateFlagsImpl,
            .move_email = moveEmailImpl,
            .delete_email = deleteEmailImpl,
            .list_queue = listQueueImpl,
            .get_queue_email = getQueueEmailImpl,
            .cancel_queue = cancelQueueImpl,
            .send_email = sendEmailImpl,
            .save_draft = saveDraftImpl,
        };
    }

    fn listAccountsImpl(ctx: *anyopaque, arena: Allocator) anyerror![]neverest.AccountInfo {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        const accounts = try self.store.listAccounts(arena);
        for (accounts) |*acc| {
            const from = self.store.readFromHeader(arena, self.home_dir, acc.name) catch continue;
            const bare = neverest.Store.extractBareEmail(from);
            if (bare.len > 0) acc.email = bare;
        }
        return accounts;
    }

    fn listMailboxesImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8) anyerror!MailboxesResult {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        const res = try self.store.listMailboxes(arena, account);
        return .{ .account = res.account, .mailboxes = res.mailboxes };
    }

    fn syncStoreImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mode: neverest.SyncMode) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.sync(arena, account, mode);
    }

    fn listEmailsImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, limit: usize, offset: usize, query: ?[]const u8, scope: neverest.SearchScope) anyerror!neverest.ListResult {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.listEmails(arena, account, mailbox, limit, offset, query, scope);
    }

    fn getEmailImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: ?[]const u8, id: u64) anyerror!?neverest.EmailResponse {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.getEmail(arena, account, mailbox, id);
    }

    fn updateFlagsImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, id: u64, add: []const []const u8, remove: []const []const u8) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.updateFlags(arena, account, mailbox, id, add, remove);
    }

    fn moveEmailImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, from_mb: []const u8, to_mb: []const u8, id: u64) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.moveEmail(arena, account, from_mb, to_mb, id);
    }

    fn deleteEmailImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, id: u64) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.deleteEmail(arena, account, mailbox, id);
    }

    fn listQueueImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.listQueue(arena, account);
    }

    fn getQueueEmailImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, row: []const u8) anyerror!?neverest.QueueEmailResponse {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.getQueueEmail(arena, account, row);
    }

    fn cancelQueueImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, row: []const u8) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.cancelQueue(arena, account, row);
    }

    fn sendEmailImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, req: neverest.SendEmailRequest) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.sendEmail(arena, self.home_dir, account, req);
    }

    fn saveDraftImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, req: neverest.SendEmailRequest) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.saveDraft(arena, self.home_dir, account, req);
    }
};

pub fn parseRoute(arena: Allocator, target: []const u8, method: http.Method) !Route {
    const q_idx = mem.findScalar(u8, target, '?');
    const path_raw = if (q_idx) |i| target[0..i] else target;
    const query = if (q_idx) |i| target[i + 1 ..] else "";
    const path = if (path_raw.len > 1 and path_raw[path_raw.len - 1] == '/')
        path_raw[0 .. path_raw.len - 1]
    else
        path_raw;

    if (mem.eql(u8, path, "/") or mem.eql(u8, path, "/index.html")) return .index;
    if (mem.eql(u8, path, "/assets/styles.css")) return .styles_css;
    if (mem.eql(u8, path, "/assets/mobile.css")) return .mobile_css;
    if (mem.eql(u8, path, "/assets/app.js")) return .app_js;
    if (mem.eql(u8, path, "/health")) return .health;
    if (mem.eql(u8, path, "/events")) return .events;
    if (mem.eql(u8, path, "/accounts")) return .accounts;

    var scoped_account: ?[]const u8 = null;
    var sub_path = path;

    if (mem.startsWith(u8, path, "/accounts/")) {
        const rest = path["/accounts/".len..];
        const slash = mem.findScalar(u8, rest, '/') orelse return .not_found;
        const acc_raw = rest[0..slash];
        if (acc_raw.len == 0) return .not_found;
        scoped_account = try percentDecodePath(arena, acc_raw);
        sub_path = rest[slash..];
    }

    const account: ?[]const u8 = if (scoped_account) |a|
        a
    else if (getQueryParam(query, "account")) |raw_acc| blk: {
        const decoded = try percentDecodeQuery(arena, raw_acc);
        break :blk if (decoded.len == 0) null else decoded;
    } else null;

    if (mem.eql(u8, sub_path, "/sync")) {
        if (parseBoolParam(getQueryParam(query, "queue_only")) and parseBoolParam(getQueryParam(query, "intents_only"))) return .{ .bad_request = "conflicting sync modes" };
        return .{ .sync = .{
            .account = account,
            .mode = if (parseBoolParam(getQueryParam(query, "queue_only"))) .queue_only else if (parseBoolParam(getQueryParam(query, "intents_only"))) .intents_only else .full,
        } };
    }

    if (mem.eql(u8, sub_path, "/send")) {
        return .{ .send_email = .{ .account = account } };
    }

    if (mem.eql(u8, sub_path, "/drafts")) {
        return .{ .save_draft = .{ .account = account } };
    }

    if (mem.eql(u8, sub_path, "/mailboxes")) {
        return .{ .mailboxes = .{ .account = account } };
    }

    if (mem.eql(u8, sub_path, "/queue")) {
        return .{ .list_queue = .{ .account = account } };
    }

    if (mem.startsWith(u8, sub_path, "/queue/")) {
        const row_raw = sub_path["/queue/".len..];
        if (row_raw.len == 0 or mem.findScalar(u8, row_raw, '/') != null) return .not_found;
        const row = try percentDecodePath(arena, row_raw);
        if (method == .DELETE) {
            return .{ .cancel_queue = .{
                .account = account,
                .row = row,
            } };
        }
        return .{ .get_queue_email = .{
            .account = account,
            .row = row,
        } };
    }

    const mailbox_raw_opt: ?[]const u8 = if (getQueryParam(query, "mailbox")) |raw_mb| blk: {
        const decoded = try percentDecodeQuery(arena, raw_mb);
        break :blk if (decoded.len == 0) null else decoded;
    } else null;
    const mailbox = mailbox_raw_opt orelse "INBOX";

    if (mem.eql(u8, sub_path, "/emails")) {
        var limit: usize = 20;
        var offset: usize = 0;
        if (getQueryParam(query, "limit")) |s| {
            limit = std.fmt.parseInt(usize, s, 10) catch return .{ .bad_request = "invalid limit parameter" };
            if (limit == 0 or limit > 200) return .{ .bad_request = "limit must be between 1 and 200" };
        }
        if (getQueryParam(query, "offset")) |s| {
            offset = std.fmt.parseInt(usize, s, 10) catch return .{ .bad_request = "invalid offset parameter" };
        }
        const query_param: ?[]const u8 = if (getQueryParam(query, "q")) |raw_q| blk: {
            const decoded = try percentDecodeQuery(arena, raw_q);
            const trimmed = mem.trim(u8, decoded, " \t\r\n");
            break :blk if (trimmed.len == 0) null else trimmed;
        } else null;
        const scope: neverest.SearchScope = if (getQueryParam(query, "scope")) |s| blk: {
            if (mem.eql(u8, s, "mailbox")) break :blk .mailbox;
            if (mem.eql(u8, s, "account")) break :blk .account;
            if (mem.eql(u8, s, "all")) break :blk .all;
            if (mem.eql(u8, s, "inboxes")) break :blk .inboxes;
            return .{ .bad_request = "scope must be mailbox, account, all, or inboxes" };
        } else if (query_param != null)
            (if (scoped_account != null or account != null) .account else .all)
        else
            .mailbox;
        return .{ .list_emails = .{
            .account = account,
            .mailbox = mailbox,
            .limit = limit,
            .offset = offset,
            .query = query_param,
            .scope = scope,
        } };
    }

    if (mem.startsWith(u8, sub_path, "/emails/")) {
        const rest = sub_path["/emails/".len..];
        if (rest.len == 0) return .not_found;

        if (mem.findScalar(u8, rest, '/')) |slash| {
            const id_str = rest[0..slash];
            const action = rest[slash + 1 ..];
            const id = std.fmt.parseInt(u64, id_str, 10) catch return .{ .bad_request = "invalid email id" };
            if (id == 0) return .{ .bad_request = "id must be greater than 0" };
            if (mem.eql(u8, action, "flags")) {
                return .{ .update_flags = .{ .account = account, .id = id } };
            }
            if (mem.eql(u8, action, "move")) {
                return .{ .move_email = .{ .account = account, .id = id } };
            }
            return .not_found;
        }

        const id = std.fmt.parseInt(u64, rest, 10) catch return .{ .bad_request = "invalid email id" };
        if (id == 0) return .{ .bad_request = "id must be greater than 0" };
        if (method == .DELETE) {
            const required_mb = mailbox_raw_opt orelse return .{ .bad_request = "mailbox query parameter is required for DELETE" };
            return .{ .delete_email = .{
                .account = account,
                .mailbox = required_mb,
                .id = id,
            } };
        }
        return .{ .get_email = .{
            .account = account,
            .mailbox = mailbox_raw_opt,
            .id = id,
        } };
    }

    return .not_found;
}

pub fn dispatch(
    arena: Allocator,
    method: http.Method,
    target: []const u8,
    req_body: []const u8,
    headers: RequestHeaders,
    api_token: ?[]const u8,
    backend: Backend,
) !Response {
    const route = try parseRoute(arena, target, method);

    const method_ok = switch (route) {
        .sync, .update_flags, .move_email, .send_email, .save_draft => method == .POST,
        .delete_email, .cancel_queue => method == .DELETE,
        .not_found, .bad_request => true,
        else => method == .GET or method == .HEAD,
    };
    if (!method_ok) {
        return .{
            .status = .method_not_allowed,
            .body = try jsonError(arena, "method not allowed"),
        };
    }

    switch (route) {
        .index => return .{
            .status = .ok,
            .body = web_assets.index_html,
            .content_type = "text/html; charset=utf-8",
        },
        .styles_css => return .{
            .status = .ok,
            .body = web_assets.styles_css,
            .content_type = "text/css; charset=utf-8",
        },
        .mobile_css => return .{
            .status = .ok,
            .body = web_assets.mobile_css,
            .content_type = "text/css; charset=utf-8",
        },
        .app_js => return .{
            .status = .ok,
            .body = web_assets.app_js,
            .content_type = "application/javascript; charset=utf-8",
        },
        .health => return .{
            .status = .ok,
            .body = "{\"status\":\"ok\",\"service\":\"cairn\",\"protocol\":2}",
        },
        else => {},
    }

    if (api_token) |expected| {
        const authed = if (route == .events)
            checkBearerToken(headers.authorization, expected) or checkQueryToken(arena, target, expected)
        else
            checkBearerToken(headers.authorization, expected);
        if (!authed) {
            return .{
                .status = .unauthorized,
                .body = try jsonError(arena, "unauthorized"),
            };
        }
    }

    // CSRF protection for mutating routes: reject cross-origin browser requests.
    const is_mutating = (method == .POST or method == .DELETE);
    if (is_mutating and !checkSameOrigin(headers.origin, headers.host)) {
        return .{
            .status = .forbidden,
            .body = try jsonError(arena, "cross-origin request blocked"),
        };
    }

    // Require application/json on JSON POST routes to block text/plain CSRF simple requests.
    if (route == .update_flags or route == .move_email or route == .send_email or route == .save_draft) {
        if (!isJsonContentType(headers.content_type)) {
            return .{
                .status = .unsupported_media_type,
                .body = try jsonError(arena, "Content-Type must be application/json"),
            };
        }
    }

    switch (route) {
        .index, .styles_css, .mobile_css, .app_js, .health => unreachable,
        .events => return .{
            .status = .ok,
            .body = "",
            .content_type = "text/event-stream; charset=utf-8",
        },
        .not_found => return .{
            .status = .not_found,
            .body = try jsonError(arena, "not found"),
        },
        .bad_request => |msg| return .{
            .status = .bad_request,
            .body = try jsonError(arena, msg),
        },
        .accounts => {
            const accounts = backend.list_accounts(backend.ctx, arena) catch |err| {
                return backendErrorResponse(arena, err);
            };
            const body = try std.json.Stringify.valueAlloc(arena, .{ .accounts = accounts }, .{});
            return .{ .status = .ok, .body = body };
        },
        .mailboxes => |params| {
            const res = backend.list_mailboxes(backend.ctx, arena, params.account) catch |err| {
                return backendErrorResponse(arena, err);
            };
            const body = try std.json.Stringify.valueAlloc(arena, .{
                .account = res.account,
                .mailboxes = res.mailboxes,
            }, .{});
            return .{ .status = .ok, .body = body };
        },
        .sync => |params| {
            const body = backend.sync_store(backend.ctx, arena, params.account, params.mode) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
        .list_emails => |params| {
            const result = backend.list_emails(backend.ctx, arena, params.account, params.mailbox, params.limit, params.offset, params.query, params.scope) catch |err| {
                return backendErrorResponse(arena, err);
            };
            const body = try std.json.Stringify.valueAlloc(arena, result, .{});
            return .{ .status = .ok, .body = body };
        },
        .get_email => |params| {
            const maybe_email = backend.get_email(backend.ctx, arena, params.account, params.mailbox, params.id) catch |err| {
                return backendErrorResponse(arena, err);
            };
            const email = maybe_email orelse {
                return .{
                    .status = .not_found,
                    .body = try jsonError(arena, "email not found"),
                };
            };
            const body = try std.json.Stringify.valueAlloc(arena, email, .{});
            return .{ .status = .ok, .body = body };
        },
        .update_flags => |params| {
            const parsed = std.json.parseFromSliceLeaky(FlagUpdateBody, arena, req_body, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch {
                return .{
                    .status = .bad_request,
                    .body = try jsonError(arena, "invalid flags JSON body"),
                };
            };
            if (parsed.add.len == 0 and parsed.remove.len == 0) {
                return .{
                    .status = .bad_request,
                    .body = try jsonError(arena, "add or remove must be non-empty"),
                };
            }
            const body = backend.update_flags(backend.ctx, arena, params.account, parsed.mailbox, params.id, parsed.add, parsed.remove) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
        .move_email => |params| {
            const parsed = std.json.parseFromSliceLeaky(MoveEmailBody, arena, req_body, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch {
                return .{
                    .status = .bad_request,
                    .body = try jsonError(arena, "invalid move JSON body"),
                };
            };
            const body = backend.move_email(backend.ctx, arena, params.account, parsed.from, parsed.to, params.id) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
        .delete_email => |params| {
            const body = backend.delete_email(backend.ctx, arena, params.account, params.mailbox, params.id) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
        .list_queue => |params| {
            const body = backend.list_queue(backend.ctx, arena, params.account) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
        .get_queue_email => |params| {
            const maybe_email = backend.get_queue_email(backend.ctx, arena, params.account, params.row) catch |err| {
                return backendErrorResponse(arena, err);
            };
            const email = maybe_email orelse {
                return .{
                    .status = .not_found,
                    .body = try jsonError(arena, "queued email not found"),
                };
            };
            const body = try std.json.Stringify.valueAlloc(arena, email, .{});
            return .{ .status = .ok, .body = body };
        },
        .cancel_queue => |params| {
            const body = backend.cancel_queue(backend.ctx, arena, params.account, params.row) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
        .send_email => |params| {
            const parsed = std.json.parseFromSliceLeaky(neverest.SendEmailRequest, arena, req_body, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch {
                return .{
                    .status = .bad_request,
                    .body = try jsonError(arena, "invalid send JSON body"),
                };
            };
            if (mem.trim(u8, parsed.to, " \t\r\n").len == 0) {
                return .{
                    .status = .bad_request,
                    .body = try jsonError(arena, "recipient 'to' is required"),
                };
            }
            const body = backend.send_email(backend.ctx, arena, params.account, parsed) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
        .save_draft => |params| {
            const parsed = std.json.parseFromSliceLeaky(neverest.SendEmailRequest, arena, req_body, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch {
                return .{
                    .status = .bad_request,
                    .body = try jsonError(arena, "invalid draft JSON body"),
                };
            };
            const body = backend.save_draft(backend.ctx, arena, params.account, parsed) catch |err| {
                return backendErrorResponse(arena, err);
            };
            return .{ .status = .ok, .body = body };
        },
    }
}

fn backendErrorResponse(arena: Allocator, err: anyerror) !Response {
    if (err == neverest.StoreError.AccountNotFound) {
        return .{
            .status = .not_found,
            .body = try jsonError(arena, "account not found"),
        };
    }
    if (err == neverest.StoreError.AmbiguousEmailId) {
        return .{
            .status = .conflict,
            .body = try jsonError(arena, "email id exists in multiple mailboxes; specify ?mailbox="),
        };
    }
    if (err == neverest.StoreError.BodyNotHydrated) {
        return .{
            .status = .not_found,
            .body = try jsonError(arena, "email body not hydrated locally; run POST /sync"),
        };
    }
    if (err == neverest.StoreError.InvalidArg) {
        return .{
            .status = .bad_request,
            .body = try jsonError(arena, "invalid argument"),
        };
    }
    if (err == neverest.StoreError.InvalidSqlInput) {
        return .{
            .status = .bad_request,
            .body = try jsonError(arena, "invalid query parameter"),
        };
    }
    if (err == neverest.StoreError.InvalidObjectHash) {
        return .{
            .status = .bad_request,
            .body = try jsonError(arena, "invalid object hash"),
        };
    }
    if (err == neverest.StoreError.SyncInProgress) {
        return .{ .status = .conflict, .body = try jsonError(arena, "sync already in progress") };
    }
    if (err == neverest.StoreError.StoreConfigMismatch) {
        return .{ .status = .conflict, .body = try jsonError(arena, "CLI config store root or account does not match Cairn; check Neverest and Himalaya config.toml") };
    }
    if (err == neverest.StoreError.SendConfigMissing) {
        return .{
            .status = .unprocessable_entity,
            .body = try jsonError(arena, "sender address not configured; set email under [accounts.<name>] in himalaya config.toml"),
        };
    }
    return .{
        .status = .bad_gateway,
        .body = try jsonError(arena, @errorName(err)),
    };
}

pub fn run(gpa: Allocator, io: Io, cfg: ServerConfig) !void {
    if (!validateAllowedHosts(cfg.allowed_hosts)) return error.InvalidAllowedHosts;
    if ((cfg.allowed_hosts.len > 0 or !isLoopbackHost(cfg.listen_host)) and (cfg.api_token == null or cfg.api_token.?.len == 0)) return error.ExternalAccessRequiresToken;

    var db_pool = neverest.sqlite.Pool.init(gpa);
    defer db_pool.deinit();

    var write_mutex: Io.Mutex = .init;
    var sync_running: std.atomic.Value(bool) = .init(false);
    var nv_backend: NeverestBackend = .{
        .home_dir = cfg.home_dir,
        .store = .{
            .io = io,
            .store_root = cfg.store_root,
            .default_account = cfg.default_account,
            .xdg_config_home = cfg.xdg_config_home,
            .home_dir = cfg.home_dir,
            .neverest_bin = cfg.neverest_bin,
            .himalaya_bin = cfg.himalaya_bin,
            .write_mutex = &write_mutex,
            .sync_running = &sync_running,
            .db_pool = &db_pool,
        },
    };

    var active_conns: std.atomic.Value(usize) = .init(0);
    var active_sse: std.atomic.Value(usize) = .init(0);
    var event_hub: watcher.EventHub = .{};

    const bind_host = normalizeListenHost(cfg.listen_host);
    const addr = try Io.net.IpAddress.parse(bind_host, cfg.listen_port);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var conn_group: Io.Group = .init;
    defer conn_group.cancel(io);

    watcher.startStoreWatcher(gpa, io, cfg.store_root, &event_hub) catch |err| {
        std.log.warn("failed to start store watcher: {s}", .{@errorName(err)});
    };

    std.log.info(
        "Cairn HTTP API listening on http://{s}:{d} (neverest store: {s}, sqlite: in-process)",
        .{ cfg.listen_host, cfg.listen_port, cfg.store_root },
    );

    while (true) {
        const stream = listener.accept(io) catch |err| {
            std.log.err("accept failed: {s}", .{@errorName(err)});
            continue;
        };
        const prev = active_conns.fetchAdd(1, .monotonic);
        if (prev >= max_concurrent_conns) {
            _ = active_conns.fetchSub(1, .monotonic);
            std.log.warn("connection limit ({d}) reached; dropping connection", .{max_concurrent_conns});
            stream.close(io);
            continue;
        }
        conn_group.concurrent(io, serveConnection, .{ gpa, io, stream, cfg.listen_host, cfg.allowed_hosts, cfg.api_token, nv_backend.backend(), &active_conns, &active_sse, &event_hub }) catch |err| {
            _ = active_conns.fetchSub(1, .monotonic);
            std.log.err("concurrent dispatch failed: {s}", .{@errorName(err)});
            stream.close(io);
            continue;
        };
    }
}

fn createWakePipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const raw = linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
        if (@as(isize, @bitCast(raw)) < 0) return error.PipeFailed;
        return fds;
    } else {
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        errdefer {
            _ = std.c.close(fds[0]);
            _ = std.c.close(fds[1]);
        }
        for (fds) |fd| {
            const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
            if (fl < 0) return error.FcntlFailed;
            const o_nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            if (std.c.fcntl(fd, std.c.F.SETFL, fl | o_nonblock) < 0) return error.FcntlFailed;
            const fd_fl = std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
            if (fd_fl < 0) return error.FcntlFailed;
            if (std.c.fcntl(fd, std.c.F.SETFD, fd_fl | std.c.FD_CLOEXEC) < 0) return error.FcntlFailed;
        }
        return fds;
    }
}

fn closeOsFd(fd: std.posix.fd_t) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

fn drainWakePipe(fd: std.posix.fd_t) void {
    var buf: [64]u8 = undefined;
    while (true) {
        if (builtin.os.tag == .linux) {
            const raw = std.os.linux.read(fd, &buf, buf.len);
            if (@as(isize, @bitCast(raw)) <= 0) break;
        } else {
            const rc = std.c.read(fd, &buf, buf.len);
            if (rc <= 0) break;
        }
    }
}

fn isPeerReadableClosed(fd: Io.net.Socket.Handle, revents: i16) bool {
    if ((revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) return true;
    if ((revents & std.posix.POLL.IN) != 0) {
        var peek_buf: [1]u8 = undefined;
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const flags: u32 = linux.MSG.PEEK | linux.MSG.DONTWAIT;
            const raw = linux.recvfrom(fd, &peek_buf, peek_buf.len, flags, null, null);
            const rc: isize = @bitCast(raw);
            if (rc == 0) return true;
            if (rc < 0) {
                return switch (linux.errno(raw)) {
                    .AGAIN, .INTR => false,
                    else => true,
                };
            }
        } else {
            const flags: u32 = std.c.MSG.PEEK | std.c.MSG.DONTWAIT;
            const rc = std.c.recv(fd, &peek_buf, peek_buf.len, flags);
            if (rc == 0) return true;
            if (rc < 0) {
                return switch (std.posix.errno(rc)) {
                    .AGAIN, .INTR => false,
                    else => true,
                };
            }
        }
    }
    return false;
}

fn serveSse(
    io: Io,
    fd: Io.net.Socket.Handle,
    writer: *Io.Writer,
    hub: *watcher.EventHub,
    active_sse: *std.atomic.Value(usize),
) void {
    const prev_sse = active_sse.fetchAdd(1, .monotonic);
    if (prev_sse >= max_sse_conns) {
        _ = active_sse.fetchSub(1, .monotonic);
        writer.writeAll(
            "HTTP/1.1 503 Service Unavailable\r\n" ++
                "Content-Type: application/json; charset=utf-8\r\n" ++
                "X-Content-Type-Options: nosniff\r\n" ++
                "Cache-Control: no-store\r\n" ++
                "Connection: close\r\n" ++
                "Content-Length: 31\r\n\r\n" ++
                "{\"error\":\"too many SSE clients\"}",
        ) catch {};
        writer.flush() catch {};
        return;
    }
    defer _ = active_sse.fetchSub(1, .monotonic);

    const wake_pipe = createWakePipe() catch {
        writer.writeAll(
            "HTTP/1.1 500 Internal Server Error\r\n" ++
                "Content-Type: application/json; charset=utf-8\r\n" ++
                "X-Content-Type-Options: nosniff\r\n" ++
                "Cache-Control: no-store\r\n" ++
                "Connection: close\r\n" ++
                "Content-Length: 32\r\n\r\n" ++
                "{\"error\":\"failed to open event\"}",
        ) catch {};
        writer.flush() catch {};
        return;
    };
    defer closeOsFd(wake_pipe[0]);
    defer closeOsFd(wake_pipe[1]);

    var waiter: watcher.EventHub.Waiter = .{ .wake_fd = wake_pipe[1] };
    var last_ver = hub.addWaiter(io, &waiter);
    defer hub.removeWaiter(io, &waiter);

    writer.writeAll(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream; charset=utf-8\r\n" ++
            "X-Content-Type-Options: nosniff\r\n" ++
            "Cache-Control: no-cache\r\n" ++
            "X-Accel-Buffering: no\r\n" ++
            "Connection: close\r\n\r\n" ++
            ": connected\n\n",
    ) catch return;
    writer.flush() catch return;

    var pfds = [_]std.posix.pollfd{
        .{ .fd = wake_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const heartbeat_ms: i32 = @intCast(sse_heartbeat_secs * 1000);
    while (true) {
        pfds[0].revents = 0;
        pfds[1].revents = 0;
        const ready = std.posix.poll(&pfds, heartbeat_ms) catch return;
        if (ready == 0) {
            writer.writeAll(": ping\n\n") catch return;
            writer.flush() catch return;
            continue;
        }
        if (pfds[1].revents != 0 and isPeerReadableClosed(fd, pfds[1].revents)) {
            return;
        }
        if ((pfds[0].revents & std.posix.POLL.IN) != 0) {
            drainWakePipe(wake_pipe[0]);
            const next_ver = hub.current(io);
            if (next_ver != last_ver) {
                last_ver = next_ver;
                var msg_buf: [64]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "event: change\ndata: {{\"v\":{d}}}\n\n", .{next_ver}) catch return;
                writer.writeAll(msg) catch return;
                writer.flush() catch return;
            }
        } else if ((pfds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
            return;
        }
    }
}

fn pollSocket(fd: Io.net.Socket.Handle, events: i16, timeout_ms: i32, timed_out: *bool) bool {
    var pfd = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = events,
        .revents = 0,
    }};
    const ready = std.posix.poll(&pfd, timeout_ms) catch return false;
    if (ready == 0) {
        timed_out.* = true;
        return false;
    }
    if ((pfd[0].revents & std.posix.POLL.NVAL) != 0) return false;
    return true;
}

const TimedStreamReader = struct {
    io: Io,
    stream: Io.net.Stream,
    timeout_ms: i32,
    timed_out: bool = false,
    err: ?Io.net.Stream.Reader.Error = null,
    interface: Io.Reader,

    fn init(stream: Io.net.Stream, io: Io, buffer: []u8, timeout_ms: i32) TimedStreamReader {
        return .{
            .io = io,
            .stream = stream,
            .timeout_ms = timeout_ms,
            .interface = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVec,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *TimedStreamReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs_buffer: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];
        std.debug.assert(dest[0].len > 0);
        if (!pollSocket(r.stream.socket.handle, std.posix.POLL.IN, r.timeout_ms, &r.timed_out)) {
            return error.ReadFailed;
        }
        const n = r.stream.read(r.io, dest) catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }
};

const TimedStreamWriter = struct {
    io: Io,
    stream: Io.net.Stream,
    timeout_ms: i32,
    timed_out: bool = false,
    err: ?Io.net.Stream.Writer.Error = null,
    interface: Io.Writer,

    fn init(stream: Io.net.Stream, io: Io, buffer: []u8, timeout_ms: i32) TimedStreamWriter {
        return .{
            .io = io,
            .stream = stream,
            .timeout_ms = timeout_ms,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
        };
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const w: *TimedStreamWriter = @alignCast(@fieldParentPtr("interface", io_w));
        if (!pollSocket(w.stream.socket.handle, std.posix.POLL.OUT, w.timeout_ms, &w.timed_out)) {
            return error.WriteFailed;
        }
        const buffered = io_w.buffered();
        const result = w.io.operate(.{ .net_write = .{
            .socket_handle = w.stream.socket.handle,
            .header = buffered,
            .data = data,
            .splat = splat,
            .control = &.{},
        } }) catch |err| {
            w.err = err;
            return error.WriteFailed;
        };
        const n = result.net_write catch |err| {
            w.err = err;
            return error.WriteFailed;
        };
        return io_w.consume(n);
    }
};

pub fn serveConnection(
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    listen_host: []const u8,
    allowed_hosts: []const u8,
    api_token: ?[]const u8,
    backend: Backend,
    active_conns: *std.atomic.Value(usize),
    active_sse: *std.atomic.Value(usize),
    event_hub: *watcher.EventHub,
) void {
    var released_conn = false;
    defer if (!released_conn) {
        _ = active_conns.fetchSub(1, .monotonic);
    };
    defer stream.close(io);

    var recv_buf: [16 * 1024]u8 = undefined;
    var send_buf: [16 * 1024]u8 = undefined;
    var stream_reader = TimedStreamReader.init(stream, io, &recv_buf, socket_io_timeout_ms);
    var stream_writer = TimedStreamWriter.init(stream, io, &send_buf, socket_io_timeout_ms);
    var http_server = http.Server.init(&stream_reader.interface, &stream_writer.interface);

    while (true) {
        var req = http_server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            error.ReadFailed => {
                if (stream_reader.timed_out) return;
                if (stream_reader.err) |io_err| switch (io_err) {
                    error.ConnectionResetByPeer, error.SocketUnconnected, error.ConnectionTimedOut => return,
                    else => {
                        std.log.warn("http receiveHead read error: {s}", .{@errorName(io_err)});
                        return;
                    },
                };
                return;
            },
            else => {
                std.log.warn("http receiveHead error: {s}", .{@errorName(err)});
                return;
            },
        };

        var req_arena = std.heap.ArenaAllocator.init(gpa);
        defer req_arena.deinit();
        const arena = req_arena.allocator();

        const method = req.head.method;
        const keep_alive = req.head.keep_alive;
        const has_body = (req.head.content_length orelse 0) > 0 or req.head.transfer_encoding == .chunked;
        const target = arena.dupe(u8, req.head.target) catch return;

        var req_headers: RequestHeaders = .{};
        var hdr_it = req.iterateHeaders();
        while (hdr_it.next()) |h| {
            if (ascii.eqlIgnoreCase(h.name, "authorization")) {
                req_headers.authorization = arena.dupe(u8, h.value) catch return;
            } else if (ascii.eqlIgnoreCase(h.name, "origin")) {
                req_headers.origin = arena.dupe(u8, h.value) catch return;
            } else if (ascii.eqlIgnoreCase(h.name, "host")) {
                if (req_headers.host != null) {
                    req.respond("{\"error\":\"duplicate Host header\"}", .{ .status = .bad_request, .keep_alive = false, .extra_headers = &.{ .{ .name = "content-type", .value = "application/json; charset=utf-8" }, .{ .name = "x-content-type-options", .value = "nosniff" }, .{ .name = "cache-control", .value = "no-store" } } }) catch {};
                    return;
                }
                req_headers.host = arena.dupe(u8, h.value) catch return;
            } else if (ascii.eqlIgnoreCase(h.name, "content-type")) {
                req_headers.content_type = arena.dupe(u8, h.value) catch return;
            }
        }

        if (!validRequestHost(req_headers.host, listen_host, allowed_hosts)) {
            req.respond("{\"error\":\"invalid Host header\"}", .{ .status = .forbidden, .keep_alive = false, .extra_headers = &.{ .{ .name = "content-type", .value = "application/json; charset=utf-8" }, .{ .name = "x-content-type-options", .value = "nosniff" }, .{ .name = "cache-control", .value = "no-store" } } }) catch {};
            return;
        }

        // Handle SSE live-update stream directly without buffering the whole response.
        if (method == .GET and isEventsPath(target)) {
            if (api_token) |expected| {
                const bearer_ok = checkBearerToken(req_headers.authorization, expected);
                const query_ok = checkQueryToken(arena, target, expected);
                if (!bearer_ok and !query_ok) {
                    req.respond("{\"error\":\"unauthorized\"}", .{
                        .status = .unauthorized,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                            .{ .name = "x-content-type-options", .value = "nosniff" },
                            .{ .name = "cache-control", .value = "no-store" },
                        },
                    }) catch {};
                    return;
                }
            }
            // Move connection slot from normal API pool to dedicated SSE pool,
            // and use a raw stream writer without read timeout for long-lived SSE.
            _ = active_conns.fetchSub(1, .monotonic);
            released_conn = true;
            var sse_writer = stream.writer(io, &send_buf);
            serveSse(io, stream.socket.handle, &sse_writer.interface, event_hub, active_sse);
            return;
        }

        // Read/drain request body whenever present so keep-alive connections never lose framing.
        var req_body: []const u8 = "";
        if (method == .POST or has_body) {
            if (req.head.content_length) |cl| {
                if (cl > max_request_body) {
                    req.respond("{\"error\":\"request body too large\"}", .{
                        .status = .payload_too_large,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                            .{ .name = "x-content-type-options", .value = "nosniff" },
                            .{ .name = "cache-control", .value = "no-store" },
                        },
                    }) catch {};
                    return;
                }
            }
            var body_buf: [4096]u8 = undefined;
            if (req.readerExpectContinue(&body_buf)) |body_reader| {
                req_body = body_reader.allocRemaining(arena, .limited(max_request_body)) catch |err| {
                    if (stream_reader.timed_out) return;
                    if (err == error.StreamTooLong) {
                        req.respond("{\"error\":\"request body too large\"}", .{
                            .status = .payload_too_large,
                            .keep_alive = false,
                            .extra_headers = &.{
                                .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                                .{ .name = "x-content-type-options", .value = "nosniff" },
                                .{ .name = "cache-control", .value = "no-store" },
                            },
                        }) catch {};
                        return;
                    }
                    std.log.warn("failed to read request body: {s}", .{@errorName(err)});
                    req.respond("{\"error\":\"invalid request body\"}", .{
                        .status = .bad_request,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                            .{ .name = "x-content-type-options", .value = "nosniff" },
                            .{ .name = "cache-control", .value = "no-store" },
                        },
                    }) catch {};
                    return;
                };
            } else |err| {
                std.log.warn("expect-continue error: {s}", .{@errorName(err)});
                return;
            }
        }

        const resp = dispatch(
            arena,
            method,
            target,
            req_body,
            req_headers,
            api_token,
            backend,
        ) catch |err| blk: {
            std.log.err("dispatch error: {s}", .{@errorName(err)});
            break :blk Response{
                .status = .internal_server_error,
                .body = "{\"error\":\"internal_server_error\"}",
            };
        };

        req.respond(resp.body, .{
            .status = resp.status,
            .keep_alive = keep_alive,
            .extra_headers = &.{
                .{ .name = "content-type", .value = resp.content_type },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        }) catch return;

        if (!keep_alive) return;
    }
}

fn checkQueryToken(arena: Allocator, target: []const u8, expected: []const u8) bool {
    const q_tok = getEventsQueryToken(arena, target) orelse return false;
    return q_tok.len == expected.len and mem.eql(u8, q_tok, expected);
}

fn isEventsPath(target: []const u8) bool {
    const q_idx = mem.findScalar(u8, target, '?');
    const path_raw = if (q_idx) |i| target[0..i] else target;
    const path = if (path_raw.len > 1 and path_raw[path_raw.len - 1] == '/')
        path_raw[0 .. path_raw.len - 1]
    else
        path_raw;
    return mem.eql(u8, path, "/events");
}

fn getEventsQueryToken(arena: Allocator, target: []const u8) ?[]const u8 {
    const q_idx = mem.findScalar(u8, target, '?') orelse return null;
    const raw = getQueryParam(target[q_idx + 1 ..], "token") orelse return null;
    return percentDecodeQuery(arena, raw) catch null;
}

const HostAuthority = struct {
    name: []const u8,
    port: ?u16 = null,
};

fn parseHostAuthority(host: []const u8) ?HostAuthority {
    if (host.len == 0) return null;
    const end = if (host[0] == '[')
        (mem.findScalar(u8, host, ']') orelse return null) + 1
    else
        mem.findScalar(u8, host, ':') orelse host.len;
    const name = host[0..end];
    if (name.len == 0) return null;
    if (name[0] == '[') {
        if (name.len < 3) return null;
        _ = Io.net.IpAddress.parseIp6(name[1 .. name.len - 1], 0) catch return null;
    } else {
        if (name.len > 253) return null;
        var labels = mem.splitScalar(u8, name, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return null;
            for (label) |c| {
                if (!ascii.isAlphanumeric(c) and c != '-') return null;
            }
        }
    }
    if (end == host.len) return .{ .name = name };
    if (host[end] != ':' or end + 1 == host.len) return null;
    for (host[end + 1 ..]) |c| {
        if (!ascii.isDigit(c)) return null;
    }
    const port = std.fmt.parseInt(u16, host[end + 1 ..], 10) catch return null;
    if (port == 0) return null;
    return .{ .name = name, .port = port };
}

/// Extra reverse-proxy authorities must be explicitly configured.
pub fn validateAllowedHosts(raw: []const u8) bool {
    if (raw.len == 0) return true;
    var entries = mem.splitScalar(u8, raw, ',');
    while (entries.next()) |entry| {
        _ = parseHostAuthority(mem.trim(u8, entry, " \t")) orelse return false;
    }
    return true;
}

fn validRequestHost(host_opt: ?[]const u8, listen_host: []const u8, allowed_hosts: []const u8) bool {
    const host = parseHostAuthority(host_opt orelse return false) orelse return false;
    if (isLoopbackHost(host.name)) return true;
    // Authenticated non-loopback listeners retain their default direct/LAN access.
    if (!isLoopbackHost(listen_host) and allowed_hosts.len == 0) return true;
    var entries = mem.splitScalar(u8, allowed_hosts, ',');
    while (entries.next()) |entry| {
        const allowed = parseHostAuthority(mem.trim(u8, entry, " \t")) orelse continue;
        if (ascii.eqlIgnoreCase(host.name, allowed.name) and
            (allowed.port == null or allowed.port == host.port)) return true;
    }
    return false;
}

test "loopback Host validation allows only local or configured authorities" {
    for ([_][]const u8{ "localhost", "127.0.0.1:3579", "[::1]:3579" }) |host| {
        try std.testing.expect(validRequestHost(host, "127.0.0.1", ""));
    }
    const allowed = "mail.example.com, other.example.com:8443";
    try std.testing.expect(!validRequestHost("mail.example.com", "127.0.0.1", ""));
    try std.testing.expect(validRequestHost("MAIL.example.com", "127.0.0.1", allowed));
    try std.testing.expect(validRequestHost("mail.example.com:443", "127.0.0.1", allowed));
    try std.testing.expect(validRequestHost("other.example.com:8443", "127.0.0.1", allowed));
    for ([_][]const u8{ "evil.example:3579", "localhost.evil.example", "mail.example.com.evil.example", "mail.example.com:bad", "mail.example.com@evil.example", "mail.example.com\\evil.example", "other.example.com:443", "localhost:bad", "localhost@evil.example" }) |host| {
        try std.testing.expect(!validRequestHost(host, "127.0.0.1", allowed));
    }
    try std.testing.expect(!validRequestHost(null, "127.0.0.1", allowed));
    try std.testing.expect(validateAllowedHosts(allowed));
    for ([_][]const u8{ "https://mail.example.com", "*.example.com", "mail.example.com,", "mail.example.com:0", "mail.example.com/path" }) |invalid| {
        try std.testing.expect(!validateAllowedHosts(invalid));
    }
}

fn checkSameOrigin(origin_opt: ?[]const u8, host_opt: ?[]const u8) bool {
    const origin = origin_opt orelse return true; // Non-browser CLI clients omit Origin.
    const host = host_opt orelse return false;
    const scheme_sep = mem.find(u8, origin, "://") orelse return false;
    if (!mem.eql(u8, origin[0..scheme_sep], "http") and !mem.eql(u8, origin[0..scheme_sep], "https")) return false;
    const rest = origin[scheme_sep + 3 ..];
    const authority_end = mem.findAny(u8, rest, "/?#") orelse rest.len;
    const origin_host = rest[0..authority_end];
    if (origin_host.len == 0 or authority_end != rest.len) return false;
    if (mem.findScalar(u8, origin_host, '@') != null) return false;
    const origin_authority = parseHostAuthority(origin_host) orelse return false;
    const request_authority = parseHostAuthority(host) orelse return false;
    const default_port: u16 = if (mem.eql(u8, origin[0..scheme_sep], "https")) 443 else 80;
    return ascii.eqlIgnoreCase(origin_authority.name, request_authority.name) and
        (origin_authority.port orelse default_port) == (request_authority.port orelse default_port);
}

fn isJsonContentType(ct_opt: ?[]const u8) bool {
    const ct = ct_opt orelse return false;
    const semi = mem.findScalar(u8, ct, ';') orelse ct.len;
    return ascii.eqlIgnoreCase(mem.trim(u8, ct[0..semi], " \t"), "application/json");
}

fn jsonError(arena: Allocator, message: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(arena, .{ .@"error" = message }, .{});
}

fn checkBearerToken(auth_header: ?[]const u8, expected: []const u8) bool {
    const h = auth_header orelse return false;
    const prefix = "Bearer ";
    if (h.len < prefix.len or !ascii.eqlIgnoreCase(h[0..prefix.len], prefix)) return false;
    const token = mem.trim(u8, h[prefix.len..], " \t");
    if (token.len != expected.len) return false;
    return mem.eql(u8, token, expected);
}

fn parseBoolParam(val: ?[]const u8) bool {
    const v = val orelse return false;
    return mem.eql(u8, v, "1") or ascii.eqlIgnoreCase(v, "true") or ascii.eqlIgnoreCase(v, "yes");
}

fn getQueryParam(query: []const u8, key: []const u8) ?[]const u8 {
    if (query.len == 0) return null;
    var it = mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = mem.findScalar(u8, pair, '=') orelse continue;
        if (mem.eql(u8, pair[0..eq], key)) {
            return pair[eq + 1 ..];
        }
    }
    return null;
}

pub fn percentDecodePath(arena: Allocator, input: []const u8) ![]u8 {
    return percentDecodeImpl(arena, input, false);
}

pub fn percentDecodeQuery(arena: Allocator, input: []const u8) ![]u8 {
    return percentDecodeImpl(arena, input, true);
}

fn percentDecodeImpl(arena: Allocator, input: []const u8, plus_as_space: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (plus_as_space and input[i] == '+') {
            try out.append(arena, ' ');
            i += 1;
        } else if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexDigit(input[i + 1]);
            const lo = hexDigit(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(arena, (hi.? << 4) | lo.?);
                i += 3;
                continue;
            }
            try out.append(arena, input[i]);
            i += 1;
        } else {
            try out.append(arena, input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

const MockBackend = struct {
    fn backend(self: *MockBackend) Backend {
        return .{
            .ctx = self,
            .list_accounts = listAccounts,
            .list_mailboxes = listMailboxes,
            .sync_store = syncStore,
            .list_emails = listEmails,
            .get_email = getEmail,
            .update_flags = updateFlags,
            .move_email = moveEmail,
            .delete_email = deleteEmail,
            .list_queue = listQueue,
            .get_queue_email = getQueueEmail,
            .cancel_queue = cancelQueue,
            .send_email = sendEmail,
            .save_draft = saveDraft,
        };
    }

    fn resolve(account: ?[]const u8) ![]const u8 {
        const name = account orelse "gmail";
        if (!mem.eql(u8, name, "gmail") and !mem.eql(u8, name, "icloud")) {
            return neverest.StoreError.AccountNotFound;
        }
        return name;
    }

    fn listAccounts(_: *anyopaque, arena: Allocator) anyerror![]neverest.AccountInfo {
        const res = try arena.alloc(neverest.AccountInfo, 2);
        res[0] = .{ .name = "gmail", .mailboxes = 8, .total = 135, .unread = 5, .is_default = true };
        res[1] = .{ .name = "icloud", .mailboxes = 6, .total = 81, .unread = 2, .is_default = false };
        return res;
    }

    fn listMailboxes(_: *anyopaque, arena: Allocator, account: ?[]const u8) anyerror!MailboxesResult {
        const name = try resolve(account);
        const res = try arena.alloc(neverest.MailboxInfo, 1);
        res[0] = .{ .name = "INBOX", .total = 20, .unread = 4 };
        return .{ .account = name, .mailboxes = res };
    }

    fn syncStore(_: *anyopaque, arena: Allocator, account: ?[]const u8, mode: neverest.SyncMode) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"synced\":\"{s}\",\"queue_only\":{}}}", .{ name, mode == .queue_only });
    }

    fn listEmails(_: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, limit: usize, offset: usize, query: ?[]const u8, scope: neverest.SearchScope) anyerror!neverest.ListResult {
        const name = if (scope == .all or scope == .inboxes) "all" else try resolve(account);
        const items = try arena.alloc(neverest.EmailSummary, 1);
        items[0] = .{
            .id = 42,
            .account = if (scope == .all or scope == .inboxes) "icloud" else name,
            .mailbox = if (scope == .inboxes) "INBOX" else mailbox,
            .message_id = "msg-42@example.com",
            .subject = if (mem.eql(u8, name, "icloud")) "iCloud Note" else "Welcome",
            .from = "alice@example.com",
            .from_name = "Alice",
            .date = "2026-12-24T00:00:00Z",
            .size = 1024,
            .has_attachment = false,
            .flags = &.{"\\Seen"},
        };
        return .{
            .account = name,
            .mailbox = if (scope == .mailbox) mailbox else "*",
            .scope = @tagName(scope),
            .query = query,
            .total = 1,
            .unread = 0,
            .offset = offset,
            .limit = limit,
            .emails = items,
        };
    }

    fn getEmail(_: *anyopaque, _: Allocator, account: ?[]const u8, mailbox: ?[]const u8, id: u64) anyerror!?neverest.EmailResponse {
        const name = try resolve(account);
        if (id != 42) return null;
        return .{
            .account = name,
            .mailbox = mailbox orelse "INBOX",
            .id = 42,
            .flags = &.{"\\Seen"},
            .subject = "Welcome",
            .from = "alice@example.com",
            .to = "",
            .cc = "",
            .date = "2026-12-24T00:00:00Z",
            .message_id = "<msg-42@example.com>",
            .text_body = "Hello from Neverest + Zig!",
            .html_body = null,
            .attachments = &.{},
            .headers = &.{},
        };
    }

    fn updateFlags(_: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, id: u64, add: []const []const u8, remove: []const []const u8) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"ok\":true,\"account\":\"{s}\",\"mailbox\":\"{s}\",\"id\":{d},\"add\":{d},\"remove\":{d}}}", .{ name, mailbox, id, add.len, remove.len });
    }

    fn moveEmail(_: *anyopaque, arena: Allocator, account: ?[]const u8, from_mb: []const u8, to_mb: []const u8, id: u64) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"ok\":true,\"account\":\"{s}\",\"from\":\"{s}\",\"to\":\"{s}\",\"id\":{d}}}", .{ name, from_mb, to_mb, id });
    }

    fn deleteEmail(_: *anyopaque, arena: Allocator, account: ?[]const u8, mailbox: []const u8, id: u64) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"ok\":true,\"account\":\"{s}\",\"mailbox\":\"{s}\",\"id\":{d}}}", .{ name, mailbox, id });
    }

    fn listQueue(_: *anyopaque, arena: Allocator, account: ?[]const u8) anyerror![]u8 {
        _ = try resolve(account);
        return arena.dupe(u8, "{\"actions\":[],\"parked\":[],\"errors\":[],\"refused\":[]}");
    }

    fn getQueueEmail(_: *anyopaque, _: Allocator, account: ?[]const u8, row: []const u8) anyerror!?neverest.QueueEmailResponse {
        const name = try resolve(account);
        if (!mem.eql(u8, row, "7") and !mem.endsWith(u8, row, ".7")) return null;
        return .{
            .account = name,
            .row = 7,
            .kind = "submit",
            .collection = "Sent Mail",
            .subject = "Pending Hello",
            .from = "me@example.com",
            .to = "bob@example.com",
            .cc = "",
            .date = "2026-12-24T00:00:00Z",
            .message_id = "",
            .text_body = "Queued body text",
            .html_body = null,
            .attachments = &.{},
            .headers = &.{},
        };
    }

    fn cancelQueue(_: *anyopaque, arena: Allocator, account: ?[]const u8, row: []const u8) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"cancelled\":\"{s}\",\"account\":\"{s}\"}}", .{ row, name });
    }

    fn sendEmail(_: *anyopaque, arena: Allocator, account: ?[]const u8, req: neverest.SendEmailRequest) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"queued\":true,\"account\":\"{s}\",\"to\":\"{s}\"}}", .{ name, req.to });
    }

    fn saveDraft(_: *anyopaque, arena: Allocator, account: ?[]const u8, req: neverest.SendEmailRequest) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"draft\":true,\"account\":\"{s}\",\"subject\":\"{s}\"}}", .{ name, req.subject });
    }
};

test "parseRoute handles read, search, write, and queue routes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try parseRoute(arena, "/health", .GET)) == .health);
    try std.testing.expect((try parseRoute(arena, "/accounts", .GET)) == .accounts);

    const sync_r = try parseRoute(arena, "/accounts/icloud/sync?queue_only=1", .POST);
    try std.testing.expectEqualStrings("icloud", sync_r.sync.account.?);
    try std.testing.expect(sync_r.sync.mode == .queue_only);

    const search_all = try parseRoute(arena, "/emails?q=invoice%202026&scope=all", .GET);
    try std.testing.expectEqualStrings("invoice 2026", search_all.list_emails.query.?);
    try std.testing.expectEqual(neverest.SearchScope.all, search_all.list_emails.scope);

    const inboxes_r = try parseRoute(arena, "/emails?scope=inboxes&limit=30", .GET);
    try std.testing.expectEqual(neverest.SearchScope.inboxes, inboxes_r.list_emails.scope);
    try std.testing.expectEqual(@as(usize, 30), inboxes_r.list_emails.limit);

    const flags_r = try parseRoute(arena, "/accounts/gmail/emails/42/flags", .POST);
    try std.testing.expectEqualStrings("gmail", flags_r.update_flags.account.?);
    try std.testing.expectEqual(@as(u64, 42), flags_r.update_flags.id);

    const move_r = try parseRoute(arena, "/accounts/gmail/emails/42/move", .POST);
    try std.testing.expectEqual(@as(u64, 42), move_r.move_email.id);

    const del_r = try parseRoute(arena, "/accounts/icloud/emails/99?mailbox=Archive", .DELETE);
    try std.testing.expectEqualStrings("Archive", del_r.delete_email.mailbox);
    try std.testing.expectEqual(@as(u64, 99), del_r.delete_email.id);

    const q_r = try parseRoute(arena, "/accounts/gmail/queue", .GET);
    try std.testing.expectEqualStrings("gmail", q_r.list_queue.account.?);

    const qc_r = try parseRoute(arena, "/accounts/gmail/queue/7", .DELETE);
    try std.testing.expectEqualStrings("7", qc_r.cancel_queue.row);

    const get_mb = try parseRoute(arena, "/accounts/gmail/emails/111?mailbox=%5BGmail%5D%2FAll%20Mail", .GET);
    try std.testing.expectEqualStrings("[Gmail]/All Mail", get_mb.get_email.mailbox.?);
    try std.testing.expectEqual(@as(u64, 111), get_mb.get_email.id);

    const plus_acc = try parseRoute(arena, "/accounts/me+work/mailboxes", .GET);
    try std.testing.expectEqualStrings("me+work", plus_acc.mailboxes.account.?);

    const del_missing_mb = try parseRoute(arena, "/accounts/gmail/emails/42", .DELETE);
    try std.testing.expect(del_missing_mb == .bad_request);

    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("::1"));
    try std.testing.expect(!isLoopbackHost("0.0.0.0"));
}

test "dispatch handles UI, read, search, flags, move, delete, queue, and CSRF" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mock: MockBackend = .{};
    const b = mock.backend();
    const auth: RequestHeaders = .{ .authorization = "Bearer secret", .content_type = "application/json" };

    const index = try dispatch(arena, .GET, "/", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.ok, index.status);
    try std.testing.expectEqualStrings("text/html; charset=utf-8", index.content_type);

    const styles = try dispatch(arena, .GET, "/assets/styles.css", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.ok, styles.status);
    try std.testing.expectEqualStrings("text/css; charset=utf-8", styles.content_type);

    const mobile = try dispatch(arena, .GET, "/assets/mobile.css", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.ok, mobile.status);
    try std.testing.expectEqualStrings("text/css; charset=utf-8", mobile.content_type);

    const app_js = try dispatch(arena, .GET, "/assets/app.js", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.ok, app_js.status);
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", app_js.content_type);

    const unauth = try dispatch(arena, .GET, "/accounts", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.unauthorized, unauth.status);

    const csrf = try dispatch(arena, .POST, "/accounts/icloud/sync", "", .{
        .authorization = "Bearer secret",
        .origin = "https://evil.example",
        .host = "127.0.0.1:3579",
    }, "secret", b);
    try std.testing.expectEqual(http.Status.forbidden, csrf.status);

    const same_origin = try dispatch(arena, .POST, "/accounts/icloud/sync?queue_only=1", "", .{
        .authorization = "Bearer secret",
        .origin = "http://127.0.0.1:3579",
        .host = "127.0.0.1:3579",
    }, "secret", b);
    try std.testing.expectEqual(http.Status.ok, same_origin.status);
    try std.testing.expectEqualStrings("{\"synced\":\"icloud\",\"queue_only\":true}", same_origin.body);

    const bad_ct = try dispatch(arena, .POST, "/accounts/gmail/emails/42/flags", "{\"mailbox\":\"INBOX\",\"add\":[\"\\\\Seen\"]}", .{
        .authorization = "Bearer secret",
        .content_type = "text/plain",
    }, "secret", b);
    try std.testing.expectEqual(http.Status.unsupported_media_type, bad_ct.status);

    const flags_resp = try dispatch(arena, .POST, "/accounts/gmail/emails/42/flags", "{\"mailbox\":\"INBOX\",\"add\":[\"\\\\Seen\"]}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, flags_resp.status);
    try std.testing.expect(mem.find(u8, flags_resp.body, "\"add\":1") != null);

    const bad_flags = try dispatch(arena, .POST, "/accounts/gmail/emails/42/flags", "{}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.bad_request, bad_flags.status);

    const move_resp = try dispatch(arena, .POST, "/accounts/gmail/emails/42/move", "{\"from\":\"INBOX\",\"to\":\"Archive\"}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, move_resp.status);
    try std.testing.expect(mem.find(u8, move_resp.body, "\"to\":\"Archive\"") != null);

    const del_resp = try dispatch(arena, .DELETE, "/accounts/gmail/emails/42?mailbox=INBOX", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, del_resp.status);

    const q_resp = try dispatch(arena, .GET, "/accounts/gmail/queue", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, q_resp.status);

    const qg_resp = try dispatch(arena, .GET, "/accounts/gmail/queue/7", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, qg_resp.status);
    try std.testing.expect(mem.find(u8, qg_resp.body, "\"subject\":\"Pending Hello\"") != null);

    const qg_miss = try dispatch(arena, .GET, "/accounts/gmail/queue/99", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.not_found, qg_miss.status);

    const qc_resp = try dispatch(arena, .DELETE, "/accounts/gmail/queue/7", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, qc_resp.status);
    try std.testing.expect(mem.find(u8, qc_resp.body, "\"cancelled\":\"7\"") != null);

    const send_resp = try dispatch(arena, .POST, "/accounts/gmail/send", "{\"to\":\"bob@example.com\",\"subject\":\"Hi\",\"body\":\"Hello\"}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, send_resp.status);
    try std.testing.expect(mem.find(u8, send_resp.body, "\"queued\":true") != null);

    const send_bad = try dispatch(arena, .POST, "/accounts/gmail/send", "{\"to\":\"\"}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.bad_request, send_bad.status);

    const draft_resp = try dispatch(arena, .POST, "/accounts/gmail/drafts", "{\"subject\":\"WIP\",\"body\":\"hello\"}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, draft_resp.status);
    try std.testing.expect(mem.find(u8, draft_resp.body, "\"draft\":true") != null);
}

test "isLoopbackHost and normalizeListenHost validate loopback addresses strictly" {
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("LOCALHOST"));
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("127.0.0.2"));
    try std.testing.expect(isLoopbackHost("127.255.255.254"));
    try std.testing.expect(isLoopbackHost("::1"));
    try std.testing.expect(isLoopbackHost("[::1]"));
    try std.testing.expect(isLoopbackHost("[0:0:0:0:0:0:0:1]"));

    try std.testing.expect(!isLoopbackHost(""));
    try std.testing.expect(!isLoopbackHost("127.evil.com"));
    try std.testing.expect(!isLoopbackHost("127.0.0"));
    try std.testing.expect(!isLoopbackHost("127.0.0.256"));
    try std.testing.expect(!isLoopbackHost("[::1"));
    try std.testing.expect(!isLoopbackHost("::1]"));
    try std.testing.expect(!isLoopbackHost("[::2]"));
    try std.testing.expect(!isLoopbackHost("0.0.0.0"));
    try std.testing.expect(!isLoopbackHost("192.168.1.1"));

    try std.testing.expectEqualStrings("127.0.0.1", normalizeListenHost("localhost"));
    try std.testing.expectEqualStrings("127.0.0.1", normalizeListenHost("LOCALHOST"));
    try std.testing.expectEqualStrings("::1", normalizeListenHost("[::1]"));
    try std.testing.expectEqualStrings("127.0.0.1", normalizeListenHost("127.0.0.1"));
}

test "dispatch handles HEAD and GET /events with Bearer or query token" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mock: MockBackend = .{};
    const b = mock.backend();

    const unauth = try dispatch(arena, .HEAD, "/events", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.unauthorized, unauth.status);

    const head_bearer = try dispatch(arena, .HEAD, "/events", "", .{ .authorization = "Bearer secret" }, "secret", b);
    try std.testing.expectEqual(http.Status.ok, head_bearer.status);
    try std.testing.expectEqualStrings("text/event-stream; charset=utf-8", head_bearer.content_type);
    try std.testing.expectEqualStrings("", head_bearer.body);

    const head_query = try dispatch(arena, .HEAD, "/events?token=secret", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.ok, head_query.status);
    try std.testing.expectEqualStrings("text/event-stream; charset=utf-8", head_query.content_type);

    const get_direct = try dispatch(arena, .GET, "/events?token=secret", "", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.ok, get_direct.status);
    try std.testing.expectEqualStrings("", get_direct.body);

    const no_token = try dispatch(arena, .HEAD, "/events", "", .{}, null, b);
    try std.testing.expectEqual(http.Status.ok, no_token.status);
}

test "checkSameOrigin rejects userinfo, query/fragment bypasses, and empty scheme" {
    try std.testing.expect(checkSameOrigin("http://127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579/path", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579?q=1", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579#frag", "127.0.0.1:3579"));

    try std.testing.expect(!checkSameOrigin("http://evil@127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://127.0.0.1:3579@evil.com", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://evil.com?127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("http://evil.com#127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("://127.0.0.1:3579", "127.0.0.1:3579"));
    try std.testing.expect(!checkSameOrigin("null", "127.0.0.1:3579"));
}

test "backendErrorResponse maps SQL, object hash, and send config errors accurately" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(http.Status.bad_request, (try backendErrorResponse(arena, neverest.StoreError.InvalidSqlInput)).status);
    try std.testing.expectEqual(http.Status.bad_request, (try backendErrorResponse(arena, neverest.StoreError.InvalidObjectHash)).status);
    const send_cfg = try backendErrorResponse(arena, neverest.StoreError.SendConfigMissing);
    try std.testing.expectEqual(http.Status.unprocessable_entity, send_cfg.status);
    try std.testing.expect(mem.find(u8, send_cfg.body, "config.toml") != null);
    try std.testing.expectEqual(http.Status.not_found, (try backendErrorResponse(arena, neverest.StoreError.BodyNotHydrated)).status);
    try std.testing.expectEqual(http.Status.bad_gateway, (try backendErrorResponse(arena, neverest.StoreError.SqliteFailed)).status);
}

test "TimedStreamReader times out stalled sockets cleanly without panicking" {
    const io = std.testing.io;
    const listen_addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var client_stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client_stream.close(io);
    var server_stream = try listener.accept(io);
    defer server_stream.close(io);

    var buf: [256]u8 = undefined;
    var reader = TimedStreamReader.init(server_stream, io, &buf, 50);
    try std.testing.expectError(error.ReadFailed, reader.interface.peek(1));
    try std.testing.expect(reader.timed_out);
}

test "serveConnection handles HEAD /events, security headers, >64KiB body, and 413 payload too large" {
    const io = std.testing.io;
    const listen_addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var mock: MockBackend = .{};
    var active_conns: std.atomic.Value(usize) = .init(0);
    var active_sse: std.atomic.Value(usize) = .init(0);
    var event_hub: watcher.EventHub = .{};

    // Case 1: HEAD /events returns 200 OK with empty body and X-Content-Type-Options: nosniff
    {
        var client = try listener.socket.address.connect(io, .{ .mode = .stream });
        const server_stream = try listener.accept(io);
        _ = active_conns.fetchAdd(1, .monotonic);
        const th = try std.Thread.spawn(.{}, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });

        var wbuf: [512]u8 = undefined;
        var cw = client.writer(io, &wbuf);
        try cw.interface.writeAll("HEAD /events?token=secret HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        try cw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var cr = client.reader(io, &rbuf);
        const resp_bytes = try cr.interface.allocRemaining(std.testing.allocator, .limited(16 * 1024));
        defer std.testing.allocator.free(resp_bytes);
        client.close(io);
        th.join();

        try std.testing.expect(mem.startsWith(u8, resp_bytes, "HTTP/1.1 200 OK\r\n"));
        try std.testing.expect(mem.find(u8, resp_bytes, "content-type: text/event-stream; charset=utf-8\r\n") != null);
        try std.testing.expect(mem.find(u8, resp_bytes, "x-content-type-options: nosniff\r\n") != null);
        try std.testing.expect(mem.endsWith(u8, resp_bytes, "\r\n\r\n"));
    }

    // Case 2: JSON response includes Cache-Control: no-store and accepts >64 KiB body
    {
        var client = try listener.socket.address.connect(io, .{ .mode = .stream });
        const server_stream = try listener.accept(io);
        _ = active_conns.fetchAdd(1, .monotonic);
        const th = try std.Thread.spawn(.{}, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });

        const filler = try std.testing.allocator.alloc(u8, 70 * 1024);
        defer std.testing.allocator.free(filler);
        @memset(filler, 'a');
        const body = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"to\":\"bob@example.com\",\"subject\":\"Big\",\"body\":\"{s}\"}}",
            .{filler},
        );
        defer std.testing.allocator.free(body);

        var wbuf: [4096]u8 = undefined;
        var cw = client.writer(io, &wbuf);
        try cw.interface.print(
            "POST /accounts/gmail/send HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{body.len},
        );
        try cw.interface.writeAll(body);
        try cw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var cr = client.reader(io, &rbuf);
        const resp_bytes = try cr.interface.allocRemaining(std.testing.allocator, .limited(16 * 1024));
        defer std.testing.allocator.free(resp_bytes);
        client.close(io);
        th.join();

        try std.testing.expect(mem.startsWith(u8, resp_bytes, "HTTP/1.1 200 OK\r\n"));
        try std.testing.expect(mem.find(u8, resp_bytes, "x-content-type-options: nosniff\r\n") != null);
        try std.testing.expect(mem.find(u8, resp_bytes, "cache-control: no-store\r\n") != null);
        try std.testing.expect(mem.find(u8, resp_bytes, "\"queued\":true") != null);
    }

    // Case 3: >1 MiB body returns 413 Payload Too Large
    {
        var client = try listener.socket.address.connect(io, .{ .mode = .stream });
        const server_stream = try listener.accept(io);
        _ = active_conns.fetchAdd(1, .monotonic);
        const th = try std.Thread.spawn(.{}, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });

        var wbuf: [512]u8 = undefined;
        var cw = client.writer(io, &wbuf);
        try cw.interface.print(
            "POST /accounts/gmail/send HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{max_request_body + 1},
        );
        try cw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var cr = client.reader(io, &rbuf);
        const resp_bytes = try cr.interface.allocRemaining(std.testing.allocator, .limited(16 * 1024));
        defer std.testing.allocator.free(resp_bytes);
        client.close(io);
        th.join();

        try std.testing.expect(mem.startsWith(u8, resp_bytes, "HTTP/1.1 413 Payload Too Large\r\n"));
    }

    // Case 4: chunked >1 MiB body returns 413 Payload Too Large via StreamTooLong
    {
        var client = try listener.socket.address.connect(io, .{ .mode = .stream });
        const server_stream = try listener.accept(io);
        _ = active_conns.fetchAdd(1, .monotonic);
        const th = try std.Thread.spawn(.{}, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });

        var wbuf: [4096]u8 = undefined;
        var cw = client.writer(io, &wbuf);
        try cw.interface.writeAll(
            "POST /accounts/gmail/send HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
        );
        const chunk_payload = try std.testing.allocator.alloc(u8, 64 * 1024);
        defer std.testing.allocator.free(chunk_payload);
        @memset(chunk_payload, 'x');
        var sent: usize = 0;
        while (sent < max_request_body) : (sent += chunk_payload.len) {
            try cw.interface.print("{x}\r\n", .{chunk_payload.len});
            try cw.interface.writeAll(chunk_payload);
            try cw.interface.writeAll("\r\n");
        }
        try cw.interface.writeAll("1\r\nx\r\n0\r\n\r\n");
        try cw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var cr = client.reader(io, &rbuf);
        // Read response status + headers + body; server may close with unread tail causing RST after 413.
        var resp_buf: [4096]u8 = undefined;
        var resp_len: usize = 0;
        while (resp_len < resp_buf.len) {
            var iov = [_][]u8{resp_buf[resp_len..]};
            const n = cr.interface.readVec(&iov) catch break;
            if (n == 0) break;
            resp_len += n;
            if (mem.find(u8, resp_buf[0..resp_len], "\"request body too large\"") != null) break;
        }
        const resp_bytes = resp_buf[0..resp_len];
        client.close(io);
        th.join();

        try std.testing.expect(mem.startsWith(u8, resp_bytes, "HTTP/1.1 413 Payload Too Large\r\n"));
        try std.testing.expect(mem.find(u8, resp_bytes, "\"request body too large\"") != null);
    }
}

test "serveConnection releases SSE slot promptly when client disconnects" {
    const io = std.testing.io;
    const listen_addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var mock: MockBackend = .{};
    var active_conns: std.atomic.Value(usize) = .init(0);
    var active_sse: std.atomic.Value(usize) = .init(0);
    var event_hub: watcher.EventHub = .{};

    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    const server_stream = try listener.accept(io);
    _ = active_conns.fetchAdd(1, .monotonic);
    const th = try std.Thread.spawn(.{}, serveConnection, .{
        std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
    });

    var wbuf: [512]u8 = undefined;
    var cw = client.writer(io, &wbuf);
    try cw.interface.writeAll("GET /events?token=secret HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    try cw.interface.flush();

    var rbuf: [1024]u8 = undefined;
    var cr = client.reader(io, &rbuf);
    var got: [1024]u8 = undefined;
    var got_len: usize = 0;
    while (got_len < got.len) {
        var iov = [_][]u8{got[got_len..]};
        const n = try cr.interface.readVec(&iov);
        if (n == 0) break;
        got_len += n;
        if (mem.find(u8, got[0..got_len], ": connected\n\n") != null) break;
    }
    try std.testing.expect(mem.find(u8, got[0..got_len], "HTTP/1.1 200 OK\r\n") != null);
    try std.testing.expectEqual(@as(usize, 1), active_sse.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), active_conns.load(.monotonic));

    // Live change notification wakes the pipe immediately.
    event_hub.notify(io);
    var ev_buf: [256]u8 = undefined;
    var ev_len: usize = 0;
    while (ev_len < ev_buf.len) {
        var iov = [_][]u8{ev_buf[ev_len..]};
        const n = try cr.interface.readVec(&iov);
        if (n == 0) break;
        ev_len += n;
        if (mem.find(u8, ev_buf[0..ev_len], "event: change\ndata: {\"v\":2}\n\n") != null) break;
    }
    try std.testing.expect(mem.find(u8, ev_buf[0..ev_len], "event: change\ndata: {\"v\":2}\n\n") != null);

    // Closing the client must wake poll() immediately via kernel FIN/HUP (not polling or 25s heartbeat).
    const t0 = Io.Timestamp.now(io, .awake);
    client.close(io);
    th.join();
    const elapsed_ms = t0.untilNow(io, .awake).toMilliseconds();

    try std.testing.expectEqual(@as(usize, 0), active_sse.load(.monotonic));
    try std.testing.expect(elapsed_ms < 500);
}
