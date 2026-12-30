//! Cancelable socket timeouts and SSE streaming.
const std = @import("std");
const Io = std.Io;
const io_util = @import("io_util.zig");
const watcher = @import("watcher.zig");

pub const max_sse_conns: usize = 16;
pub const sse_heartbeat_secs: i64 = 25;
pub const socket_io_timeout_ms: i32 = 30_000;

pub fn serveSse(
    io: Io,
    fd: Io.net.Socket.Handle,
    writer: *Io.Writer,
    hub: *watcher.EventHub,
    active_sse: *std.atomic.Value(usize),
) void {
    const prev_sse = active_sse.fetchAdd(1, .monotonic);
    if (prev_sse >= max_sse_conns) {
        _ = active_sse.fetchSub(1, .monotonic);
        writer.writeAll(
            "HTTP/1.1 503 Service Unavailable\r\n" ++
                "Content-Type: application/json; charset=utf-8\r\n" ++
                "X-Content-Type-Options: nosniff\r\n" ++
                "Cache-Control: no-store\r\n" ++
                "Connection: close\r\n" ++
                "Content-Length: 31\r\n\r\n" ++
                "{\"error\":\"too many SSE clients\"}",
        ) catch {};
        writer.flush() catch {};
        return;
    }
    defer _ = active_sse.fetchSub(1, .monotonic);

    var last_ver = hub.current(io);

    writer.writeAll(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream; charset=utf-8\r\n" ++
            "X-Content-Type-Options: nosniff\r\n" ++
            "Cache-Control: no-cache\r\n" ++
            "X-Accel-Buffering: no\r\n" ++
            "Connection: close\r\n\r\n" ++
            ": connected\n\n",
    ) catch return;
    writer.flush() catch return;

    const Completion = union(enum) {
        change: Io.Cancelable!u64,
        peer: Io.Cancelable!Io.Operation.Result,
    };
    var peer_byte: [1]u8 = undefined;
    var peer_data = [_][]u8{&peer_byte};
    var completions: [2]Completion = undefined;
    var select = Io.Select(Completion).init(io, &completions);
    defer select.cancelDiscard();

    // A streaming response owns this connection until disconnect. Any peer
    // input (including EOF) ends it. Keep the read pending across notifications.
    select.concurrent(.peer, Io.operate, .{ io, .{ .net_read = .{
        .socket_handle = fd,
        .data = &peer_data,
        .control = &.{},
    } } }) catch return;

    while (true) {
        select.concurrent(.change, watcher.EventHub.waitForChange, .{ hub, io, last_ver, sse_heartbeat_secs }) catch return;
        switch (select.await() catch return) {
            .peer => return,
            .change => |change| {
                const next_ver = change catch return;
                if (next_ver == last_ver) {
                    writer.writeAll(": ping\n\n") catch return;
                } else {
                    last_ver = next_ver;
                    var msg_buf: [64]u8 = undefined;
                    const msg = std.fmt.bufPrint(&msg_buf, "event: change\ndata: {{\"v\":{d}}}\n\n", .{next_ver}) catch return;
                    writer.writeAll(msg) catch return;
                }
                writer.flush() catch return;
            },
        }
    }
}

pub const TimedStreamReader = struct {
    io: Io,
    stream: Io.net.Stream,
    timeout_ms: i32,
    timed_out: bool = false,
    err: ?Io.net.Stream.Reader.Error = null,
    interface: Io.Reader,

    pub fn init(stream: Io.net.Stream, io: Io, buffer: []u8, timeout_ms: i32) TimedStreamReader {
        return .{
            .io = io,
            .stream = stream,
            .timeout_ms = timeout_ms,
            .interface = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVec,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *TimedStreamReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs_buffer: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];
        std.debug.assert(dest[0].len > 0);
        const result = io_util.awaitOperation(r.io, .{ .net_read = .{
            .socket_handle = r.stream.socket.handle,
            .data = dest,
            .control = &.{},
        } }, .{ .duration = .{
            .raw = .fromMilliseconds(r.timeout_ms),
            .clock = .awake,
        } }) catch |err| {
            switch (err) {
                error.Timeout => r.timed_out = true,
                error.Canceled => r.err = error.Canceled,
                else => {},
            }
            return error.ReadFailed;
        };
        const n = (result.net_read catch |err| {
            r.err = err;
            return error.ReadFailed;
        }).data_len;
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }
};

pub const TimedStreamWriter = struct {
    io: Io,
    stream: Io.net.Stream,
    timeout_ms: i32,
    timed_out: bool = false,
    err: ?Io.net.Stream.Writer.Error = null,
    interface: Io.Writer,

    pub fn init(stream: Io.net.Stream, io: Io, buffer: []u8, timeout_ms: i32) TimedStreamWriter {
        return .{
            .io = io,
            .stream = stream,
            .timeout_ms = timeout_ms,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
        };
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const w: *TimedStreamWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const buffered = io_w.buffered();
        const result = io_util.operateWithin(w.io, .{ .net_write = .{
            .socket_handle = w.stream.socket.handle,
            .header = buffered,
            .data = data,
            .splat = splat,
            .control = &.{},
        } }, w.timeout_ms) catch |err| {
            switch (err) {
                error.Timeout => w.timed_out = true,
                error.Canceled => w.err = error.Canceled,
                else => {},
            }
            return error.WriteFailed;
        };
        const n = result.net_write catch |err| {
            w.err = err;
            return error.WriteFailed;
        };
        return io_w.consume(n);
    }
};

test "TimedStreamReader times out stalled sockets cleanly without panicking" {
    const io = std.testing.io;
    const listen_addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var client_stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client_stream.close(io);
    var server_stream = try listener.accept(io);
    defer server_stream.close(io);

    var buf: [256]u8 = undefined;
    var reader = TimedStreamReader.init(server_stream, io, &buf, 50);
    try std.testing.expectError(error.ReadFailed, reader.interface.peek(1));
    try std.testing.expect(reader.timed_out);
}

test "TimedStreamWriter times out when a peer stops reading" {
    const io = std.testing.io;
    const listen_addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const stream = try listener.accept(io);
    defer stream.close(io);

    const buffer_size: c_int = 4096;
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&buffer_size));
    const payload = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'a');

    var buf: [256]u8 = undefined;
    var writer = TimedStreamWriter.init(stream, io, &buf, 50);
    const start = Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.WriteFailed, writer.interface.writeAll(payload));
    try std.testing.expect(writer.timed_out);
    try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() < 2000);
}
