const std = @import("std");
const native = @import("neverest_sync");

pub const NativeOutstanding = struct {
    parked: usize = 0,
    refused: usize = 0,
    conflicts: usize = 0,
};

pub const NativeOutcome = struct {
    account: []const u8,
    report: native.imap.FullReport = .{},
    outstanding: NativeOutstanding = .{},
    failure: ?[]const u8 = null,
};

/// Preserve Cairn's sync endpoint status contract for in-process runs.
pub fn encodeNative(arena: std.mem.Allocator, outcomes: []const NativeOutcome) ![]u8 {
    var retryable = false;
    var parked: usize = 0;
    var conflicts: usize = 0;
    var held: usize = 0;
    var messages: std.ArrayList([]const u8) = .empty;
    for (outcomes) |outcome| {
        if (outcome.failure) |failure| {
            retryable = true;
            try messages.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ outcome.account, failure }));
        }
        const report = outcome.report;
        if (report.send.retryable != 0) retryable = true;
        parked += @max(outcome.outstanding.parked, report.queue.parked + report.send.parked + report.send.unconfirmed);
        parked += outcome.outstanding.refused;
        conflicts += outcome.outstanding.conflicts;
        held += report.push.pending;
        if (report.pim) |pim| {
            if (pim.pull.contacts) |contacts| held += contacts.collections_held;
            if (pim.pull.calendar) |calendar| held += calendar.collections_held;
            if (pim.carddav) |carddav| held += carddav.held;
            if (pim.caldav) |caldav| held += caldav.held;
            if (pim.graph_contacts) |contacts| held += contacts.held;
            if (pim.graph_calendar) |calendar| held += calendar.held;
            if (pim.google_contacts) |contacts| held += contacts.held;
            if (pim.google_calendar) |calendar| held += calendar.held;
        }
    }
    if (parked != 0) try messages.append(arena, try std.fmt.allocPrint(arena, "{d} parked or refused actions. Review Queue (q).", .{parked}));
    if (conflicts != 0) try messages.append(arena, try std.fmt.allocPrint(arena, "{d} unresolved conflicts remain after automatic reconciliation.", .{conflicts}));
    if (held != 0) try messages.append(arena, try std.fmt.allocPrint(arena, "{d} remote changes still pending.", .{held}));
    if (retryable) try messages.append(arena, "Retry synchronization later.");
    const partial = parked != 0 or conflicts != 0 or held != 0;
    const code: u8 = if (retryable) 4 else if (partial) 3 else 0;
    const status: []const u8 = switch (code) {
        0 => "complete",
        3 => "partial",
        else => "retryable",
    };
    const message = if (messages.items.len == 0) null else try std.mem.join(arena, " ", messages.items);
    return std.json.Stringify.valueAlloc(arena, .{
        .ok = code == 0,
        .exit_code = code,
        .status = status,
        .message = message,
        .report = .{ .accounts = outcomes },
        .events = @as([]const std.json.Value, &.{}),
    }, .{});
}

test "native sync response distinguishes complete, partial and retryable runs" {
    var buffer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer buffer.deinit();
    const arena = buffer.allocator();
    const completed = try encodeNative(arena, &.{.{ .account = "gmail", .report = .{ .pull = .{ .received = 1 } } }});
    const partial = try encodeNative(arena, &.{.{ .account = "icloud", .outstanding = .{ .parked = 1, .refused = 1, .conflicts = 2 }, .report = .{ .push = .{ .pending = 3 } } }});
    const failed = try encodeNative(arena, &.{ .{ .account = "gmail", .report = .{ .queue = .{ .applied = 1 } } }, .{ .account = "icloud", .failure = "NetworkTimeout" } });
    for ([_][]const u8{ completed, partial, failed }, [_]u8{ 0, 3, 4 }) |body, code| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        try std.testing.expectEqual(code == 0, parsed.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, code), parsed.object.get("exit_code").?.integer);
        try std.testing.expect(parsed.object.get("report").?.object.get("accounts").?.array.items.len > 0);
    }
    try std.testing.expect(std.mem.indexOf(u8, partial, "2 parked or refused actions") != null);
    try std.testing.expect(std.mem.indexOf(u8, partial, "2 unresolved conflicts") != null);
    try std.testing.expect(std.mem.indexOf(u8, partial, "3 remote changes still pending") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed, "icloud: NetworkTimeout") != null);
}

test "native submit retry remains retryable while preserving parked actions" {
    var buffer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer buffer.deinit();
    const arena = buffer.allocator();
    const result = try encodeNative(arena, &.{.{ .account = "gmail", .report = .{ .send = .{ .retryable = 1, .unconfirmed = 1 } } }});
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result, .{});
    try std.testing.expectEqual(@as(i64, 4), parsed.object.get("exit_code").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, parsed.object.get("message").?.string, "1 parked or refused") != null);
}
