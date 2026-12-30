const std = @import("std");
const himalaya = @import("himalaya");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;

const usage =
    \\Himalaya — native Cairn pimdir mail frontend
    \\
    \\Usage: himalaya [--json] [-c config.toml] [-a account] [-b pimdir] <command>
    \\
    \\  account list | check
    \\  [pimdir] mailbox list
    \\  [pimdir] envelope list [-m mailbox] [-s page-size] [-p page]
    \\  [pimdir] message read [-m mailbox] ID
    \\  [pimdir] message add -m mailbox [-f flag]... [raw-message]
    \\  [pimdir] message send [--save mailbox | --no-save] [raw-message]
    \\  [pimdir] message move | copy -f source -t destination ID...
    \\  [pimdir] message delete [-m mailbox] ID...
    \\  [pimdir] flag add | remove | set [-m mailbox] -f flag... ID...
    \\  pimdir queue list [-m mailbox]
    \\  pimdir queue show HANDLE
    \\  pimdir queue cancel -y HANDLE
    \\
    \\Message add and send read RFC 5322 data from stdin when no argument is given.
    \\Neverest applies queued actions and performs remote synchronization.
    \\
;

const Global = struct {
    json: bool = false,
    account: ?[]const u8 = null,
    paths: std.ArrayList([]const u8) = .empty,
    args: std.ArrayList([]const u8) = .empty,
};

fn eq(value: []const u8, expected: []const u8) bool {
    return mem.eql(u8, value, expected);
}
fn take(args: []const []const u8, index: *usize) ![]const u8 {
    index.* += 1;
    if (index.* >= args.len) return error.MissingArgument;
    return args[index.*];
}

fn parseGlobals(arena: Allocator, args: []const []const u8) !Global {
    var result: Global = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (eq(arg, "--json")) result.json = true else if (eq(arg, "-a") or eq(arg, "--account")) result.account = try take(args, &index) else if (eq(arg, "-c") or eq(arg, "--config")) try result.paths.append(arena, try take(args, &index)) else if (eq(arg, "-b") or eq(arg, "--backend")) {
            if (!eq(try take(args, &index), "pimdir")) return error.UnsupportedBackend;
        } else if (eq(arg, "--log-level") or eq(arg, "--log")) {
            _ = try take(args, &index);
        } else try result.args.append(arena, arg);
    }
    return result;
}

const OutputFlag = struct { raw: []const u8, iana: ?[]const u8 };

fn outputFlags(arena: Allocator, flags: []const []const u8) ![]OutputFlag {
    const result = try arena.alloc(OutputFlag, flags.len);
    const raw_names = [_][]const u8{ "\\Seen", "\\Answered", "\\Flagged", "\\Draft", "\\Deleted", "$Important", "$Junk" };
    const iana_names = [_][]const u8{ "seen", "answered", "flagged", "draft", "deleted", "important", "junk" };
    for (flags, result) |raw, *flag| {
        flag.* = .{ .raw = raw, .iana = null };
        for (raw_names, iana_names) |name, iana| if (mem.eql(u8, raw, name)) {
            flag.iana = iana;
            break;
        };
    }
    return result;
}

fn printValue(writer: *Io.Writer, json: bool, value: anytype) !void {
    try std.json.Stringify.value(value, .{ .whitespace = if (json) .minified else .indent_2 }, writer);
    try writer.writeByte('\n');
}

const Options = struct {
    mailbox: []const u8 = "inbox",
    mailbox_set: bool = false,
    from: ?[]const u8 = null,
    to: ?[]const u8 = null,
    save: ?[]const u8 = null,
    no_save: bool = false,
    yes: bool = false,
    limit: usize = 50,
    page: usize = 1,
    flags: std.ArrayList([]const u8) = .empty,
    positional: std.ArrayList([]const u8) = .empty,
};

fn parseOptions(arena: Allocator, args: []const []const u8, refile: bool) !Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (eq(arg, "-m") or eq(arg, "--mailbox")) {
            options.mailbox = try take(args, &index);
            options.mailbox_set = true;
        } else if (eq(arg, "-f") or eq(arg, "--flag") or eq(arg, "--from")) {
            const value = try take(args, &index);
            if (refile) options.from = value else try options.flags.append(arena, value);
        } else if (eq(arg, "-t") or eq(arg, "--to")) options.to = try take(args, &index) else if (eq(arg, "--save")) options.save = try take(args, &index) else if (eq(arg, "--no-save")) options.no_save = true else if (eq(arg, "-y") or eq(arg, "--yes")) options.yes = true else if (eq(arg, "-s") or eq(arg, "--page-size")) options.limit = try std.fmt.parseInt(usize, try take(args, &index), 10) else if (eq(arg, "-p") or eq(arg, "--page")) options.page = try std.fmt.parseInt(usize, try take(args, &index), 10) else if (eq(arg, "--")) {
            try options.positional.appendSlice(arena, args[index + 1 ..]);
            break;
        } else if (mem.startsWith(u8, arg, "-") and !eq(arg, "-")) return error.UnknownOption else try options.positional.append(arena, arg);
    }
    if (options.no_save and options.save != null) return error.ConflictingOptions;
    if (options.page == 0 or options.limit == 0) return error.InvalidPagination;
    return options;
}

fn ids(arena: Allocator, options: Options) ![]i64 {
    if (options.positional.items.len == 0) return error.MissingMessageId;
    const result = try arena.alloc(i64, options.positional.items.len);
    for (options.positional.items, result) |arg, *id| id.* = try himalaya.store.parseId(arg);
    return result;
}

fn rawMessage(arena: Allocator, io: Io, options: Options) ![]const u8 {
    if (options.positional.items.len > 1) return error.UnexpectedArgument;
    if (options.positional.items.len == 1 and !eq(options.positional.items[0], "-")) return options.positional.items[0];
    var buffer: [8192]u8 = undefined;
    var reader: Io.File.Reader = .init(.stdin(), io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(himalaya.mail.max_message_bytes));
}

fn dispatch(arena: Allocator, io: Io, writer: *Io.Writer, global: Global, config: himalaya.config.Config) !u8 {
    var args = global.args.items;
    if (args.len > 0 and eq(args[0], "pimdir")) args = args[1..];
    if (args.len < 2) return error.MissingCommand;
    const group = args[0];
    const command = args[1];
    if (eq(group, "account") and eq(command, "list")) {
        if (args.len != 2) return error.UnexpectedArgument;
        try printValue(writer, global.json, .{ .accounts = try config.accountList(arena) });
        return 0;
    }
    const name = try config.select(arena, global.account);
    var client = try config.client(arena, io, name);
    if (eq(group, "account") and eq(command, "check")) {
        try client.check(arena);
        try printValue(writer, global.json, .{ .account = name, .ok = true });
        return 0;
    }
    const options = try parseOptions(arena, args[2..], eq(group, "message") and (eq(command, "move") or eq(command, "copy")));
    if (eq(group, "mailbox") and eq(command, "list")) {
        try printValue(writer, global.json, .{ .mailboxes = try client.mailboxes(arena) });
    } else if (eq(group, "envelope") and eq(command, "list")) {
        const offset = std.math.mul(usize, options.page - 1, options.limit) catch return error.InvalidPagination;
        try printValue(writer, global.json, .{ .envelopes = try client.envelopes(arena, options.mailbox, options.limit, offset) });
    } else if (eq(group, "flag")) {
        const op = std.meta.stringToEnum(himalaya.store.FlagOp, command) orelse return error.UnknownCommand;
        if (options.flags.items.len == 0 and op != .set) return error.MissingFlag;
        const result = try client.flag(arena, options.mailbox, try ids(arena, options), options.flags.items, op);
        try printValue(writer, global.json, .{
            .flags = try outputFlags(arena, try himalaya.mail.flagsSorted(arena, options.flags.items)),
            .count = result.items.len,
            .queued = true,
            .errors = result.errors,
            .items = result.items,
        });
        return if (result.errors.len > 0) 3 else 0;
    } else if (eq(group, "message")) {
        if (eq(command, "add")) {
            if (!options.mailbox_set) return error.MissingMailbox;
            const result = try client.add(arena, options.mailbox, options.flags.items, try rawMessage(arena, io, options));
            try printValue(writer, global.json, .{
                .id = result.id,
                .saved = true,
                .sent = false,
                .queued = true,
                .errors = @as([]const himalaya.store.ItemError, &.{}),
                .row = result.row,
                .handle = result.handle,
            });
        } else if (eq(command, "send")) {
            if (options.no_save) client.save_copy = null else if (options.save) |save| {
                client.save_copy = save;
            }
            const result = try client.send(arena, try rawMessage(arena, io, options));
            try printValue(writer, global.json, .{
                .id = if (result.copyRow != null) result.id else @as(?[]const u8, null),
                .saved = result.copy or result.copyRow != null,
                .sent = false,
                .queued = true,
                .errors = @as([]const himalaya.store.ItemError, &.{}),
                .row = result.row,
                .handle = result.handle,
                .copyRow = result.copyRow,
                .copyHandle = result.copyHandle,
            });
        } else if (eq(command, "move") or eq(command, "copy") or eq(command, "delete")) {
            const result = if (eq(command, "delete"))
                try client.delete(arena, options.mailbox, try ids(arena, options))
            else
                try client.refile(arena, options.from orelse return error.MissingMailbox, options.to orelse return error.MissingMailbox, try ids(arena, options), eq(command, "copy"));
            if (result.action) |action| {
                try printValue(writer, global.json, .{ .action = action, .count = result.count, .ids = result.ids, .queued = true, .errors = result.errors });
            } else {
                try printValue(writer, global.json, .{ .count = result.count, .queued = true, .errors = result.errors });
            }
            return if (result.errors.len > 0) 3 else 0;
        } else if (eq(command, "read")) {
            const messages = try ids(arena, options);
            if (messages.len != 1) return error.UnexpectedArgument;
            const raw = try client.readMessage(arena, options.mailbox, messages[0]);
            if (global.json) try printValue(writer, true, try himalaya.mime.parseEmail(arena, raw)) else try writer.writeAll(raw);
        } else return error.UnknownCommand;
    } else if (eq(group, "queue")) {
        if (eq(command, "list")) {
            const result = try client.queueList(arena, if (options.mailbox_set) options.mailbox else null);
            try printValue(writer, global.json, result);
            return if (result.errors.len > 0) 3 else 0;
        } else if (eq(command, "show") or eq(command, "cancel")) {
            if (options.positional.items.len != 1) return error.MissingQueueHandle;
            const handle = options.positional.items[0];
            if (eq(command, "show")) try printValue(writer, global.json, try client.showQueue(arena, handle)) else {
                if (!options.yes) return error.ConfirmationRequired;
                try printValue(writer, global.json, try client.cancel(arena, handle));
            }
        } else return error.UnknownCommand;
    } else return error.UnknownCommand;
    return 0;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var buffer: [8192]u8 = undefined;
    var output: Io.File.Writer = .init(.stdout(), io, &buffer);
    const writer = &output.interface;
    const process_args = try init.minimal.args.toSlice(arena);
    for (process_args[1..]) |arg| {
        if (eq(arg, "-h") or eq(arg, "--help")) {
            try writer.writeAll(usage);
            try writer.flush();
            return;
        }
        if (eq(arg, "-V") or eq(arg, "--version")) {
            try writer.writeAll("himalaya (Cairn native) 0.1.0\n");
            try writer.flush();
            return;
        }
    }
    const global = parseGlobals(arena, process_args[1..]) catch |err| {
        std.log.err("{s}", .{@errorName(err)});
        std.process.exit(2);
    };
    if (global.args.items.len == 0) {
        try writer.writeAll(usage);
        try writer.flush();
        return;
    }
    const config = himalaya.config.Config.load(arena, io, global.paths.items, init.environ_map.get("HOME") orelse "", init.environ_map.get("XDG_CONFIG_HOME") orelse "") catch |err| {
        std.log.err("{s}", .{@errorName(err)});
        std.process.exit(1);
    };
    const status = dispatch(arena, io, writer, global, config) catch |err| {
        if (global.json) try printValue(writer, true, .{ .code = @errorName(err), .@"error" = @errorName(err) }) else std.log.err("{s}", .{@errorName(err)});
        try writer.flush();
        std.process.exit(1);
    };
    try writer.flush();
    if (status != 0) std.process.exit(status);
}
