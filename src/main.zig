const std = @import("std");
const Io = std.Io;
const cairn = @import("cairn");
const token_storage = @import("api_token.zig");

fn extractExecutable(io: Io, dir: Io.Dir, name: []const u8, data: []const u8) !void {
    const file = try dir.createFile(io, name, .{ .exclusive = true, .permissions = @fromBackingInt(@intCast(0o700)) });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    try file.setPermissions(io, @fromBackingInt(@intCast(0o700)));
}

const usage =
    \\Cairn - Zig HTTP REST API & Web UI over Neverest pimdir store
    \\
    \\Usage:
    \\  cairn [options]
    \\
    \\Options:
    \\  --store <path>            Neverest pimdir store root (env: NEVEREST_STORE, default: ~/.local/state/neverest)
    \\  --host <addr>             HTTP listen address (env: HTTP_HOST, default: 127.0.0.1)
    \\  --allowed-hosts <hosts>    Comma-separated trusted reverse-proxy hosts (env: HTTP_ALLOWED_HOSTS)
    \\  --port <port>             HTTP listen port (env: HTTP_PORT, default: 3579)
    \\  --default-account <name>  Default account when ?account= is omitted (env: DEFAULT_ACCOUNT)
    \\  --token <token>           Override the saved API token (env: API_TOKEN)
    \\  --print-token             Print the effective API token and exit
    \\  --help, -h                Show this help message
    \\
    \\Security:
    \\  By default, reuse or create $XDG_CONFIG_HOME/cairn/api-token
    \\  (default: ~/.config/cairn/api-token), shared with the macOS App.
    \\  --token "" disables auth for loopback listeners without reverse-proxy hosts.
    \\  Non-loopback listeners and explicit reverse-proxy hosts require a token.
    \\  GET /, GET /index.html, and GET /health are exempt from Bearer auth.
    \\  Mutating routes enforce same-origin checks when Origin is present, and JSON
    \\  POST routes require Content-Type: application/json.
    \\
    \\Endpoints (all /accounts/{name}/... variants are also supported):
    \\  GET    /                                         Embedded single-page Web UI
    \\  GET    /health                                   Health check
    \\  GET    /events                                   SSE stream for live pimdir.db updates (kqueue/inotify)
    \\  GET    /accounts                                 List accounts and counts
    \\  POST   /sync?account=<name>&queue_only=0         Run sync (queue_only=1 or intents_only=1 optional)
    \\  GET    /mailboxes?account=<name>                 List mailboxes and counts
    \\  GET    /emails?account=<name>&mailbox=INBOX&limit=20&offset=0&q=<query>&scope=mailbox|account|all|inboxes
    \\  GET    /emails/{id}?account=<name>&mailbox=<mb>  Read full parsed email (?mailbox= required if id spans labels)
    \\  POST   /accounts/{name}/emails/{id}/flags        Stage flag updates (JSON: {mailbox, add, remove})
    \\  POST   /accounts/{name}/emails/{id}/move         Stage move (JSON: {from, to})
    \\  DELETE /accounts/{name}/emails/{id}?mailbox=<mb> Stage delete (trash-first; ?mailbox= required)
    \\  POST   /accounts/{name}/send                     Queue outbound email (JSON: {to, cc, subject, body, in_reply_to, references})
    \\  POST   /accounts/{name}/drafts                   Stage draft in Drafts mailbox (JSON: {to, cc, subject, body, in_reply_to, references})
    \\  GET    /accounts/{name}/queue                    List queued/parked/refused actions with diffs
    \\  GET    /accounts/{name}/queue/{row}              Inspect parsed email body of a queued send/draft
    \\  DELETE /accounts/{name}/queue/{row}              Cancel a queued/parked action
    \\
;

const EnvInput = struct {
    neverest_store: ?[]const u8 = null,
    http_host: ?[]const u8 = null,
    http_port: ?[]const u8 = null,
    http_allowed_hosts: ?[]const u8 = null,
    default_account: ?[]const u8 = null,
    api_token: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
};

const ParsedCli = union(enum) {
    help,
    print_token: []const u8,
    run: cairn.server.ServerConfig,
};

const CliError = error{
    MissingFlagValue,
    InvalidPort,
    UnknownArgument,
    NonLoopbackWithoutToken,
    InvalidAllowedHosts,
    AllowedHostsWithoutToken,
    MissingHome,
    TokenStorageFailed,
    TokenDisabled,
    OutOfMemory,
};

fn parsePort(raw: []const u8) error{InvalidPort}!u16 {
    if (raw.len == 0) return error.InvalidPort;
    const port = std.fmt.parseInt(u16, raw, 10) catch return error.InvalidPort;
    if (port == 0) return error.InvalidPort;
    return port;
}

fn nonEmpty(opt: ?[]const u8) ?[]const u8 {
    const s = opt orelse return null;
    return if (s.len > 0) s else null;
}

fn resolveApiToken(
    arena: std.mem.Allocator,
    io: Io,
    env: EnvInput,
    api_token: ?[]const u8,
    token_explicit: bool,
    err_detail: *[]const u8,
) CliError!?[]const u8 {
    if (api_token != null or token_explicit) return api_token;
    return token_storage.loadOrCreate(arena, io, env.home_dir orelse "", env.xdg_config_home orelse "") catch |err| {
        err_detail.* = @errorName(err);
        return error.TokenStorageFailed;
    };
}

fn parseCli(
    arena: std.mem.Allocator,
    io: Io,
    args: []const []const u8,
    env: EnvInput,
    err_detail: *[]const u8,
) CliError!ParsedCli {
    var store_root: ?[]const u8 = nonEmpty(env.neverest_store);
    var listen_host: []const u8 = nonEmpty(env.http_host) orelse "127.0.0.1";
    const env_port = if (env.http_port) |s| parsePort(s) else @as(u16, 3579);
    var listen_port: u16 = env_port catch 3579;
    var allowed_hosts: []const u8 = nonEmpty(env.http_allowed_hosts) orelse "";
    var default_account: ?[]const u8 = nonEmpty(env.default_account);
    var api_token: ?[]const u8 = nonEmpty(env.api_token);
    var token_explicit = false;
    var print_token = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--print-token")) {
            print_token = true;
        } else if (std.mem.eql(u8, arg, "--store")) {
            i += 1;
            if (i >= args.len) {
                err_detail.* = arg;
                return error.MissingFlagValue;
            }
            store_root = if (args[i].len > 0) args[i] else null;
        } else if (std.mem.eql(u8, arg, "--host")) {
            i += 1;
            if (i >= args.len) {
                err_detail.* = arg;
                return error.MissingFlagValue;
            }
            listen_host = args[i];
        } else if (std.mem.eql(u8, arg, "--allowed-hosts")) {
            i += 1;
            if (i >= args.len) {
                err_detail.* = arg;
                return error.MissingFlagValue;
            }
            allowed_hosts = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) {
                err_detail.* = arg;
                return error.MissingFlagValue;
            }
            listen_port = parsePort(args[i]) catch {
                err_detail.* = args[i];
                return error.InvalidPort;
            };
        } else if (std.mem.eql(u8, arg, "--default-account")) {
            i += 1;
            if (i >= args.len) {
                err_detail.* = arg;
                return error.MissingFlagValue;
            }
            default_account = if (args[i].len > 0) args[i] else null;
        } else if (std.mem.eql(u8, arg, "--token")) {
            i += 1;
            if (i >= args.len) {
                err_detail.* = arg;
                return error.MissingFlagValue;
            }
            api_token = if (args[i].len > 0) args[i] else null;
            token_explicit = true;
        } else {
            err_detail.* = arg;
            return error.UnknownArgument;
        }
    }

    if (print_token) {
        const token = try resolveApiToken(arena, io, env, api_token, token_explicit, err_detail);
        return .{ .print_token = token orelse return error.TokenDisabled };
    }
    _ = env_port catch {
        err_detail.* = env.http_port.?;
        return error.InvalidPort;
    };
    if (!cairn.server.validateAllowedHosts(allowed_hosts)) {
        err_detail.* = allowed_hosts;
        return error.InvalidAllowedHosts;
    }
    const home_dir = env.home_dir orelse "";
    const xdg_config_home = env.xdg_config_home orelse "";
    const resolved_store = store_root orelse blk: {
        if (home_dir.len == 0) return error.MissingHome;
        break :blk try std.fmt.allocPrint(arena, "{s}/.local/state/neverest", .{home_dir});
    };

    api_token = try resolveApiToken(arena, io, env, api_token, token_explicit, err_detail);
    if (api_token == null and allowed_hosts.len > 0) return error.AllowedHostsWithoutToken;
    if (api_token == null and !cairn.server.isLoopbackHost(listen_host)) {
        err_detail.* = listen_host;
        return error.NonLoopbackWithoutToken;
    }

    return .{ .run = .{
        .listen_host = listen_host,
        .listen_port = listen_port,
        .allowed_hosts = allowed_hosts,
        .store_root = resolved_store,
        .home_dir = home_dir,
        .xdg_config_home = xdg_config_home,
        .default_account = default_account,
        .api_token = api_token,
    } };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const env = init.environ_map;

    const args = try init.minimal.args.toSlice(arena);
    // Neverest and Carillon invoke this local helper for a fresh OAuth access
    // token. It never starts a web server or extracts the embedded programs.
    if (args.len > 1 and std.mem.eql(u8, args[1], "--oauth-token")) {
        if (args.len != 4) {
            std.log.err("usage: cairn --oauth-token <gmail|outlook> <email>", .{});
            std.process.exit(1);
        }
        const provider = std.meta.stringToEnum(cairn.cairn_config.Provider, args[2]) orelse {
            std.log.err("unsupported OAuth provider", .{});
            std.process.exit(1);
        };
        const root = try cairn.cairn_config.directory(arena, env.get("HOME") orelse "", env.get("XDG_CONFIG_HOME") orelse "");
        const token = cairn.oauth.accessToken(arena, io, root, provider, args[3]) catch |err| {
            std.log.err("OAuth credentials unavailable: {s}; authorize the account in Cairn", .{@errorName(err)});
            std.process.exit(1);
        };
        var buf: [4096]u8 = undefined;
        var output: Io.File.Writer = .init(.stdout(), io, &buf);
        try output.interface.writeAll(token);
        try output.interface.writeByte('\n');
        try output.interface.flush();
        return;
    }
    var err_detail: []const u8 = "";
    const parsed = parseCli(arena, io, args, .{
        .neverest_store = env.get("NEVEREST_STORE"),
        .http_host = env.get("HTTP_HOST"),
        .http_port = env.get("HTTP_PORT"),
        .http_allowed_hosts = env.get("HTTP_ALLOWED_HOSTS"),
        .default_account = env.get("DEFAULT_ACCOUNT"),
        .api_token = env.get("API_TOKEN"),
        .home_dir = env.get("HOME"),
        .xdg_config_home = env.get("XDG_CONFIG_HOME"),
    }, &err_detail) catch |err| switch (err) {
        error.MissingFlagValue => {
            std.log.err("missing value after {s}", .{err_detail});
            std.process.exit(1);
        },
        error.InvalidPort => {
            std.log.err("invalid port '{s}': expected integer 1..65535", .{err_detail});
            std.process.exit(1);
        },
        error.UnknownArgument => {
            std.log.err("unknown argument: {s} (run with --help for usage)", .{err_detail});
            std.process.exit(1);
        },
        error.NonLoopbackWithoutToken => {
            std.log.err("refusing to bind non-loopback host '{s}' without an API token", .{err_detail});
            std.process.exit(1);
        },
        error.InvalidAllowedHosts => {
            std.log.err("invalid allowed hosts: use comma-separated hostnames or hostname:port authorities", .{});
            std.process.exit(1);
        },
        error.AllowedHostsWithoutToken => {
            std.log.err("configured reverse-proxy hosts require an API token", .{});
            std.process.exit(1);
        },
        error.MissingHome => {
            std.log.err("HOME is not set; pass --store <path>", .{});
            std.process.exit(1);
        },
        error.TokenStorageFailed => {
            std.log.err("could not load or create the Cairn API token file ({s}); check XDG_CONFIG_HOME or HOME and token file permissions", .{err_detail});
            std.process.exit(1);
        },
        error.TokenDisabled => {
            std.log.err("API token authentication is disabled", .{});
            std.process.exit(1);
        },
        error.OutOfMemory => return error.OutOfMemory,
    };

    switch (parsed) {
        .help => {
            var buf: [2048]u8 = undefined;
            var w: Io.File.Writer = .init(.stdout(), io, &buf);
            try w.interface.writeAll(usage);
            try w.interface.flush();
            return;
        },
        .print_token => |token| {
            var buf: [256]u8 = undefined;
            var w: Io.File.Writer = .init(.stdout(), io, &buf);
            try w.interface.writeAll(token);
            try w.interface.writeByte('\n');
            try w.interface.flush();
            return;
        },
        .run => |cfg| {
            const temp_root = if (env.get("TMPDIR")) |path|
                if (std.fs.path.isAbsolute(path)) path else "/tmp"
            else
                "/tmp";
            var random: [16]u8 = undefined;
            try io.randomSecure(&random);
            const directory = try std.fmt.allocPrint(arena, "{s}/cairn-tools-{s}", .{
                temp_root, std.fmt.bytesToHex(random, .lower),
            });
            try Io.Dir.createDirAbsolute(io, directory, @fromBackingInt(@intCast(0o700)));
            defer Io.Dir.cwd().deleteTree(io, directory) catch {};
            var dir = try Io.Dir.openDirAbsolute(io, directory, .{});
            defer dir.close(io);
            try extractExecutable(io, dir, "neverest", @embedFile("embedded_neverest"));
            try extractExecutable(io, dir, "himalaya", @embedFile("embedded_himalaya"));
            try extractExecutable(io, dir, "carillon", @embedFile("embedded_carillon"));
            var embedded_cfg = cfg;
            embedded_cfg.neverest_bin = try std.fs.path.join(arena, &.{ directory, "neverest" });
            embedded_cfg.himalaya_bin = try std.fs.path.join(arena, &.{ directory, "himalaya" });
            embedded_cfg.carillon_bin = try std.fs.path.join(arena, &.{ directory, "carillon" });
            try cairn.server.run(gpa, io, embedded_cfg);
        },
    }
}

test "parsePort validates port range 1..65535" {
    try std.testing.expectEqual(@as(u16, 3579), try parsePort("3579"));
    try std.testing.expectEqual(@as(u16, 1), try parsePort("1"));
    try std.testing.expectEqual(@as(u16, 65535), try parsePort("65535"));

    try std.testing.expectError(error.InvalidPort, parsePort("0"));
    try std.testing.expectError(error.InvalidPort, parsePort("65536"));
    try std.testing.expectError(error.InvalidPort, parsePort("-1"));
    try std.testing.expectError(error.InvalidPort, parsePort("abc"));
    try std.testing.expectError(error.InvalidPort, parsePort(""));
}

test "parseCli treats empty NEVEREST_STORE as fallback and passes XDG_CONFIG_HOME" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var detail: []const u8 = "";
    const parsed = try parseCli(arena, std.testing.io, &.{ "cairn", "--token", "" }, .{
        .neverest_store = "",
        .home_dir = "/tmp/home",
        .xdg_config_home = "/tmp/xdg",
        .api_token = "",
    }, &detail);

    try std.testing.expect(parsed == .run);
    try std.testing.expectEqualStrings("/tmp/home/.local/state/neverest", parsed.run.store_root);
    try std.testing.expectEqualStrings("/tmp/xdg", parsed.run.xdg_config_home);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.run.api_token);
    try std.testing.expectEqual(@as(u16, 3579), parsed.run.listen_port);
}

test "parseCli validates --port, HTTP_PORT, flags, and loopback guard" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var detail: []const u8 = "";
    try std.testing.expectError(error.InvalidPort, parseCli(arena, std.testing.io, &.{"cairn"}, .{
        .http_port = "0",
        .home_dir = "/tmp/home",
    }, &detail));
    try std.testing.expectEqualStrings("0", detail);

    try std.testing.expectError(error.InvalidPort, parseCli(arena, std.testing.io, &.{ "cairn", "--port", "99999" }, .{
        .home_dir = "/tmp/home",
    }, &detail));
    try std.testing.expectEqualStrings("99999", detail);

    try std.testing.expectError(error.NonLoopbackWithoutToken, parseCli(arena, std.testing.io, &.{ "cairn", "--host", "127.evil.com", "--token", "" }, .{
        .home_dir = "/tmp/home",
    }, &detail));

    const ok_v6 = try parseCli(arena, std.testing.io, &.{ "cairn", "--host", "[::1]", "--port", "8080", "--store", "/data/store", "--token", "" }, .{}, &detail);
    try std.testing.expect(ok_v6 == .run);
    try std.testing.expectEqualStrings("[::1]", ok_v6.run.listen_host);
    try std.testing.expectEqual(@as(u16, 8080), ok_v6.run.listen_port);
    try std.testing.expectEqualStrings("/data/store", ok_v6.run.store_root);
    try std.testing.expectEqualStrings("", ok_v6.run.xdg_config_home);

    const help_res = try parseCli(arena, std.testing.io, &.{ "cairn", "--help" }, .{}, &detail);
    try std.testing.expect(help_res == .help);
}

test "reverse proxy hosts require a token and accept explicit configuration" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var detail: []const u8 = "";
    try std.testing.expectError(error.AllowedHostsWithoutToken, parseCli(arena, std.testing.io, &.{ "cairn", "--token", "" }, .{ .home_dir = "/tmp/home", .http_allowed_hosts = "mail.example.com" }, &detail));
    try std.testing.expectError(error.InvalidAllowedHosts, parseCli(arena, std.testing.io, &.{ "cairn", "--allowed-hosts", "https://mail.example.com" }, .{ .home_dir = "/tmp/home", .api_token = "test-token" }, &detail));
    const parsed = try parseCli(arena, std.testing.io, &.{ "cairn", "--allowed-hosts", "mail.example.com" }, .{ .home_dir = "/tmp/home", .api_token = "test-token", .http_allowed_hosts = "other.example.com" }, &detail);
    try std.testing.expectEqualStrings("mail.example.com", parsed.run.allowed_hosts);
}

test "parseCli shares the saved macOS App token and supports explicit overrides" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const xdg = try std.fs.path.join(arena, &.{ home, "custom-config" });
    const saved = "01234567-89AB-CDEF-0123-456789ABCDEF01234567-89AB-CDEF-0123-456789ABCDEF";
    try tmp.dir.createDirPath(io, "custom-config/cairn");
    try tmp.dir.writeFile(io, .{ .sub_path = "custom-config/cairn/api-token", .data = saved ++ "\n" });

    var detail: []const u8 = "";
    var env: EnvInput = .{ .home_dir = home, .xdg_config_home = xdg, .api_token = "" };
    const parsed = try parseCli(arena, io, &.{ "cairn", "--allowed-hosts", "mail.example.com" }, env, &detail);
    try std.testing.expectEqualStrings(saved, parsed.run.api_token.?);
    const file_stat = try tmp.dir.statFile(io, "custom-config/cairn/api-token", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), file_stat.permissions.toMode() & 0o777);

    const printed = try parseCli(arena, io, &.{ "cairn", "--print-token" }, .{
        .xdg_config_home = xdg,
        .http_port = "invalid",
        .http_allowed_hosts = "https://invalid.example.com",
    }, &detail);
    try std.testing.expectEqualStrings(saved, printed.print_token);

    env.api_token = "environment-token";
    const from_env = try parseCli(arena, io, &.{"cairn"}, env, &detail);
    try std.testing.expectEqualStrings("environment-token", from_env.run.api_token.?);
    const from_arg = try parseCli(arena, io, &.{ "cairn", "--token", "explicit-token" }, env, &detail);
    try std.testing.expectEqualStrings("explicit-token", from_arg.run.api_token.?);
    const print_env = try parseCli(arena, io, &.{ "cairn", "--print-token" }, env, &detail);
    try std.testing.expectEqualStrings("environment-token", print_env.print_token);
    const print_arg = try parseCli(arena, io, &.{ "cairn", "--print-token", "--token", "explicit-token" }, env, &detail);
    try std.testing.expectEqualStrings("explicit-token", print_arg.print_token);
    try std.testing.expectError(error.TokenDisabled, parseCli(arena, io, &.{ "cairn", "--print-token", "--token", "" }, env, &detail));
    const disabled = try parseCli(arena, io, &.{ "cairn", "--token", "" }, env, &detail);
    try std.testing.expectEqual(@as(?[]const u8, null), disabled.run.api_token);
    const unchanged = try tmp.dir.readFileAlloc(io, "custom-config/cairn/api-token", arena, .limited(256));
    try std.testing.expectEqualStrings(saved ++ "\n", unchanged);
}

test "parseCli creates and reuses a private token in the default XDG location" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var detail: []const u8 = "";
    const first = try parseCli(arena, io, &.{ "cairn", "--print-token" }, .{ .home_dir = home, .xdg_config_home = "relative" }, &detail);
    const second = try parseCli(arena, io, &.{"cairn"}, .{ .home_dir = home }, &detail);
    const token = first.print_token;
    try std.testing.expectEqual(@as(usize, 64), token.len);
    try std.testing.expectEqualStrings(token, second.run.api_token.?);
    const contents = try tmp.dir.readFileAlloc(io, ".config/cairn/api-token", arena, .limited(256));
    try std.testing.expectEqualStrings(token, contents);
    const dir_stat = try tmp.dir.statFile(io, ".config/cairn", .{});
    const file_stat = try tmp.dir.statFile(io, ".config/cairn/api-token", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), dir_stat.permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), file_stat.permissions.toMode() & 0o777);
}

test "parseCli refuses corrupt or symlinked saved tokens" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const env: EnvInput = .{ .home_dir = home };
    var detail: []const u8 = "";
    try tmp.dir.createDirPath(io, ".config/cairn");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/cairn/api-token", .data = "invalid" });
    try std.testing.expectError(error.TokenStorageFailed, parseCli(arena, io, &.{"cairn"}, env, &detail));
    try std.testing.expectEqualStrings("InvalidToken", detail);
    try std.testing.expectError(error.TokenStorageFailed, parseCli(arena, io, &.{ "cairn", "--print-token" }, env, &detail));
    const contents = try tmp.dir.readFileAlloc(io, ".config/cairn/api-token", arena, .limited(256));
    try std.testing.expectEqualStrings("invalid", contents);
    try tmp.dir.deleteFile(io, ".config/cairn/api-token");
    try tmp.dir.symLink(io, "missing", ".config/cairn/api-token", .{});
    try std.testing.expectError(error.TokenStorageFailed, parseCli(arena, io, &.{"cairn"}, env, &detail));
}
