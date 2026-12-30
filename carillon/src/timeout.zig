const std = @import("std");
const Io = std.Io;

/// Bound a cancelable I/O operation. Its result must not own resources
/// outside of its caller's scope because the timeout may win the race.
pub fn run(comptime Result: type, io: Io, seconds: u32, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) anyerror!Result {
    const Completion = union(enum) {
        result: anyerror!Result,
        timer: Io.Cancelable!void,
    };
    var buffer: [2]Completion = undefined;
    var select = Io.Select(Completion).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.result, function, args);
    try select.concurrent(.timer, Io.sleep, .{ io, .fromSeconds(seconds), .awake });
    return switch (try select.await()) {
        .result => |result| result,
        .timer => |timer| blk: {
            try timer;
            break :blk error.NetworkTimeout;
        },
    };
}
