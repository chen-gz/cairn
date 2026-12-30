const config = @import("config.zig");

pub const Kind = enum { session_opened, mail_arrived };
pub const Event = struct {
    account: []const u8,
    backend: config.Backend,
    mailbox: []const u8,
    kind: Kind,
    method: enum { idle, poll } = .idle,
};

/// Event strings are valid for the duration of the callback. The caller
/// may copy the account name to a queue and return immediately.
pub const Listener = struct {
    context: *anyopaque,
    receive: *const fn (*anyopaque, Event) anyerror!void,

    pub fn emit(self: Listener, event: Event) !void {
        try self.receive(self.context, event);
    }
};
