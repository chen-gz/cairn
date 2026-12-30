const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const mem = std.mem;
const ascii = std.ascii;
const Allocator = mem.Allocator;

const neverest = @import("neverest.zig");
const watcher = @import("watcher.zig");
const remote_image = @import("remote_image.zig");
const account_setup = @import("account_setup.zig");
const cairn_config = @import("cairn_config.zig");
const pim = @import("pim.zig");
const oauth = @import("oauth.zig");
const carillon = @import("carillon.zig");
const http_util = @import("http_util.zig");
const http_io = @import("http_io.zig");

pub const isLoopbackHost = http_util.isLoopbackHost;
pub const normalizeListenHost = http_util.normalizeListenHost;
pub const validateAllowedHosts = http_util.validateAllowedHosts;
pub const percentDecodePath = http_util.percentDecodePath;
pub const percentDecodeQuery = http_util.percentDecodeQuery;
const checkQueryToken = http_util.checkQueryToken;
const isEventsPath = http_util.isEventsPath;
const getEventsQueryToken = http_util.getEventsQueryToken;
const validRequestHost = http_util.validRequestHost;
const checkSameOrigin = http_util.checkSameOrigin;
const isJsonContentType = http_util.isJsonContentType;
const jsonError = http_util.jsonError;
const checkBearerToken = http_util.checkBearerToken;
const parseBoolParam = http_util.parseBoolParam;
const getQueryParam = http_util.getQueryParam;
const serveSse = http_io.serveSse;
const TimedStreamReader = http_io.TimedStreamReader;
const TimedStreamWriter = http_io.TimedStreamWriter;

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
        @embedFile("web/js/08-pim.js") ++
        @embedFile("web/js/09-settings-init.js") ++
        "})();\n";
};
const max_request_body: usize = 1024 * 1024; // 1 MiB
const max_concurrent_conns: usize = 64;
const max_sse_conns: usize = 16;
const socket_io_timeout_ms = http_io.socket_io_timeout_ms;

pub const RequestHeaders = struct {
    authorization: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    host: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};

pub const ServerConfig = struct {
    listen_host: []const u8 = "127.0.0.1",
    listen_port: u16 = 3579,
    allowed_hosts: []const u8 = "",
    store_root: []const u8,
    home_dir: []const u8 = "",
    xdg_config_home: []const u8 = "",
    default_account: ?[]const u8 = null,
    api_token: ?[]const u8 = null,
    sync_options: neverest.native.graph.Options = .{},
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
    pim_overview,
    pim_list: struct {
        kind: pim.Kind,
        collection: ?[]const u8,
        query: ?[]const u8,
        limit: usize,
        offset: usize,
    },
    pim_detail: struct { kind: pim.Kind, id: u64 },
    pim_sync,
    oauth_start,
    oauth_status: []const u8,
    oauth_callback: struct {
        state: []const u8,
        code: ?[]const u8,
    },
    image_proxy,
    setup,
    setup_initialize,
    update_password: struct {
        account: ?[]const u8,
    },
    check_account: struct {
        account: ?[]const u8,
    },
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
    fetch_image: ?*const fn (ctx: *anyopaque, arena: Allocator, url: []const u8) anyerror!remote_image.Image = null,
    setup_status: ?*const fn (ctx: *anyopaque, arena: Allocator) anyerror!account_setup.Status = null,
    setup_account: ?*const fn (ctx: *anyopaque, arena: Allocator, req: account_setup.Request) anyerror!account_setup.Result = null,
    initialize_account: ?*const fn (ctx: *anyopaque, arena: Allocator, account: []const u8) anyerror!account_setup.Result = null,
    update_password: ?*const fn (ctx: *anyopaque, arena: Allocator, account: []const u8, req: account_setup.PasswordRequest) anyerror!account_setup.PasswordResult = null,
    check_account: ?*const fn (ctx: *anyopaque, arena: Allocator, account: []const u8) anyerror!account_setup.CheckResult = null,
    pim_overview: ?*const fn (ctx: *anyopaque, arena: Allocator) anyerror!pim.Overview = null,
    pim_list: ?*const fn (ctx: *anyopaque, arena: Allocator, kind: pim.Kind, collection: ?[]const u8, query: ?[]const u8, limit: usize, offset: usize) anyerror!pim.List = null,
    pim_detail: ?*const fn (ctx: *anyopaque, arena: Allocator, kind: pim.Kind, id: u64) anyerror!?pim.Detail = null,
    pim_sync: ?*const fn (ctx: *anyopaque, arena: Allocator, account: []const u8) anyerror![]u8 = null,
    oauth_start: ?*const fn (ctx: *anyopaque, arena: Allocator, req: oauth.Request) anyerror!oauth.Start = null,
    oauth_status: ?*const fn (ctx: *anyopaque, arena: Allocator, state: []const u8) anyerror!oauth.Status = null,
    oauth_callback: ?*const fn (ctx: *anyopaque, arena: Allocator, state: []const u8, code: ?[]const u8) anyerror!bool = null,
};

pub const NeverestBackend = struct {
    store: neverest.Store,
    home_dir: []const u8 = "",
    setup_error: ?anyerror = null,
    image_proxy: ?*remote_image.Proxy = null,
    carillon_control: ?*carillon.Control = null,
    oauth_sessions: ?*oauth.Sessions = null,
    oauth_port: u16 = 3579,
    oauth_allowed_hosts: []const u8 = "",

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
            .fetch_image = fetchImageImpl,
            .setup_status = setupStatusImpl,
            .setup_account = setupAccountImpl,
            .initialize_account = initializeAccountImpl,
            .update_password = updatePasswordImpl,
            .check_account = checkAccountImpl,
            .pim_overview = pimOverviewImpl,
            .pim_list = pimListImpl,
            .pim_detail = pimDetailImpl,
            .pim_sync = pimSyncImpl,
            .oauth_start = oauthStartImpl,
            .oauth_status = oauthStatusImpl,
            .oauth_callback = oauthCallbackImpl,
        };
    }

    fn fetchImageImpl(ctx: *anyopaque, arena: Allocator, url: []const u8) !remote_image.Image {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        if (self.image_proxy) |proxy| return proxy.fetch(arena, url);
        return remote_image.fetch(arena, std.heap.page_allocator, self.store.io, url);
    }

    fn setupStatusImpl(ctx: *anyopaque, arena: Allocator) !account_setup.Status {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        if (self.setup_error) |err| return err;
        return account_setup.status(arena, self.store);
    }

    fn setupAccountImpl(ctx: *anyopaque, arena: Allocator, req: account_setup.Request) !account_setup.Result {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        const res = try account_setup.add(arena, self.store, req);
        if (self.carillon_control) |control| control.reload(self.store.io);
        return res;
    }

    fn initializeAccountImpl(ctx: *anyopaque, arena: Allocator, account: []const u8) !account_setup.Result {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return account_setup.initialize(arena, self.store, account);
    }

    fn updatePasswordImpl(ctx: *anyopaque, arena: Allocator, account: []const u8, req: account_setup.PasswordRequest) !account_setup.PasswordResult {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return account_setup.updatePassword(arena, self.store, account, req);
    }

    fn checkAccountImpl(ctx: *anyopaque, arena: Allocator, account: []const u8) !account_setup.CheckResult {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return account_setup.checkAccount(arena, self.store, account);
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

    fn pimOverviewImpl(ctx: *anyopaque, arena: Allocator) !pim.Overview {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return pim.overview(self.store, arena);
    }

    fn pimListImpl(ctx: *anyopaque, arena: Allocator, kind: pim.Kind, collection: ?[]const u8, query: ?[]const u8, limit: usize, offset: usize) !pim.List {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return pim.list(self.store, arena, kind, collection, query, limit, offset);
    }

    fn pimDetailImpl(ctx: *anyopaque, arena: Allocator, kind: pim.Kind, id: u64) !?pim.Detail {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return pim.detail(self.store, arena, kind, id);
    }

    fn pimSyncImpl(ctx: *anyopaque, arena: Allocator, account: []const u8) ![]u8 {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        return pim.sync(self.store, arena, account);
    }

    fn oauthStartImpl(ctx: *anyopaque, arena: Allocator, input: oauth.Request) !oauth.Start {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        const sessions = self.oauth_sessions orelse return error.OAuthUnavailable;
        var req = input;
        req.email = mem.trim(u8, req.email, " \t\r\n");
        try account_setup.validateEmail(req.email);
        const loaded = try cairn_config.load(arena, self.store.io, self.store.home_dir, self.store.xdg_config_home);
        const accounts = try cairn_config.merge(arena, loaded);
        for (accounts) |account| {
            if (!ascii.eqlIgnoreCase(account.email, req.email)) continue;
            if (account.provider != req.provider) return error.AccountAlreadyConfigured;
            req.sync_contacts = req.sync_contacts or account.sync_contacts;
            req.sync_calendar = req.sync_calendar or account.sync_calendar;
        }
        const clients = if (loaded.declared) |declared| declared.oauth_clients else cairn_config.OAuthClients{};
        const configured = switch (req.provider) {
            .gmail => clients.google,
            .outlook => clients.microsoft,
            .icloud => return error.OAuthUnsupported,
        };
        const default_redirect = try std.fmt.allocPrint(arena, "http://{s}:{d}/oauth/callback", .{ if (req.provider == .outlook) "localhost" else "127.0.0.1", self.oauth_port });
        const redirect = if (configured) |client| client.redirect_uri orelse default_redirect else default_redirect;
        if (!validOAuthRedirect(redirect, self.oauth_port, self.oauth_allowed_hosts)) return error.OAuthInvalidRedirect;
        // Reauthorization can reuse the original client registration from the
        // encrypted record without exposing it to the browser.
        if (req.client_id == null and configured == null) {
            const root = try cairn_config.directory(arena, self.store.home_dir, self.store.xdg_config_home);
            if (oauth.storedClient(arena, self.store.io, root, req.provider, req.email, redirect)) |saved| {
                req.client_id = saved.client_id;
                if (req.client_secret == null) req.client_secret = saved.client_secret;
            } else |_| {}
        }
        return sessions.start(arena, req, configured, default_redirect);
    }

    fn oauthStatusImpl(ctx: *anyopaque, arena: Allocator, state: []const u8) !oauth.Status {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        const sessions = self.oauth_sessions orelse return error.OAuthUnavailable;
        return sessions.status(arena, state);
    }

    fn oauthCallbackImpl(ctx: *anyopaque, arena: Allocator, state: []const u8, code: ?[]const u8) !bool {
        const self: *NeverestBackend = @ptrCast(@alignCast(ctx));
        const sessions = self.oauth_sessions orelse return error.OAuthUnavailable;
        const session = try sessions.claim(state);
        var status: oauth.Status = .{ .phase = "failed", .message = "Authorization was canceled or refused." };
        defer sessions.finish(session, status);
        const grant = code orelse return false;
        const root = try cairn_config.directory(arena, self.store.home_dir, self.store.xdg_config_home);
        const folders = oauth.authorize(arena, self.store.io, root, session.request, session.client, session.scope, grant, session.verifier) catch |err| {
            status.message = oauthErrorMessage(err);
            return false;
        };
        const loaded = try cairn_config.load(arena, self.store.io, self.store.home_dir, self.store.xdg_config_home);
        if (loaded.declared) |declared| {
            for (declared.accounts) |account| {
                if (!account.oauth or !ascii.eqlIgnoreCase(account.email, session.request.email)) continue;
                _ = account_setup.materialize(arena, self.store) catch |err| {
                    status.message = oauthErrorMessage(err);
                    return false;
                };
                break;
            }
        }
        var attempt: usize = 0;
        const wait_deadline = (Io.Timeout{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } }).toDeadline(self.store.io);
        const result = while (true) : (attempt += 1) {
            break account_setup.addOAuth(arena, self.store, session.request, folders) catch |err| {
                if (err == error.SyncInProgress and attempt < 4) {
                    self.store.waitUntilIdle(wait_deadline) catch |wait_err| {
                        if (wait_err != error.Canceled) status.message = oauthErrorMessage(err);
                        return false;
                    };
                    continue;
                }
                // A separate process can hold the configuration file lock;
                // unlike the in-process gate it has no completion callback.
                if (err == error.SetupLockBusy and attempt < 4) {
                    Io.sleep(self.store.io, .fromSeconds(2), .awake) catch return false;
                    continue;
                }
                status.message = if (err == error.OAuthDeclarationRequired)
                    "OAuth credentials saved. Enable oauth and any contact/calendar options in this account's declarative Cairn configuration, then restart."
                else
                    oauthErrorMessage(err);
                return false;
            };
        };
        if (self.carillon_control) |control| control.reload(self.store.io);
        status = .{ .phase = "success", .account = result.account, .ready = result.ready, .first_account = result.first_account };
        return true;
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
    if (mem.eql(u8, path, "/oauth/start")) return .oauth_start;
    if (mem.eql(u8, path, "/oauth/status")) {
        const state = getQueryParam(query, "state") orelse return .{ .bad_request = "missing OAuth state" };
        return .{ .oauth_status = try percentDecodeQuery(arena, state) };
    }
    if (mem.eql(u8, path, "/oauth/callback")) {
        const state = getQueryParam(query, "state") orelse return .{ .bad_request = "missing OAuth state" };
        return .{ .oauth_callback = .{
            .state = try percentDecodeQuery(arena, state),
            .code = if (getQueryParam(query, "code")) |raw| try percentDecodeQuery(arena, raw) else null,
        } };
    }
    if (mem.eql(u8, path, "/pim")) return .pim_overview;
    if (mem.eql(u8, path, "/pim/sync")) return .pim_sync;
    for ([_]pim.Kind{ .contacts, .calendar }) |kind| {
        const prefix = try std.fmt.allocPrint(arena, "/pim/{s}", .{@tagName(kind)});
        if (mem.eql(u8, path, prefix)) {
            const limit = if (getQueryParam(query, "limit")) |raw| std.fmt.parseInt(usize, raw, 10) catch return .{ .bad_request = "invalid limit" } else 50;
            const offset = if (getQueryParam(query, "offset")) |raw| std.fmt.parseInt(usize, raw, 10) catch return .{ .bad_request = "invalid offset" } else 0;
            if (limit == 0 or limit > 200) return .{ .bad_request = "limit must be between 1 and 200" };
            return .{ .pim_list = .{
                .kind = kind,
                .collection = if (getQueryParam(query, "collection")) |raw| try percentDecodeQuery(arena, raw) else null,
                .query = if (getQueryParam(query, "q")) |raw| try percentDecodeQuery(arena, raw) else null,
                .limit = limit,
                .offset = offset,
            } };
        }
        if (mem.startsWith(u8, path, prefix) and path.len > prefix.len and path[prefix.len] == '/') {
            const id = std.fmt.parseInt(u64, path[prefix.len + 1 ..], 10) catch return .{ .bad_request = "invalid item id" };
            if (id == 0) return .{ .bad_request = "invalid item id" };
            return .{ .pim_detail = .{ .kind = kind, .id = id } };
        }
    }
    if (mem.eql(u8, path, "/image-proxy")) return .image_proxy;
    if (mem.eql(u8, path, "/setup")) return .setup;
    if (mem.eql(u8, path, "/setup/initialize")) return .setup_initialize;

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

    if (mem.eql(u8, sub_path, "/password")) {
        return .{ .update_password = .{ .account = account } };
    }

    if (mem.eql(u8, sub_path, "/check")) {
        return .{ .check_account = .{ .account = account } };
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
        .sync, .pim_sync, .oauth_start, .update_flags, .move_email, .send_email, .save_draft, .image_proxy, .setup_initialize, .update_password, .check_account => method == .POST,
        .oauth_callback => method == .GET,
        .setup => method == .GET or method == .POST,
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
        .oauth_callback => |params| {
            const callback = backend.oauth_callback orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "OAuth unavailable") };
            const ok = callback(backend.ctx, arena, params.state, params.code) catch false;
            return .{
                .status = if (ok) .ok else .bad_request,
                .content_type = "text/html; charset=utf-8",
                .body = if (ok)
                    "<!doctype html><meta name=\"referrer\" content=\"no-referrer\"><title>Cairn</title><h1>Authorization complete</h1><p>Return to Cairn to continue.</p>"
                else
                    "<!doctype html><meta name=\"referrer\" content=\"no-referrer\"><title>Cairn</title><h1>Authorization incomplete</h1><p>Return to Cairn for details.</p>",
            };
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
    if (route == .oauth_start or route == .update_flags or route == .move_email or route == .send_email or route == .save_draft or route == .image_proxy or route == .setup_initialize or route == .update_password or route == .pim_sync or (route == .setup and method == .POST)) {
        if (!isJsonContentType(headers.content_type)) {
            return .{
                .status = .unsupported_media_type,
                .body = try jsonError(arena, "Content-Type must be application/json"),
            };
        }
    }

    switch (route) {
        .index, .styles_css, .mobile_css, .app_js, .health, .oauth_callback => unreachable,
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
        .oauth_start => {
            const req = std.json.parseFromSliceLeaky(oauth.Request, arena, req_body, .{}) catch
                return .{ .status = .bad_request, .body = try jsonError(arena, "invalid OAuth request") };
            const start = backend.oauth_start orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "OAuth unavailable") };
            const result = start(backend.ctx, arena, req) catch |err| return .{ .status = .bad_request, .body = try jsonError(arena, oauthErrorMessage(err)) };
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
        },
        .oauth_status => |state| {
            const status_fn = backend.oauth_status orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "OAuth unavailable") };
            const result = status_fn(backend.ctx, arena, state) catch |err| return .{ .status = .not_found, .body = try jsonError(arena, oauthErrorMessage(err)) };
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
        },
        .pim_overview => {
            const load = backend.pim_overview orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "contacts and calendar unavailable") };
            const result = load(backend.ctx, arena) catch |err| return backendErrorResponse(arena, err);
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
        },
        .pim_list => |params| {
            const load = backend.pim_list orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "contacts and calendar unavailable") };
            const result = load(backend.ctx, arena, params.kind, params.collection, params.query, params.limit, params.offset) catch |err| return backendErrorResponse(arena, err);
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
        },
        .pim_detail => |params| {
            const load = backend.pim_detail orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "contacts and calendar unavailable") };
            const result = load(backend.ctx, arena, params.kind, params.id) catch |err| {
                if (err == error.BodyNotHydrated) return .{ .status = .not_found, .body = try jsonError(arena, "item is not downloaded; synchronize the account") };
                return backendErrorResponse(arena, err);
            };
            if (result) |item| return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, item, .{}) };
            return .{ .status = .not_found, .body = try jsonError(arena, "item not found") };
        },
        .pim_sync => {
            const req = std.json.parseFromSliceLeaky(struct { account: []const u8 }, arena, req_body, .{}) catch
                return .{ .status = .bad_request, .body = try jsonError(arena, "invalid sync account") };
            const sync_fn = backend.pim_sync orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "contacts and calendar unavailable") };
            const result = sync_fn(backend.ctx, arena, req.account) catch |err| return backendErrorResponse(arena, err);
            return .{ .status = .ok, .body = result };
        },
        .image_proxy => {
            const data = std.json.parseFromSliceLeaky(struct { url: []const u8 }, arena, req_body, .{}) catch {
                return .{ .status = .bad_request, .body = try jsonError(arena, "invalid image request") };
            };
            const load = backend.fetch_image orelse {
                return .{ .status = .service_unavailable, .body = try jsonError(arena, "image proxy unavailable") };
            };
            const image = load(backend.ctx, arena, data.url) catch |err| {
                const status: http.Status = switch (err) {
                    error.InvalidImageUrl => .bad_request,
                    error.BlockedImageAddress => .forbidden,
                    error.NotAnImage => .unsupported_media_type,
                    error.ImageTooLarge, error.StreamTooLong => .payload_too_large,
                    error.ImageProxyBusy => .service_unavailable,
                    error.ImageTimeout => .gateway_timeout,
                    else => .bad_gateway,
                };
                return .{ .status = status, .body = try jsonError(arena, "remote image unavailable") };
            };
            return .{ .status = .ok, .body = image.bytes, .content_type = image.content_type };
        },
        .setup => {
            if (method == .GET) {
                const load = backend.setup_status orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "account setup unavailable") };
                const status = load(backend.ctx, arena) catch |err| return setupErrorResponse(arena, err);
                return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, status, .{}) };
            }
            const req = std.json.parseFromSliceLeaky(account_setup.Request, arena, req_body, .{}) catch
                return .{ .status = .bad_request, .body = try jsonError(arena, "invalid account setup fields") };
            const setup = backend.setup_account orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "account setup unavailable") };
            const result = setup(backend.ctx, arena, req) catch |err| return setupErrorResponse(arena, err);
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
        },
        .setup_initialize => {
            const req = std.json.parseFromSliceLeaky(struct { account: []const u8 }, arena, req_body, .{}) catch
                return .{ .status = .bad_request, .body = try jsonError(arena, "invalid account") };
            const initialize = backend.initialize_account orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "account setup unavailable") };
            const result = initialize(backend.ctx, arena, req.account) catch |err| return setupErrorResponse(arena, err);
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
        },
        .update_password => |params| {
            const account_name = params.account orelse return .{ .status = .bad_request, .body = try jsonError(arena, "missing account") };
            const req = std.json.parseFromSliceLeaky(account_setup.PasswordRequest, arena, req_body, .{}) catch
                return .{ .status = .bad_request, .body = try jsonError(arena, "invalid password payload") };
            const update_fn = backend.update_password orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "password update unavailable") };
            const result = update_fn(backend.ctx, arena, account_name, req) catch |err| return setupErrorResponse(arena, err);
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
        },
        .check_account => |params| {
            const account_name = params.account orelse return .{ .status = .bad_request, .body = try jsonError(arena, "missing account") };
            const check_fn = backend.check_account orelse return .{ .status = .service_unavailable, .body = try jsonError(arena, "account check unavailable") };
            const result = check_fn(backend.ctx, arena, account_name) catch |err| return setupErrorResponse(arena, err);
            return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(arena, result, .{}) };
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

fn validOAuthRedirect(raw: []const u8, port: u16, allowed_hosts: []const u8) bool {
    const uri = std.Uri.parse(raw) catch return false;
    if (uri.host == null or uri.user != null or uri.password != null or uri.fragment != null or uri.query != null) return false;
    const sep = mem.find(u8, raw, "://") orelse return false;
    const path = mem.findScalarPos(u8, raw, sep + 3, '/') orelse return false;
    if (!mem.eql(u8, raw[path..], "/oauth/callback")) return false;
    const authority = raw[sep + 3 .. path];
    if (!validRequestHost(authority, "127.0.0.1", allowed_hosts)) return false;
    if (ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (!ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    var host_buffer: [256]u8 = undefined;
    const host = uri.host.?.toRaw(&host_buffer) catch return false;
    return isLoopbackHost(host) and (uri.port orelse 80) == port;
}

fn oauthErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.OAuthClientMissing => "Configure an OAuth client ID and the required client secret.",
        error.OAuthInvalidRedirect => "OAuth redirect URI must point to Cairn's loopback callback or an allowed HTTPS host.",
        error.OAuthIdentityMismatch => "The authorized account does not match the supplied email address.",
        error.OAuthProviderRejected => "The provider rejected authorization. Verify the client registration, redirect URI and permissions.",
        error.OAuthAuthorizationRequired => "Authorize the account again to obtain a refresh token.",
        error.OAuthStateInvalid => "OAuth session expired or was already used. Start authorization again.",
        error.OAuthSessionsBusy => "Too many authorization sessions are active. Retry in a few minutes.",
        error.OAuthUnsupported => "OAuth is available for Google and Outlook accounts.",
        error.InvalidEmail => "Enter a valid email address.",
        error.AccountAlreadyConfigured => "This account is already configured with a different provider or external configuration.",
        error.SetupConnectionFailed => "OAuth credentials saved, but the provider connection check failed.",
        error.CredentialStoreFailed, error.CredentialStoreUnavailable => "Unable to save OAuth credentials in the platform credential store.",
        error.SyncInProgress, error.SetupLockBusy => "OAuth credentials saved. Retry account initialization after the current sync.",
        else => "OAuth authorization could not be completed. Check the provider and local configuration.",
    };
}

fn setupErrorResponse(arena: Allocator, err: anyerror) !Response {
    if (err == error.Canceled) return error.Canceled;
    const status: http.Status, const message: []const u8 = switch (err) {
        error.InvalidEmail => .{ .bad_request, "Enter a valid email address" },
        error.InvalidAppPassword => .{ .bad_request, "Enter a valid app password" },
        error.OAuthAuthorizationRequired => .{ .bad_request, "Authorize this account with OAuth" },
        error.AccountAlreadyConfigured => .{ .conflict, "This email account is already configured" },
        error.SyncInProgress, error.SetupLockBusy => .{ .conflict, "Another sync or account setup is running" },
        error.SetupConfigConflict => .{ .conflict, "The account configuration changed or is externally managed; retry after checking the configuration files" },
        error.SetupConfigInvalid, neverest.StoreError.StoreConfigMismatch => .{ .conflict, "Check the shared account configuration and store path" },
        error.SetupConnectionFailed => .{ .bad_gateway, "Provider connection check failed. Check the email address, app password and network connection." },
        error.CredentialStoreFailed => .{ .service_unavailable, "Unable to save the app password in the platform credential store. Unlock the keyring and retry." },
        error.CredentialAlreadyExists => .{ .conflict, "A credential item already exists. Retry account setup." },
        error.CredentialStoreUnavailable => .{ .service_unavailable, "This platform does not have the configured credential store." },
        error.PasswordUpdateUnsupported => .{ .unprocessable_entity, "This account's password is not stored in the platform keyring/Keychain and cannot be updated from the UI." },
        error.AccountNotFound => .{ .not_found, "Account not found" },
        else => .{ .internal_server_error, "Account setup could not update the local configuration" },
    };
    return .{ .status = status, .body = try jsonError(arena, message) };
}

fn backendErrorResponse(arena: Allocator, err: anyerror) !Response {
    if (err == error.Canceled) return error.Canceled;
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
    if (err == neverest.StoreError.AmbiguousMailbox) {
        return .{ .status = .conflict, .body = try jsonError(arena, "mailbox name exists on multiple sources; specify the collection id") };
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
        return .{ .status = .conflict, .body = try jsonError(arena, "Configured store root or account does not match Cairn; check the shared config.toml") };
    }
    if (err == neverest.StoreError.SendConfigMissing) {
        return .{
            .status = .unprocessable_entity,
            .body = try jsonError(arena, "sender address not configured; set the email in Cairn config.json or cairn/himalaya/config.toml"),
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

    var image_proxy = remote_image.Proxy.init(gpa, io);
    defer image_proxy.deinit();
    var oauth_sessions: oauth.Sessions = .{ .gpa = gpa, .io = io };
    defer oauth_sessions.deinit();

    var write_mutex: Io.Mutex = .init;
    var carillon_control: carillon.Control = .{};
    var sync_gate: neverest.SyncGate = .{ .completion = carillon_control.syncCompletion() };
    var nv_backend: NeverestBackend = .{
        .home_dir = cfg.home_dir,
        .image_proxy = &image_proxy,
        .carillon_control = &carillon_control,
        .oauth_sessions = &oauth_sessions,
        .oauth_port = cfg.listen_port,
        .oauth_allowed_hosts = cfg.allowed_hosts,
        .store = .{
            .io = io,
            .store_root = cfg.store_root,
            .default_account = cfg.default_account,
            .xdg_config_home = cfg.xdg_config_home,
            .home_dir = cfg.home_dir,
            .gpa = gpa,
            .sync_options = cfg.sync_options,
            .write_mutex = &write_mutex,
            .sync_gate = &sync_gate,
            .db_pool = &db_pool,
        },
    };
    var config_arena = std.heap.ArenaAllocator.init(gpa);
    defer config_arena.deinit();
    const declared_accounts = account_setup.materialize(config_arena.allocator(), nv_backend.store) catch |err| blk: {
        nv_backend.setup_error = err;
        std.log.err("Cairn account configuration: {s}", .{@errorName(err)});
        break :blk &.{};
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

    conn_group.concurrent(io, watcher.watchStore, .{ gpa, io, cfg.store_root, &event_hub }) catch |err| {
        std.log.warn("failed to start store watcher: {s}", .{@errorName(err)});
    };
    if (declared_accounts.len > 0) {
        conn_group.concurrent(io, initializeDeclaredAccounts, .{ gpa, nv_backend.store, declared_accounts, &event_hub }) catch |err| {
            std.log.warn("unable to start declarative account setup: {s}", .{@errorName(err)});
        };
    }
    conn_group.concurrent(io, carillon.run, .{carillon.Supervisor{
        .gpa = gpa,
        .store = nv_backend.store,
        .hub = &event_hub,
        .control = &carillon_control,
    }}) catch |err| {
        std.log.warn("unable to start carillon watcher: {s}", .{@errorName(err)});
    };

    std.log.info(
        "Cairn HTTP API listening on http://{s}:{d} (neverest store: {s}, sqlite: in-process)",
        .{ cfg.listen_host, cfg.listen_port, cfg.store_root },
    );

    while (true) {
        const stream = listener.accept(io) catch |err| {
            if (err == error.Canceled) return error.Canceled;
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

fn initializeDeclaredAccounts(gpa: Allocator, store: neverest.Store, declared: []const cairn_config.Account, hub: *watcher.EventHub) void {
    for (declared) |definition| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        const existing = store.listAccounts(allocator) catch |err| {
            if (err == error.Canceled) return;
            continue;
        };
        for (existing) |account| {
            if (mem.eql(u8, account.name, definition.name)) break;
        } else {
            var attempt: usize = 0;
            const wait_deadline = (Io.Timeout{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } }).toDeadline(store.io);
            while (attempt < 5) : (attempt += 1) {
                const result = account_setup.initialize(allocator, store, definition.name) catch |err| {
                    if (err == error.Canceled) return;
                    if (err == error.SyncInProgress and attempt + 1 < 5) {
                        store.waitUntilIdle(wait_deadline) catch |wait_err| {
                            if (wait_err == error.Canceled) return;
                            std.log.warn("declarative account initialization waiting for sync timed out for '{s}'", .{definition.name});
                            break;
                        };
                        continue;
                    }
                    if (err == error.SetupLockBusy and attempt + 1 < 5) {
                        Io.sleep(store.io, .fromSeconds(2), .awake) catch return;
                        continue;
                    }
                    std.log.warn("declarative account initialization failed for '{s}': {s}", .{ definition.name, @errorName(err) });
                    break;
                };
                if (!result.ready) std.log.warn("declarative account initialization incomplete for '{s}'; retry in Account Setup", .{definition.name});
                hub.notify(store.io);
                break;
            }
        }
    }
}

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
                    error.ConnectionResetByPeer, error.SocketUnconnected, error.ConnectionTimedOut, error.Canceled => return,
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
            // retaining the write deadline for stalled clients.
            _ = active_conns.fetchSub(1, .monotonic);
            released_conn = true;
            serveSse(io, stream.socket.handle, &stream_writer.interface, event_hub, active_sse);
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
            if (err == error.Canceled) return;
            std.log.err("dispatch error: {s}", .{@errorName(err)});
            break :blk Response{
                .status = .internal_server_error,
                .body = "{\"error\":\"internal_server_error\"}",
            };
        };

        const response_headers = [_]http.Header{
            .{ .name = "content-type", .value = resp.content_type },
            .{ .name = "x-content-type-options", .value = "nosniff" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "content-security-policy", .value = "default-src 'none'; sandbox" },
        };
        req.respond(resp.body, .{
            .status = resp.status,
            .keep_alive = keep_alive,
            .extra_headers = if (mem.startsWith(u8, resp.content_type, "image/")) &response_headers else response_headers[0..3],
        }) catch return;

        if (!keep_alive) return;
    }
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
            .fetch_image = fetchImage,
            .setup_account = setupAccount,
            .update_password = updatePassword,
            .check_account = checkAccount,
        };
    }

    fn checkAccount(_: *anyopaque, _: Allocator, account: []const u8) !account_setup.CheckResult {
        if (!mem.eql(u8, account, "gmail")) return error.AccountNotFound;
        return .{ .account = "gmail", .verified = true };
    }

    fn updatePassword(_: *anyopaque, _: Allocator, account: []const u8, req: account_setup.PasswordRequest) !account_setup.PasswordResult {
        if (!mem.eql(u8, account, "gmail")) return error.PasswordUpdateUnsupported;
        if (req.password.len == 0) return error.InvalidAppPassword;
        return .{ .account = "gmail", .saved = true, .verified = true, .store = "keychain" };
    }

    fn setupAccount(_: *anyopaque, _: Allocator, req: account_setup.Request) !account_setup.Result {
        if (req.provider != .icloud or !mem.eql(u8, req.email, "login@icloud.com") or
            !mem.eql(u8, req.from_email orelse "", "alias@example.com")) return error.InvalidEmail;
        return .{ .account = "icloud", .ready = true, .first_account = true };
    }

    fn fetchImage(_: *anyopaque, _: Allocator, url: []const u8) !remote_image.Image {
        if (!mem.eql(u8, url, "http://example.com/image.png")) return error.BlockedImageAddress;
        return .{ .bytes = "\x89PNG\r\n\x1a\n", .content_type = "image/png" };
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
    try std.testing.expect((try parseRoute(arena, "/oauth/start", .POST)) == .oauth_start);
    const callback = try parseRoute(arena, "/oauth/callback?state=fixture&code=a%2Fb%2Bc", .GET);
    try std.testing.expectEqualStrings("fixture", callback.oauth_callback.state);
    try std.testing.expectEqualStrings("a/b+c", callback.oauth_callback.code.?);
    try std.testing.expect(validOAuthRedirect("http://127.0.0.1:3579/oauth/callback", 3579, ""));
    try std.testing.expect(!validOAuthRedirect("http://other.example.com/oauth/callback", 3579, "other.example.com"));
    try std.testing.expect(validOAuthRedirect("https://mail.example.com/oauth/callback", 3579, "mail.example.com"));
    try std.testing.expect(!validOAuthRedirect("https://unknown.example.com/oauth/callback", 3579, "mail.example.com"));
    const pim_list = try parseRoute(arena, "/pim/contacts?collection=icloud%2Fcards&q=A%20B&limit=10&offset=5", .GET);
    try std.testing.expectEqual(pim.Kind.contacts, pim_list.pim_list.kind);
    try std.testing.expectEqualStrings("icloud/cards", pim_list.pim_list.collection.?);
    try std.testing.expectEqualStrings("A B", pim_list.pim_list.query.?);
    try std.testing.expectEqual(@as(usize, 5), pim_list.pim_list.offset);
    const pim_detail = try parseRoute(arena, "/pim/calendar/42", .GET);
    try std.testing.expectEqual(@as(u64, 42), pim_detail.pim_detail.id);
    try std.testing.expect((try parseRoute(arena, "/pim/calendar?limit=201", .GET)) == .bad_request);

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
    try std.testing.expectEqual(http.Status.unauthorized, (try dispatch(arena, .POST, "/oauth/start", "{}", .{}, "secret", b)).status);
    try std.testing.expectEqual(http.Status.unauthorized, (try dispatch(arena, .GET, "/oauth/status?state=fixture", "", .{}, "secret", b)).status);
    try std.testing.expectEqual(http.Status.service_unavailable, (try dispatch(arena, .GET, "/oauth/callback?state=fixture&code=fixture", "", .{}, "secret", b)).status);
    try std.testing.expectEqual(http.Status.unauthorized, (try dispatch(arena, .GET, "/pim/contacts", "", .{}, "secret", b)).status);
    try std.testing.expectEqual(http.Status.method_not_allowed, (try dispatch(arena, .GET, "/pim/sync", "", auth, "secret", b)).status);
    try std.testing.expectEqual(http.Status.forbidden, (try dispatch(arena, .POST, "/pim/sync", "{\"account\":\"icloud\"}", .{
        .authorization = "Bearer secret",
        .content_type = "application/json",
        .origin = "https://evil.example",
        .host = "mail.example.com",
    }, "secret", b)).status);

    const image_body = "{\"url\":\"http://example.com/image.png\"}";
    const blocked_image = try dispatch(arena, .POST, "/image-proxy", image_body, .{}, "secret", b);
    try std.testing.expectEqual(http.Status.unauthorized, blocked_image.status);
    const image_get = try dispatch(arena, .GET, "/image-proxy", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.method_not_allowed, image_get.status);
    const image_csrf = try dispatch(arena, .POST, "/image-proxy", image_body, .{
        .authorization = "Bearer secret",
        .content_type = "application/json",
        .origin = "https://evil.example",
        .host = "mail.example.com",
    }, "secret", b);
    try std.testing.expectEqual(http.Status.forbidden, image_csrf.status);
    const image = try dispatch(arena, .POST, "/image-proxy", image_body, auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, image.status);
    try std.testing.expectEqualStrings("image/png", image.content_type);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", image.body);

    const setup_body = "{\"provider\":\"icloud\",\"email\":\"login@icloud.com\",\"app_password\":\"test-secret\",\"from_email\":\"alias@example.com\"}";
    const setup_unauth = try dispatch(arena, .POST, "/setup", setup_body, .{}, "secret", b);
    try std.testing.expectEqual(http.Status.unauthorized, setup_unauth.status);
    const setup_bad = try dispatch(arena, .POST, "/setup", "{}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.bad_request, setup_bad.status);
    const setup = try dispatch(arena, .POST, "/setup", setup_body, auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, setup.status);
    try std.testing.expect(mem.find(u8, setup.body, "\"ready\":true") != null);
    try std.testing.expect(mem.find(u8, setup.body, "test-secret") == null);

    const pw_unauth = try dispatch(arena, .POST, "/accounts/gmail/password", "{\"password\":\"new-app-pw\"}", .{}, "secret", b);
    try std.testing.expectEqual(http.Status.unauthorized, pw_unauth.status);
    const pw_ct = try dispatch(arena, .POST, "/accounts/gmail/password", "{\"password\":\"new-app-pw\"}", .{
        .authorization = "Bearer secret",
        .content_type = "text/plain",
    }, "secret", b);
    try std.testing.expectEqual(http.Status.unsupported_media_type, pw_ct.status);
    const pw_bad = try dispatch(arena, .POST, "/accounts/gmail/password", "{}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.bad_request, pw_bad.status);
    const pw_unsupported = try dispatch(arena, .POST, "/accounts/icloud/password", "{\"password\":\"new-app-pw\"}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.unprocessable_entity, pw_unsupported.status);
    const pw_ok = try dispatch(arena, .POST, "/accounts/gmail/password", "{\"password\":\"new-app-pw\"}", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, pw_ok.status);
    try std.testing.expect(mem.find(u8, pw_ok.body, "\"saved\":true") != null);
    try std.testing.expect(mem.find(u8, pw_ok.body, "\"verified\":true") != null);
    try std.testing.expect(mem.find(u8, pw_ok.body, "new-app-pw") == null);

    const check_ok = try dispatch(arena, .POST, "/accounts/gmail/check", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.ok, check_ok.status);
    try std.testing.expect(mem.find(u8, check_ok.body, "\"verified\":true") != null);
    const check_missing = try dispatch(arena, .POST, "/accounts/unknown/check", "", auth, "secret", b);
    try std.testing.expectEqual(http.Status.not_found, check_missing.status);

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
        var th = try Io.concurrent(io, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });
        defer th.cancel(io);

        var wbuf: [512]u8 = undefined;
        var cw = client.writer(io, &wbuf);
        try cw.interface.writeAll("HEAD /events?token=secret HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        try cw.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var cr = client.reader(io, &rbuf);
        const resp_bytes = try cr.interface.allocRemaining(std.testing.allocator, .limited(16 * 1024));
        defer std.testing.allocator.free(resp_bytes);
        client.close(io);
        th.await(io);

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
        var th = try Io.concurrent(io, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });
        defer th.cancel(io);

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
        th.await(io);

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
        var th = try Io.concurrent(io, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });
        defer th.cancel(io);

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
        th.await(io);

        try std.testing.expect(mem.startsWith(u8, resp_bytes, "HTTP/1.1 413 Payload Too Large\r\n"));
    }

    // Case 4: chunked >1 MiB body returns 413 Payload Too Large via StreamTooLong
    {
        var client = try listener.socket.address.connect(io, .{ .mode = .stream });
        const server_stream = try listener.accept(io);
        _ = active_conns.fetchAdd(1, .monotonic);
        var th = try Io.concurrent(io, serveConnection, .{
            std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
        });
        defer th.cancel(io);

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
        th.await(io);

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
    var th = try Io.concurrent(io, serveConnection, .{
        std.testing.allocator, io, server_stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
    });
    defer th.cancel(io);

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

    // Live change notification wakes the waiting task immediately.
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

    // The pending peer read must complete immediately when the client closes.
    const t0 = Io.Timestamp.now(io, .awake);
    client.close(io);
    th.await(io);
    const elapsed_ms = t0.untilNow(io, .awake).toMilliseconds();

    try std.testing.expectEqual(@as(usize, 0), active_sse.load(.monotonic));
    try std.testing.expect(elapsed_ms < 500);
}

test "serveConnection cancels an idle SSE connection and releases its slot" {
    const io = std.testing.io;
    const listen_addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var mock: MockBackend = .{};
    var active_conns: std.atomic.Value(usize) = .init(1);
    var active_sse: std.atomic.Value(usize) = .init(0);
    var event_hub: watcher.EventHub = .{};
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const stream = try listener.accept(io);
    var task = try Io.concurrent(io, serveConnection, .{
        std.testing.allocator, io, stream, "127.0.0.1", "", "secret", mock.backend(), &active_conns, &active_sse, &event_hub,
    });
    defer task.cancel(io);

    var wbuf: [512]u8 = undefined;
    var writer = client.writer(io, &wbuf);
    try writer.interface.writeAll("GET /events?token=secret HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();

    var rbuf: [1024]u8 = undefined;
    var reader = TimedStreamReader.init(client, io, &rbuf, 2000);
    var received: [1024]u8 = undefined;
    var len: usize = 0;
    while (mem.find(u8, received[0..len], ": connected\n\n") == null) {
        var data = [_][]u8{received[len..]};
        try std.testing.expect(data[0].len > 0);
        len += try reader.interface.readVec(&data);
    }
    try std.testing.expectEqual(@as(usize, 1), active_sse.load(.monotonic));

    const start = Io.Timestamp.now(io, .awake);
    task.cancel(io);
    try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 1000);
    try std.testing.expectEqual(@as(usize, 0), active_sse.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), active_conns.load(.monotonic));
}
