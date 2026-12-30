//! Cancelable operations with deadlines shared by the HTTP and file watchers.
const std = @import("std");
const Io = std.Io;

/// Wait for descriptor readiness and execute one operation through std.Io.
/// Cancel the batch on every exit so no pending operation retains its buffer.
pub fn awaitOperation(io: Io, operation: Io.Operation, timeout: Io.Timeout) Io.OperateTimeoutError!Io.Operation.Result {
    if (timeout == .none) return io.operate(operation);
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    batch.addAt(0, operation);
    try batch.awaitConcurrent(io, timeout);
    return batch.next().?.result;
}

/// Bound the actual I/O, including a write that blocks after becoming ready.
/// Join the canceled operation before returning to the owner of its buffers.
pub fn operateWithin(io: Io, operation: Io.Operation, timeout_ms: i32) Io.OperateTimeoutError!Io.Operation.Result {
    const Completion = union(enum) {
        result: Io.Cancelable!Io.Operation.Result,
        timer: Io.Cancelable!void,
    };
    var buffer: [2]Completion = undefined;
    var select = Io.Select(Completion).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.result, Io.operate, .{ io, operation });
    try select.concurrent(.timer, Io.sleep, .{ io, .fromMilliseconds(timeout_ms), .awake });
    switch (try select.await()) {
        .result => |result| return result,
        .timer => |timer| {
            try timer;
            if (select.cancel()) |completion| switch (completion) {
                .result => |result| return result catch |err| switch (err) {
                    error.Canceled => error.Timeout,
                },
                .timer => unreachable,
            };
            return error.Timeout;
        },
    }
}
