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

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const env = init.environ_map;

    var store_root: ?[]const u8 = env.get("NEVEREST_STORE");
    var listen_host: []const u8 = env.get("HTTP_HOST") orelse "127.0.0.1";
    var listen_port: u16 = if (env.get("HTTP_PORT")) |s|
        try std.fmt.parseInt(u16, s, 10)
    else
        3579;
    var default_account: ?[]const u8 = env.get("DEFAULT_ACCOUNT");
    var api_token: ?[]const u8 = if (env.get("API_TOKEN")) |t|
        if (t.len > 0) t else null
    else
        null;

    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            var buf: [2048]u8 = undefined;
            var w: Io.File.Writer = .init(.stdout(), io, &buf);
            try w.interface.writeAll(usage);
            try w.interface.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--store")) {
            i += 1;
            if (i >= args.len) fatalMissing(arg);
            store_root = args[i];
        } else if (std.mem.eql(u8, arg, "--host")) {
            i += 1;
            if (i >= args.len) fatalMissing(arg);
            listen_host = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) fatalMissing(arg);
            listen_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--default-account")) {
            i += 1;
            if (i >= args.len) fatalMissing(arg);
            default_account = args[i];
        } else if (std.mem.eql(u8, arg, "--token")) {
            i += 1;
            if (i >= args.len) fatalMissing(arg);
            api_token = if (args[i].len > 0) args[i] else null;
        } else {
            std.log.err("unknown argument: {s} (run with --help for usage)", .{arg});
            std.process.exit(1);
        }
    }

    if (api_token == null and !cairn.server.isLoopbackHost(listen_host)) {
        std.log.err("refusing to bind non-loopback host '{s}' without --token / API_TOKEN", .{listen_host});
        std.process.exit(1);
    }

    const home_dir = env.get("HOME") orelse "";
    const resolved_store = store_root orelse blk: {
        if (home_dir.len == 0) {
            std.log.err("HOME is not set; pass --store <path>", .{});
            std.process.exit(1);
        }
        break :blk try std.fmt.allocPrint(arena, "{s}/.local/state/neverest", .{home_dir});
    };

    try cairn.server.run(gpa, io, .{
        .listen_host = listen_host,
        .listen_port = listen_port,
        .store_root = resolved_store,
        .home_dir = home_dir,
        .default_account = default_account,
        .api_token = api_token,
    });
}

fn fatalMissing(flag: []const u8) noreturn {
    std.log.err("missing value after {s}", .{flag});
    std.process.exit(1);
}
