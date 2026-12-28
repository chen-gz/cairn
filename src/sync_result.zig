const std = @import("std");

const Issue = struct {
    @"error": ?[]const u8 = null,
    kind: []const u8 = "",
    sources: []const []const u8 = &.{},
    parked: bool = false,
};

const Report = struct {
    parked: []const Issue = &.{},
    errors: []const Issue = &.{},
    outstandingConflicts: usize = 0,
    absences: []const std.json.Value = &.{},
    unreadable: []const std.json.Value = &.{},
};

const Outcome = struct {
    account: []const u8 = "",
    @"error": ?[]const u8 = null,
    sources: []const []const u8 = &.{},
    report: ?Report = null,
    parked: []const Issue = &.{},
};

const Run = struct {
    accounts: []const Outcome = &.{},
    queue: []const Outcome = &.{},
};

fn describe(arena: std.mem.Allocator, code: u8, final: []const u8) !?[]const u8 {
    if (code == 0 or final.len == 0) return null;
    const run = std.json.parseFromSliceLeaky(Run, arena, final, .{ .ignore_unknown_fields = true }) catch return null;
    var parked: usize = 0;
    var conflicts: usize = 0;
    var absences: usize = 0;
    var unreadable: usize = 0;
    var first_failure: ?[]const u8 = null;
    var retryable_failure: ?[]const u8 = null;
    for ([_][]const Outcome{ run.accounts, run.queue }) |group| {
        for (group) |entry| {
            const report = entry.report orelse Report{ .parked = entry.parked };
            if (entry.@"error") |reason| {
                const message = try describeIssue(arena, entry.account, .{ .@"error" = reason, .sources = entry.sources });
                if (first_failure == null) first_failure = message;
                if (retryable_failure == null) retryable_failure = message;
            }
            for (report.errors) |issue| {
                if (first_failure == null) first_failure = try describeIssue(arena, entry.account, issue);
                const needs_review = issue.parked or std.mem.eql(u8, issue.kind, "refusals") or std.mem.eql(u8, issue.kind, "duplicates") or std.mem.eql(u8, issue.kind, "rejected");
                if (retryable_failure == null and !needs_review) {
                    retryable_failure = try describeIssue(arena, entry.account, issue);
                }
            }
            parked += report.parked.len;
            conflicts += report.outstandingConflicts;
            absences += report.absences.len;
            unreadable += report.unreadable.len;
        }
    }
    if (code == 4) return retryable_failure orelse first_failure;

    var parts: std.ArrayList([]const u8) = .empty;
    if (first_failure) |message| try parts.append(arena, message);
    if (parked > 0) {
        const label = if (run.accounts.len > 0) "Sync finished" else "Queue processed";
        try parts.append(arena, try std.fmt.allocPrint(arena, "{s} with {d} parked actions. Review Queue (q).", .{ label, parked }));
    }
    if (conflicts > 0) try parts.append(arena, try std.fmt.allocPrint(arena, "{d} unresolved conflicts remain after automatic merge.", .{conflicts}));
    if (absences > 0) try parts.append(arena, try std.fmt.allocPrint(arena, "{d} collection listings held for unexpected missing messages. Verify the affected mailboxes.", .{absences}));
    if (unreadable > 0) try parts.append(arena, try std.fmt.allocPrint(arena, "{d} message bodies unavailable for upload. Review the affected items.", .{unreadable}));
    return if (parts.items.len > 0) try std.mem.join(arena, " ", parts.items) else null;
}

fn describeIssue(arena: std.mem.Allocator, account: []const u8, issue: Issue) !?[]const u8 {
    const reason = issue.@"error" orelse return null;
    const detail = if (issue.sources.len > 0)
        try std.fmt.allocPrint(arena, "{s}: {s}: {s}", .{ account, reason, issue.sources[0] })
    else
        try std.fmt.allocPrint(arena, "{s}: {s}", .{ account, reason });
    const hint: []const u8 = if (std.mem.eql(u8, issue.kind, "refusals"))
        " Review the refused change in Queue."
    else if (std.mem.eql(u8, issue.kind, "rejected"))
        " The change is retained for a later sync."
    else
        "";
    return if (hint.len == 0) detail else try std.mem.concat(arena, u8, &.{ detail, hint });
}

/// Neverest emits newline-delimited JSON events followed by its final report.
pub fn encode(arena: std.mem.Allocator, exit_code: u8, stdout: []const u8, stderr: []const u8) ![]u8 {
    if (exit_code != 0 and exit_code != 3 and exit_code != 4) {
        std.log.err("neverest sync failed (exit {d}): {s}", .{ exit_code, stderr });
        return error.SyncFailed;
    }
    var events: std.ArrayList(std.json.Value) = .empty;
    var final: []const u8 = "";
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{ .allocate = .alloc_always }) catch return error.SyncFailed;
        final = line;
        try events.append(arena, parsed);
    }
    const status: []const u8 = switch (exit_code) {
        0 => "complete",
        3 => "partial",
        else => "retryable",
    };
    const message = try describe(arena, exit_code, final);
    if (exit_code != 0) std.log.warn("Neverest sync exit {d} ({s})", .{ exit_code, status });
    return std.json.Stringify.valueAlloc(arena, .{
        .ok = exit_code == 0,
        .exit_code = exit_code,
        .status = status,
        .message = message,
        .report = if (events.items.len > 0) events.items[events.items.len - 1] else std.json.Value.null,
        .events = events.items,
    }, .{});
}

test "sync output preserves warnings and retryable outcomes as valid JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]u8{ 0, 3, 4 }) |code| {
        const result = try encode(arena, code, "{\"event\":\"progress\"}\n{\"accounts\":[]}\n", "");
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result, .{});
        try std.testing.expectEqual(code == 0, parsed.object.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, code), parsed.object.get("exit_code").?.integer);
        try std.testing.expectEqual(@as(usize, 2), parsed.object.get("events").?.array.items.len);
    }
    try std.testing.expectError(error.SyncFailed, encode(arena, 0, "bad json", ""));
}

test "parked warnings and account failures have different explanations" {
    var buffer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer buffer.deinit();
    const arena = buffer.allocator();
    const parked =
        \\{"accounts":[{"account":"gmail","report":{"parked":[{"row":1}]}},{"account":"icloud","report":{"parked":[{"row":2}]}}]}
    ;
    try std.testing.expectEqualStrings("Sync finished with 2 parked actions. Review Queue (q).", (try describe(arena, 3, parked)).?);
    try std.testing.expect(try describe(arena, 4, parked) == null);
    const failed =
        \\{"accounts":[{"account":"gmail","report":{"parked":[{}]}},{"account":"icloud","error":"offline"}]}
    ;
    try std.testing.expectEqualStrings("icloud: offline", (try describe(arena, 4, failed)).?);
}

test "conflicts, suspicious absences and refused writes are reported explicitly" {
    var buffer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer buffer.deinit();
    const arena = buffer.allocator();
    const partial =
        \\{"accounts":[{"account":"gmail","report":{"outstandingConflicts":2,"absences":[{}],"unreadable":[{}],"errors":[{"kind":"refusals","error":"Cannot update message","sources":["NOPERM"]}]}},{"account":"icloud","report":{"parked":[{}]}}]}
    ;
    const message = (try describe(arena, 3, partial)).?;
    try std.testing.expect(std.mem.indexOf(u8, message, "NOPERM") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "refused change") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "2 unresolved conflicts") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "unexpected missing messages") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "bodies unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "1 parked actions") != null);

    const retryable =
        \\{"accounts":[{"account":"gmail","report":{"errors":[{"kind":"refusals","error":"permission denied"}]}},{"account":"icloud","error":"connection unavailable"}]}
    ;
    try std.testing.expectEqualStrings("icloud: connection unavailable", (try describe(arena, 4, retryable)).?);
}
