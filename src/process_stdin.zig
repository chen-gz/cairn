const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Send input through a child process's stdin, collecting output with limits
/// and without placing the input on the process command line.
pub fn run(arena: Allocator, io: Io, argv: []const []const u8, input: []const u8, timeout: Io.Timeout) !std.process.RunResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    if (child.stdin) |stdin_file| {
        errdefer {
            stdin_file.close(io);
            child.stdin = null;
        }
        try stdin_file.writeStreamingAll(io, input);
        stdin_file.close(io);
        child.stdin = null;
    }

    const output_limit: usize = 1024 * 1024;
    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(arena, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    const deadline = timeout.toDeadline(io);
    while (multi_reader.fill(64, deadline)) |_| {
        if (stdout_reader.buffered().len > output_limit or stderr_reader.buffered().len > output_limit)
            return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();
    return .{
        .term = try child.wait(io),
        .stdout = try multi_reader.toOwnedSlice(0),
        .stderr = try multi_reader.toOwnedSlice(1),
    };
}

test "process_stdin pipes input without exposing it in argv" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try run(
        arena,
        io,
        &.{"/bin/cat"},
        "secret-from-stdin",
        .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    );
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("secret-from-stdin", result.stdout);
}

test "process_stdin drains both output streams and enforces limits and timeout" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };
    const out = try run(arena, io, &.{ "/bin/sh", "-c", "head -c 131072 /dev/zero | tr '\\0' 'e' >&2; cat" }, "hello-stdin", timeout);
    try std.testing.expectEqualStrings("hello-stdin", out.stdout);
    const failed = try run(arena, io, &.{ "/bin/sh", "-c", "echo boom >&2; exit 2" }, "", timeout);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, failed.term);
    try std.testing.expectError(error.StreamTooLong, run(arena, io, &.{ "/bin/sh", "-c", "head -c 1050000 /dev/zero | tr '\\0' 'a'" }, "", timeout));
    try std.testing.expectError(error.Timeout, run(arena, io, &.{ "/bin/sh", "-c", "sleep 5" }, "", .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }));
}
