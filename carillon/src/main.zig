//! Local Carillon CLI for Cairn's mail watch configuration.
const std = @import("std");
const carillon = @import("carillon");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;

const Output = struct {
    io: Io,
    mutex: Io.Mutex = .init,

    fn receive(context: *anyopaque, event: carillon.event.Event) !void {
        const self: *Output = @ptrCast(@alignCast(context));
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var buffer: [4096]u8 = undefined;
        var output = Io.File.Writer.init(.stdout(), self.io, &buffer);
        const collection = .{ .name = "mailbox", .value = event.mailbox };
        if (event.kind == .session_opened) {
            try std.json.Stringify.value(.{
                .event = "session-opened",
                .account = event.account,
                .backend = @tagName(event.backend),
                .method = @tagName(event.method),
                .collections = &.{collection},
            }, .{}, &output.interface);
        } else {
            try std.json.Stringify.value(.{
                .event = "changed",
                .account = event.account,
                .collection = collection,
                .change = .{ .kind = "item-added", .domain = "message" },
            }, .{}, &output.interface);
        }
        try output.interface.writeByte('\n');
        try output.interface.flush();
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var paths: std.ArrayList([]const u8) = .empty;
    var account: ?[]const u8 = null;
    var command: []const u8 = "";
    var group_command: []const u8 = "";
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
            var buffer: [1024]u8 = undefined;
            var out = Io.File.Writer.init(.stdout(), io, &buffer);
            try out.interface.writeAll("Usage: carillon [--json] [-c CONFIG] [-a ACCOUNT] watch | account list\n");
            try out.interface.flush();
            return;
        } else if (mem.eql(u8, arg, "-V") or mem.eql(u8, arg, "--version")) {
            var buffer: [1024]u8 = undefined;
            var out = Io.File.Writer.init(.stdout(), io, &buffer);
            try out.interface.writeAll("carillon (Cairn native) 0.1.0\n");
            try out.interface.flush();
            return;
        } else if (mem.eql(u8, arg, "-c") or mem.eql(u8, arg, "--config")) {
            index += 1;
            if (index == args.len) return error.MissingArgument;
            try paths.append(arena, args[index]);
        } else if (mem.eql(u8, arg, "-a") or mem.eql(u8, arg, "--account")) {
            index += 1;
            if (index == args.len) return error.MissingArgument;
            account = args[index];
        } else if (mem.eql(u8, arg, "--log-level") or mem.eql(u8, arg, "--log")) {
            index += 1;
            if (index == args.len) return error.MissingArgument;
        } else if (mem.eql(u8, arg, "--json")) {
            continue;
        } else if (command.len == 0) {
            command = arg;
        } else if (group_command.len == 0) {
            group_command = arg;
        } else return error.UnexpectedArgument;
    }
    const cfg = try carillon.config.Config.load(arena, io, paths.items, init.environ_map.get("HOME") orelse "", init.environ_map.get("XDG_CONFIG_HOME") orelse "");
    const names = try cfg.names(arena);
    if (mem.eql(u8, command, "account") and mem.eql(u8, group_command, "list")) {
        const Row = struct { name: []const u8, default: bool, backend: []const u8, backends: [1][]const u8 };
        var rows: std.ArrayList(Row) = .empty;
        for (names) |name| {
            const value = cfg.account(arena, name) catch continue;
            const backend_name = @tagName(value.backend);
            try rows.append(arena, .{ .name = name, .default = value.is_default, .backend = backend_name, .backends = .{backend_name} });
        }
        var buffer: [4096]u8 = undefined;
        var out = Io.File.Writer.init(.stdout(), io, &buffer);
        try std.json.Stringify.value(.{ .accounts = rows.items }, .{}, &out.interface);
        try out.interface.writeByte('\n');
        try out.interface.flush();
        return;
    }
    if (!mem.eql(u8, command, "watch") or group_command.len != 0) return error.UnknownCommand;
    var output: Output = .{ .io = io };
    var watchers: Io.Group = .init;
    defer watchers.cancel(io);
    var started: usize = 0;
    for (names) |name| {
        if (account) |wanted| if (!mem.eql(u8, wanted, name)) continue;
        const value = cfg.account(arena, name) catch |err| {
            std.log.warn("Carillon account '{s}': {s}", .{ name, @errorName(err) });
            continue;
        };
        try watchers.concurrent(io, carillon.watch, .{ init.gpa, io, value, carillon.Listener{ .context = &output, .receive = Output.receive } });
        started += 1;
    }
    if (started == 0) return error.NoWatchAccounts;
    try watchers.await(io);
}
