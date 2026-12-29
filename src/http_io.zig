//! Low-level socket timeout wrappers, wake pipes, and SSE streaming loop.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const watcher = @import("watcher.zig");

pub const max_sse_conns: usize = 16;
pub const sse_heartbeat_secs: i64 = 25;
pub const socket_io_timeout_ms: i32 = 30_000;

pub fn createWakePipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const raw = linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
        if (@as(isize, @bitCast(raw)) < 0) return error.PipeFailed;
        return fds;
    } else {
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        errdefer {
            _ = std.c.close(fds[0]);
            _ = std.c.close(fds[1]);
        }
        for (fds) |fd| {
            const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
            if (fl < 0) return error.FcntlFailed;
            const o_nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            if (std.c.fcntl(fd, std.c.F.SETFL, fl | o_nonblock) < 0) return error.FcntlFailed;
            const fd_fl = std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
            if (fd_fl < 0) return error.FcntlFailed;
            if (std.c.fcntl(fd, std.c.F.SETFD, fd_fl | std.c.FD_CLOEXEC) < 0) return error.FcntlFailed;
        }
        return fds;
    }
}

pub fn closeOsFd(fd: std.posix.fd_t) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

pub fn drainWakePipe(fd: std.posix.fd_t) void {
    var buf: [64]u8 = undefined;
    while (true) {
        if (builtin.os.tag == .linux) {
            const raw = std.os.linux.read(fd, &buf, buf.len);
            if (@as(isize, @bitCast(raw)) <= 0) break;
        } else {
            const rc = std.c.read(fd, &buf, buf.len);
            if (rc <= 0) break;
        }
    }
}

pub fn isPeerReadableClosed(fd: Io.net.Socket.Handle, revents: i16) bool {
    if ((revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) return true;
    if ((revents & std.posix.POLL.IN) != 0) {
        var peek_buf: [1]u8 = undefined;
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const flags: u32 = linux.MSG.PEEK | linux.MSG.DONTWAIT;
            const raw = linux.recvfrom(fd, &peek_buf, peek_buf.len, flags, null, null);
            const rc: isize = @bitCast(raw);
            if (rc == 0) return true;
            if (rc < 0) {
                return switch (linux.errno(raw)) {
                    .AGAIN, .INTR => false,
                    else => true,
                };
            }
        } else {
            const flags: u32 = std.c.MSG.PEEK | std.c.MSG.DONTWAIT;
            const rc = std.c.recv(fd, &peek_buf, peek_buf.len, flags);
            if (rc == 0) return true;
            if (rc < 0) {
                return switch (std.posix.errno(rc)) {
                    .AGAIN, .INTR => false,
                    else => true,
                };
            }
        }
    }
    return false;
}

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

    const wake_pipe = createWakePipe() catch {
        writer.writeAll(
            "HTTP/1.1 500 Internal Server Error\r\n" ++
                "Content-Type: application/json; charset=utf-8\r\n" ++
                "X-Content-Type-Options: nosniff\r\n" ++
                "Cache-Control: no-store\r\n" ++
                "Connection: close\r\n" ++
                "Content-Length: 32\r\n\r\n" ++
                "{\"error\":\"failed to open event\"}",
        ) catch {};
        writer.flush() catch {};
        return;
    };
    defer closeOsFd(wake_pipe[0]);
    defer closeOsFd(wake_pipe[1]);

    var waiter: watcher.EventHub.Waiter = .{ .wake_fd = wake_pipe[1] };
    var last_ver = hub.addWaiter(io, &waiter);
    defer hub.removeWaiter(io, &waiter);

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

    var pfds = [_]std.posix.pollfd{
        .{ .fd = wake_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const heartbeat_ms: i32 = @intCast(sse_heartbeat_secs * 1000);
    while (true) {
        pfds[0].revents = 0;
        pfds[1].revents = 0;
        const ready = std.posix.poll(&pfds, heartbeat_ms) catch return;
        if (ready == 0) {
            writer.writeAll(": ping\n\n") catch return;
            writer.flush() catch return;
            continue;
        }
        if (pfds[1].revents != 0 and isPeerReadableClosed(fd, pfds[1].revents)) {
            return;
        }
        if ((pfds[0].revents & std.posix.POLL.IN) != 0) {
            drainWakePipe(wake_pipe[0]);
            const next_ver = hub.current(io);
            if (next_ver != last_ver) {
                last_ver = next_ver;
                var msg_buf: [64]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "event: change\ndata: {{\"v\":{d}}}\n\n", .{next_ver}) catch return;
                writer.writeAll(msg) catch return;
                writer.flush() catch return;
            }
        } else if ((pfds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
            return;
        }
    }
}

pub fn pollSocket(fd: Io.net.Socket.Handle, events: i16, timeout_ms: i32, timed_out: *bool) bool {
    var pfd = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = events,
        .revents = 0,
    }};
    const ready = std.posix.poll(&pfd, timeout_ms) catch return false;
    if (ready == 0) {
        timed_out.* = true;
        return false;
    }
    if ((pfd[0].revents & std.posix.POLL.NVAL) != 0) return false;
    return true;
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
        if (!pollSocket(r.stream.socket.handle, std.posix.POLL.IN, r.timeout_ms, &r.timed_out)) {
            return error.ReadFailed;
        }
        const n = r.stream.read(r.io, dest) catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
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
        if (!pollSocket(w.stream.socket.handle, std.posix.POLL.OUT, w.timeout_ms, &w.timed_out)) {
            return error.WriteFailed;
        }
        const buffered = io_w.buffered();
        const result = w.io.operate(.{ .net_write = .{
            .socket_handle = w.stream.socket.handle,
            .header = buffered,
            .data = data,
            .splat = splat,
            .control = &.{},
        } }) catch |err| {
            w.err = err;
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
