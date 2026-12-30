//! Standalone entry point for the native sync owner.
const std = @import("std");
const neverest = @import("neverest");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;

const usage =
    "Neverest (Cairn native)\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] account list\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] account check\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] init\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] sync --pull-only [--since DATE]\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] sync --pull-only --all-mailboxes [--since DATE]\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] sync --pim-pull-only\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] sync [--since DATE]\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] sync --queue-only\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] sync --declare-only\n" ++
    "  neverest [-c CONFIG] [-a ACCOUNT] [--json] sync --intents-only\n";

const Args = struct {
    paths: std.ArrayList([]const u8) = .empty,
    account: ?[]const u8 = null,
    since: ?[]const u8 = null,
    json: bool = false,
    command: std.ArrayList([]const u8) = .empty,

    fn parse(arena: Allocator, args: []const []const u8) !Args {
        var result: Args = .{};
        var index: usize = 0;
        while (index < args.len) : (index += 1) {
            const arg = args[index];
            if (mem.eql(u8, arg, "-c") or mem.eql(u8, arg, "--config")) {
                index += 1;
                if (index == args.len) return error.MissingArgument;
                try result.paths.append(arena, args[index]);
            } else if (mem.eql(u8, arg, "-a") or mem.eql(u8, arg, "--account")) {
                index += 1;
                if (index == args.len or result.account != null) return error.InvalidAccount;
                result.account = args[index];
            } else if (mem.eql(u8, arg, "--json")) {
                result.json = true;
            } else if (mem.eql(u8, arg, "--since")) {
                index += 1;
                if (index == args.len or result.since != null) return error.InvalidMailScope;
                result.since = args[index];
            } else if (mem.startsWith(u8, arg, "--since=")) {
                if (result.since != null) return error.InvalidMailScope;
                result.since = arg["--since=".len..];
            } else {
                try result.command.append(arena, arg);
            }
        }
        return result;
    }
};

fn scopedConfig(arena: Allocator, args: Args, config: neverest.Config) !neverest.Config {
    const since = args.since orelse return config;
    const command = args.command.items;
    if (command.len == 0 or !mem.eql(u8, command[0], "sync") or (command.len > 1 and !mem.eql(u8, command[1], "--pull-only"))) return error.InvalidMailScope;
    const name = try config.select(arena, args.account);
    const layer = try std.fmt.allocPrint(arena, "[accounts.{s}]\nmail.filter.since = {s}\n", .{
        try std.json.Stringify.valueAlloc(arena, name, .{}),
        try std.json.Stringify.valueAlloc(arena, since, .{}),
    });
    var result = config;
    result.documents = try mem.concat(arena, []const u8, &.{ config.documents, &.{layer} });
    return result;
}

fn dispatch(gpa: Allocator, arena: Allocator, io: Io, writer: *Io.Writer, args: Args, input_config: neverest.Config, graph_options: neverest.graph.Options) !void {
    const config = try scopedConfig(arena, args, input_config);
    const command = args.command.items;
    if (command.len == 2 and mem.eql(u8, command[0], "account") and mem.eql(u8, command[1], "list")) {
        const accounts = try neverest.accountList(arena, config);
        if (args.json) {
            try std.json.Stringify.value(.{ .accounts = accounts }, .{}, writer);
            try writer.writeByte('\n');
        } else {
            for (accounts) |account| try writer.print("{s}\n", .{account.name});
        }
        return;
    }
    if (command.len == 2 and mem.eql(u8, command[0], "account") and mem.eql(u8, command[1], "check")) {
        const name = try config.select(arena, args.account);
        const count = try neverest.checkAccount(gpa, arena, io, config, name, graph_options);
        if (args.json) {
            try std.json.Stringify.value(.{ .account = name, .verified = true, .collections = count }, .{}, writer);
            try writer.writeByte('\n');
        } else try writer.print("Verified {s}, found {d} collections\n", .{ name, count });
        return;
    }
    if (command.len == 1 and mem.eql(u8, command[0], "init")) {
        const name = try config.select(arena, args.account);
        const store = try neverest.Store.fromConfig(config, arena, io, name);
        const identity = try store.initialize(arena);
        if (args.json) {
            try std.json.Stringify.value(.{ .account = name, .store_id = identity.store_id, .incarnation = identity.incarnation }, .{}, writer);
            try writer.writeByte('\n');
        } else {
            try writer.print("Initialized {s} ({s})\n", .{ name, identity.store_id });
        }
        return;
    }
    if (command.len == 2 and mem.eql(u8, command[0], "sync") and mem.eql(u8, command[1], "--pull-only")) {
        const name = try config.select(arena, args.account);
        const report = try neverest.pullMail(gpa, arena, io, config, name, graph_options, true);
        if (args.json) {
            try std.json.Stringify.value(report, .{}, writer);
            try writer.writeByte('\n');
        } else {
            try writer.print("Received {d}, updated {d}\n", .{ report.received, report.updated });
        }
        return;
    }
    if (command.len == 2 and mem.eql(u8, command[0], "sync") and mem.eql(u8, command[1], "--queue-only")) {
        const name = try config.select(arena, args.account);
        const report = try neverest.queue.drainAccount(gpa, arena, io, config, name);
        if (args.json) {
            try std.json.Stringify.value(report, .{}, writer);
            try writer.writeByte('\n');
        } else {
            try writer.print("Applied {d}, parked {d}, skipped {d}\n", .{ report.applied, report.parked, report.skipped });
        }
        return;
    }
    if (command.len == 2 and mem.eql(u8, command[0], "sync") and mem.eql(u8, command[1], "--declare-only")) {
        const name = try config.select(arena, args.account);
        const count = try neverest.declareAccount(gpa, arena, io, config, name, graph_options);
        if (args.json) {
            try std.json.Stringify.value(.{ .account = name, .collections = count }, .{}, writer);
            try writer.writeByte('\n');
        } else try writer.print("Declared {d} collections for {s}\n", .{ count, name });
        return;
    }
    if (command.len == 2 and mem.eql(u8, command[0], "sync") and mem.eql(u8, command[1], "--pim-pull-only")) {
        const name = try config.select(arena, args.account);
        const report = try neverest.pullPim(gpa, arena, io, config, name, graph_options);
        try std.json.Stringify.value(report, .{}, writer);
        try writer.writeByte('\n');
        return;
    }
    if (command.len == 2 and mem.eql(u8, command[0], "sync") and mem.eql(u8, command[1], "--intents-only")) {
        const name = try config.select(arena, args.account);
        const report = try neverest.drainIntents(gpa, arena, io, config, name, graph_options);
        if (args.json) {
            try std.json.Stringify.value(report, .{}, writer);
            try writer.writeByte('\n');
        } else {
            try writer.print("Sent {d}, retryable {d}, parked {d}, unconfirmed {d}\n", .{ report.sent, report.retryable, report.parked, report.unconfirmed });
        }
        return;
    }
    if (command.len == 3 and mem.eql(u8, command[0], "sync") and mem.eql(u8, command[1], "--pull-only") and mem.eql(u8, command[2], "--all-mailboxes")) {
        const name = try config.select(arena, args.account);
        const report = try neverest.pullMail(gpa, arena, io, config, name, graph_options, false);
        if (args.json) {
            try std.json.Stringify.value(report, .{}, writer);
            try writer.writeByte('\n');
        } else {
            try writer.print("Received {d}, updated {d}, removed {d}\n", .{ report.received, report.updated, report.removed });
        }
        return;
    }
    if (command.len == 1 and mem.eql(u8, command[0], "sync")) {
        const name = try config.select(arena, args.account);
        const report = try neverest.sync(gpa, arena, io, config, name, graph_options);
        if (args.json) {
            try std.json.Stringify.value(report, .{}, writer);
            try writer.writeByte('\n');
        } else {
            try writer.print("Sent {d}, applied {d}, received {d}, created {d}, changed flags {d}, removed {d}, pending {d}, submit retryable {d}, parked {d}, unconfirmed {d}\n", .{ report.send.sent, report.queue.applied, report.pull.received, report.push.created, report.push.flags, report.push.removed, report.push.pending, report.send.retryable, report.send.parked, report.send.unconfirmed });
        }
        return;
    }
    return error.UnsupportedCommand;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var buffer: [8192]u8 = undefined;
    var output: Io.File.Writer = .init(.stdout(), io, &buffer);
    const writer = &output.interface;
    const process_args = try init.minimal.args.toSlice(arena);
    for (process_args[1..]) |arg| {
        if (mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h")) {
            try writer.writeAll(usage);
            return writer.flush();
        }
        if (mem.eql(u8, arg, "--version") or mem.eql(u8, arg, "-V")) {
            try writer.writeAll("neverest (Cairn native) 0.1.0\n");
            return writer.flush();
        }
    }
    const args = Args.parse(arena, process_args[1..]) catch |err| {
        std.log.err("{s}", .{@errorName(err)});
        std.process.exit(2);
    };
    if (args.command.items.len == 0) {
        try writer.writeAll(usage);
        return writer.flush();
    }
    const config = try neverest.Config.load(arena, io, args.paths.items, init.environ_map.get("HOME") orelse "", init.environ_map.get("XDG_CONFIG_HOME") orelse "");
    dispatch(init.gpa, arena, io, writer, args, config, .{ .environ = init.environ_map }) catch |err| {
        if (args.json) {
            try std.json.Stringify.value(.{ .code = @errorName(err), .@"error" = @errorName(err) }, .{}, writer);
            try writer.writeByte('\n');
            try writer.flush();
        } else {
            std.log.err("{s}", .{@errorName(err)});
        }
        std.process.exit(1);
    };
    try writer.flush();
}
