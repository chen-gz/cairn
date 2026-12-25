const std = @import("std");
const Io = std.Io;
const http = std.http;
const mem = std.mem;
const ascii = std.ascii;
const Allocator = mem.Allocator;

const neverest = @import("neverest.zig");
const watcher = @import("watcher.zig");

const ui_html = @embedFile("ui.html");
const max_request_body: usize = 64 * 1024; // 64 KiB
const max_concurrent_conns: usize = 64;
const max_sse_conns: usize = 16;
const sse_heartbeat_secs: i64 = 25;

pub const RequestHeaders = struct {
    authorization: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    host: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};

pub fn isLoopbackHost(host: []const u8) bool {
    if (ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (mem.eql(u8, host, "::1") or mem.eql(u8, host, "[::1]")) return true;
    if (mem.startsWith(u8, host, "127.")) return true;
    return false;
}

pub const ServerConfig = struct {
    listen_host: []const u8 = "127.0.0.1",
    listen_port: u16 = 3579,
    store_root: []const u8,
    home_dir: []const u8 = "",
    default_account: ?[]const u8 = null,
    api_token: ?[]const u8 = null,
    neverest_bin: []const u8 = "neverest",
    himalaya_bin: []const u8 = "himalaya",
    sqlite_bin: []const u8 = "sqlite3",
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
    health,
    events,
    accounts,
    sync: struct {
        account: ?[]const u8,
        queue_only: bool,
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
    sync_store: *const fn (ctx: *anyopaque, arena: Allocator, account: ?[]const u8, queue_only: bool) anyerror![]u8,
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
        return self.store.listAccounts(arena);
    }

    fn listMailboxesImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8) anyerror!MailboxesResult {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        const res = try self.store.listMailboxes(arena, account);
        return .{ .account = res.account, .mailboxes = res.mailboxes };
    }

    fn syncStoreImpl(ctx: *anyopaque, arena: Allocator, account: ?[]const u8, queue_only: bool) anyerror![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return self.store.sync(arena, account, queue_only);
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
        return .{ .sync = .{
            .account = account,
            .queue_only = parseBoolParam(getQueryParam(query, "queue_only")),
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

    if (route == .index) {
        return .{
            .status = .ok,
            .body = ui_html,
            .content_type = "text/html; charset=utf-8",
        };
    }

    if (route == .health) {
        return .{
            .status = .ok,
            .body = "{\"status\":\"ok\"}",
        };
    }

    if (api_token) |expected| {
        if (!checkBearerToken(headers.authorization, expected)) {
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
        .index, .health, .events => unreachable,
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
            const body = backend.sync_store(backend.ctx, arena, params.account, params.queue_only) catch |err| {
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
    return .{
        .status = .bad_gateway,
        .body = try jsonError(arena, @errorName(err)),
    };
}

pub fn run(gpa: Allocator, io: Io, cfg: ServerConfig) !void {
    var write_mutex: Io.Mutex = .init;
    var nv_backend: NeverestBackend = .{
        .home_dir = cfg.home_dir,
        .store = .{
            .io = io,
            .store_root = cfg.store_root,
            .default_account = cfg.default_account,
            .neverest_bin = cfg.neverest_bin,
            .himalaya_bin = cfg.himalaya_bin,
            .sqlite_bin = cfg.sqlite_bin,
            .write_mutex = &write_mutex,
        },
    };

    var active_conns: std.atomic.Value(usize) = .init(0);
    var active_sse: std.atomic.Value(usize) = .init(0);
    var event_hub: watcher.EventHub = .{};

    watcher.startStoreWatcher(gpa, io, cfg.store_root, &event_hub) catch |err| {
        std.log.warn("failed to start store watcher: {s}", .{@errorName(err)});
    };

    const addr = try Io.net.IpAddress.parse(cfg.listen_host, cfg.listen_port);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    std.log.info(
        "Cairn HTTP API listening on http://{s}:{d} (neverest store: {s})",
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
        const thread = std.Thread.spawn(.{}, serveConnection, .{ gpa, io, stream, cfg.api_token, nv_backend.backend(), &active_conns, &active_sse, &event_hub }) catch |err| {
            _ = active_conns.fetchSub(1, .monotonic);
            std.log.err("spawn failed: {s}", .{@errorName(err)});
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn serveSse(
    io: Io,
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
                "Connection: close\r\n" ++
                "Content-Length: 31\r\n\r\n" ++
                "{\"error\":\"too many SSE clients\"}",
        ) catch {};
        writer.flush() catch {};
        return;
    }
    defer _ = active_sse.fetchSub(1, .monotonic);

    writer.writeAll(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream; charset=utf-8\r\n" ++
            "Cache-Control: no-cache\r\n" ++
            "X-Accel-Buffering: no\r\n" ++
            "Connection: close\r\n\r\n" ++
            ": connected\n\n",
    ) catch return;
    writer.flush() catch return;

    var last_ver = hub.current(io);
    while (true) {
        const next_ver = hub.waitForChange(io, last_ver, sse_heartbeat_secs);
        if (next_ver != last_ver) {
            last_ver = next_ver;
            var msg_buf: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "event: change\ndata: {{\"v\":{d}}}\n\n", .{next_ver}) catch return;
            writer.writeAll(msg) catch return;
            writer.flush() catch return;
        } else {
            writer.writeAll(": ping\n\n") catch return;
            writer.flush() catch return;
        }
    }
}

fn serveConnection(
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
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
    var stream_reader = stream.reader(io, &recv_buf);
    var stream_writer = stream.writer(io, &send_buf);
    var http_server = http.Server.init(&stream_reader.interface, &stream_writer.interface);

    while (true) {
        var req = http_server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            error.ReadFailed => {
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
                req_headers.host = arena.dupe(u8, h.value) catch return;
            } else if (ascii.eqlIgnoreCase(h.name, "content-type")) {
                req_headers.content_type = arena.dupe(u8, h.value) catch return;
            }
        }

        // Handle SSE live-update stream directly without buffering the whole response.
        if (method == .GET and isEventsPath(target)) {
            if (api_token) |expected| {
                const q_tok = getEventsQueryToken(arena, target);
                const bearer_ok = checkBearerToken(req_headers.authorization, expected);
                const query_ok = if (q_tok) |t| (t.len == expected.len and mem.eql(u8, t, expected)) else false;
                if (!bearer_ok and !query_ok) {
                    req.respond("{\"error\":\"unauthorized\"}", .{
                        .status = .unauthorized,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                        },
                    }) catch {};
                    return;
                }
            }
            // Move connection slot from normal API pool to dedicated SSE pool.
            _ = active_conns.fetchSub(1, .monotonic);
            released_conn = true;
            serveSse(io, &stream_writer.interface, event_hub, active_sse);
            return;
        }

        // Read/drain request body whenever present so keep-alive connections never lose framing.
        var req_body: []const u8 = "";
        if (method == .POST or has_body) {
            var body_buf: [4096]u8 = undefined;
            if (req.readerExpectContinue(&body_buf)) |body_reader| {
                req_body = body_reader.allocRemaining(arena, .limited(max_request_body)) catch |err| {
                    std.log.warn("failed to read request body: {s}", .{@errorName(err)});
                    req.respond("{\"error\":\"invalid request body\"}", .{
                        .status = .bad_request,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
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
            },
        }) catch return;

        if (!keep_alive) return;
    }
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

fn checkSameOrigin(origin_opt: ?[]const u8, host_opt: ?[]const u8) bool {
    const origin = origin_opt orelse return true; // Non-browser CLI clients omit Origin.
    const host = host_opt orelse return false;
    const scheme_sep = mem.find(u8, origin, "://") orelse return false;
    const rest = origin[scheme_sep + 3 ..];
    const path_start = mem.findScalar(u8, rest, '/') orelse rest.len;
    const origin_host = rest[0..path_start];
    return ascii.eqlIgnoreCase(origin_host, host);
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

    fn syncStore(_: *anyopaque, arena: Allocator, account: ?[]const u8, queue_only: bool) anyerror![]u8 {
        const name = try resolve(account);
        return std.fmt.allocPrint(arena, "{{\"synced\":\"{s}\",\"queue_only\":{}}}", .{ name, queue_only });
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
    try std.testing.expect(sync_r.sync.queue_only);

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
