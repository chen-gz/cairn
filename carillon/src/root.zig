//! Project-specific native Carillon mail-arrival watcher.
const std = @import("std");
const Io = std.Io;
pub const config = @import("config.zig");
pub const event = @import("event.zig");
pub const imap = @import("imap.zig");
pub const graph = @import("graph.zig");
pub const Account = config.Account;
pub const Listener = event.Listener;

/// Run one account until canceled. Each IMAP session reconnects independently,
/// and Graph maintains its delta cursor across transient connection failures.
pub fn watch(gpa: std.mem.Allocator, io: Io, account: Account, listener: Listener) Io.Cancelable!void {
    switch (account.backend) {
        .msgraph => |settings| return graph.watch(gpa, io, account.name, settings, listener),
        .imap => |settings| {
            var backoff: u32 = 5;
            while (true) {
                const started = Io.Clock.awake.now(io).toSeconds();
                {
                    var arena = std.heap.ArenaAllocator.init(gpa);
                    defer arena.deinit();
                    imap.watchSession(arena.allocator(), io, account.name, settings, listener) catch |err| {
                        if (err == error.Canceled) return error.Canceled;
                        std.log.warn("Carillon IMAP watcher for '{s}': {s}", .{ account.name, @errorName(err) });
                    };
                }
                if (Io.Clock.awake.now(io).toSeconds() - started >= 60) backoff = 5;
                try Io.sleep(io, .fromSeconds(backoff), .awake);
                backoff = @min(backoff * 2, 60);
            }
        },
    }
}

test {
    _ = config;
    _ = imap;
    _ = graph;
}
