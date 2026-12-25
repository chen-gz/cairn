const std = @import("std");
const Io = std.Io;
const cairn = @import("cairn");

const usage =
    \\Cairn - Zig HTTP REST API & Web UI over Neverest pimdir store
    \\
    \\Usage:
    \\  cairn [options]
    \\
    \\Options:
    \\  --store <path>            Neverest pimdir store root (env: NEVEREST_STORE, default: ~/.local/state/neverest)
    \\  --host <addr>             HTTP listen address (env: HTTP_HOST, default: 127.0.0.1)
    \\  --port <port>             HTTP listen port (env: HTTP_PORT, default: 3579)
    \\  --default-account <name>  Default account when ?account= is omitted (env: DEFAULT_ACCOUNT)
    \\  --token <token>           Require "Authorization: Bearer <token>" on API routes (env: API_TOKEN)
    \\  --help, -h                Show this help message
    \\
    \\Security:
    \\  Binding to a non-loopback address without --token / API_TOKEN is refused.
    \\  GET /, GET /index.html, and GET /health are exempt from Bearer auth.
    \\  Mutating routes enforce same-origin checks when Origin is present, and JSON
    \\  POST routes require Content-Type: application/json.
    \\
    \\Endpoints (all /accounts/{name}/... variants are also supported):
    \\  GET    /                                         Embedded single-page Web UI
    \\  GET    /health                                   Health check
    \\  GET    /events                                   SSE stream for live pimdir.db updates (kqueue/inotify)
    \\  GET    /accounts                                 List accounts and counts
    \\  POST   /sync?account=<name>&queue_only=0         Run neverest --json sync [--queue-only]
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
    default_account: ?[]const u8 = null,
    api_token: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
};

const ParsedCli = union(enum) {
    help,
    run: cairn.server.ServerConfig,
};

const CliError = error{
    MissingFlagValue,
    InvalidPort,
    UnknownArgument,
    NonLoopbackWithoutToken,
    MissingHome,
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

fn parseCli(
    arena: std.mem.Allocator,
    args: []const []const u8,
    env: EnvInput,
    err_detail: *[]const u8,
) CliError!ParsedCli {
    var store_root: ?[]const u8 = nonEmpty(env.neverest_store);
    var listen_host: []const u8 = nonEmpty(env.http_host) orelse "127.0.0.1";
    var listen_port: u16 = if (env.http_port) |s| blk: {
        break :blk parsePort(s) catch {
            err_detail.* = s;
            return error.InvalidPort;
        };
    } else 3579;
    var default_account: ?[]const u8 = nonEmpty(env.default_account);
    var api_token: ?[]const u8 = nonEmpty(env.api_token);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .help;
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
        } else {
            err_detail.* = arg;
            return error.UnknownArgument;
        }
    }

    if (api_token == null and !cairn.server.isLoopbackHost(listen_host)) {
        err_detail.* = listen_host;
        return error.NonLoopbackWithoutToken;
    }

    const home_dir = env.home_dir orelse "";
    const xdg_config_home = env.xdg_config_home orelse "";
    const resolved_store = store_root orelse blk: {
        if (home_dir.len == 0) return error.MissingHome;
        break :blk try std.fmt.allocPrint(arena, "{s}/.local/state/neverest", .{home_dir});
    };

    return .{ .run = .{
        .listen_host = listen_host,
        .listen_port = listen_port,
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
    var err_detail: []const u8 = "";
    const parsed = parseCli(arena, args, .{
        .neverest_store = env.get("NEVEREST_STORE"),
        .http_host = env.get("HTTP_HOST"),
        .http_port = env.get("HTTP_PORT"),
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
            std.log.err("refusing to bind non-loopback host '{s}' without --token / API_TOKEN", .{err_detail});
            std.process.exit(1);
        },
        error.MissingHome => {
            std.log.err("HOME is not set; pass --store <path>", .{});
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
        .run => |cfg| {
            try cairn.server.run(gpa, io, cfg);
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
    const parsed = try parseCli(arena, &.{"cairn"}, .{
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
    try std.testing.expectError(error.InvalidPort, parseCli(arena, &.{"cairn"}, .{
        .http_port = "0",
        .home_dir = "/tmp/home",
    }, &detail));
    try std.testing.expectEqualStrings("0", detail);

    try std.testing.expectError(error.InvalidPort, parseCli(arena, &.{ "cairn", "--port", "99999" }, .{
        .home_dir = "/tmp/home",
    }, &detail));
    try std.testing.expectEqualStrings("99999", detail);

    try std.testing.expectError(error.NonLoopbackWithoutToken, parseCli(arena, &.{ "cairn", "--host", "127.evil.com" }, .{
        .home_dir = "/tmp/home",
    }, &detail));

    const ok_v6 = try parseCli(arena, &.{ "cairn", "--host", "[::1]", "--port", "8080", "--store", "/data/store" }, .{}, &detail);
    try std.testing.expect(ok_v6 == .run);
    try std.testing.expectEqualStrings("[::1]", ok_v6.run.listen_host);
    try std.testing.expectEqual(@as(u16, 8080), ok_v6.run.listen_port);
    try std.testing.expectEqualStrings("/data/store", ok_v6.run.store_root);
    try std.testing.expectEqualStrings("", ok_v6.run.xdg_config_home);

    const help_res = try parseCli(arena, &.{ "cairn", "--help" }, .{}, &detail);
    try std.testing.expect(help_res == .help);
}
