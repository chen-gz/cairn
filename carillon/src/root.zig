//! Project-specific native Carillon mail-arrival watcher.
const std = @import("std");
const Io = std.Io;
pub const config = @import("config.zig");
pub const event = @import("event.zig");
pub const imap = @import("imap.zig");
pub const timeout = @import("timeout.zig");
pub const Account = config.Account;
pub const Listener = event.Listener;

/// Run an IMAP IDLE watcher until canceled, reconnecting after disconnections.
pub fn watch(gpa: std.mem.Allocator, io: Io, account: Account, listener: Listener) Io.Cancelable!void {
    var backoff: u32 = 5;
    while (true) {
        const started = Io.Clock.awake.now(io).toSeconds();
        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            imap.watchSession(arena.allocator(), io, account.name, account.backend.imap, listener) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ImapIdleUnavailable => {
                    std.log.warn("Carillon IMAP watcher for '{s}' stopped: server does not support IDLE", .{account.name});
                    return;
                },
                else => std.log.warn("Carillon IMAP watcher for '{s}': {s}", .{ account.name, @errorName(err) }),
            };
        }
        if (Io.Clock.awake.now(io).toSeconds() - started >= 60) backoff = 5;
        try Io.sleep(io, .fromSeconds(backoff), .awake);
        backoff = @min(backoff * 2, 60);
    }
}

test {
    _ = config;
    _ = imap;
}
