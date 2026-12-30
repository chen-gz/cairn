//! Common bookkeeping for providers that allocate resource ids on create.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const pim = @import("pim_store.zig");
const placements = @import("placements.zig");
const remote = @import("remote_http.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const Report = struct {
    created: usize = 0,
    updated: usize = 0,
    removed: usize = 0,
    held: usize = 0,
};
pub const SyncReport = struct { pull: pim.Report, push: Report };

pub fn body(owner: local.Owner, arena: Allocator, hash: []const u8) ![]const u8 {
    const producer: himalaya.Client = .{ .io = owner.store.io, .root = owner.store.root, .account = owner.store.account };
    return producer.readObject(arena, hash);
}

pub fn key(arena: Allocator, owner: local.Owner) ![]const u8 {
    var bytes: [8]u8 = undefined;
    try owner.store.io.randomSecure(&bytes);
    return arena.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

pub const Reserve = struct {
    owner: local.Owner,
    arena: Allocator,
    collection: local.Collection,
    pending: placements.Pending,
    key: []const u8,

    pub fn mark(context: *anyopaque) !void {
        const self: *Reserve = @ptrCast(@alignCast(context));
        try pim.reserveKey(self.owner, self.arena, self.collection, self.pending, self.pending.handle, self.key);
    }
};

pub fn absent(status: u16) bool {
    return status == 404 or status == 410;
}

pub fn refused(status: u16) bool {
    return switch (status) {
        400, 403, 404, 405, 410, 413, 415, 422 => true,
        else => false,
    };
}

pub fn retryRejectedCreate(status: u16) bool {
    return status == 401 or status == 429;
}

pub fn recordRefusal(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending, status: u16) !void {
    const reason = try std.fmt.allocPrint(arena, "PIM provider rejected the operation (HTTP {d})", .{status});
    if (!pending.base_present) try pim.rejectCreate(owner, arena, collection, pending, reason) else try placements.refuse(owner, arena, collection, pending, reason);
}

pub fn clearCreate(owner: local.Owner, arena: Allocator, collection: local.Collection, pending: placements.Pending) !void {
    try pim.releaseCreate(owner, arena, collection, pending, null);
}

pub fn jsonObject(arena: Allocator, value: anytype) !std.json.ObjectMap {
    const bytes = try std.json.Stringify.valueAlloc(arena, value, .{});
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})).object;
}

pub fn equalJson(arena: Allocator, left: std.json.Value, right: std.json.Value) !bool {
    return mem.eql(u8, try std.json.Stringify.valueAlloc(arena, left, .{}), try std.json.Stringify.valueAlloc(arena, right, .{}));
}

pub fn changed(arena: Allocator, desired: std.json.ObjectMap, base: std.json.ObjectMap) !std.json.ObjectMap {
    var patch: std.json.ObjectMap = .{};
    var it = desired.iterator();
    while (it.next()) |entry| {
        if (base.get(entry.key_ptr.*)) |old| if (try equalJson(arena, old, entry.value_ptr.*)) continue;
        try patch.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    return patch;
}

pub fn payload(arena: Allocator, object: std.json.ObjectMap) !remote.Payload {
    return .{ .bytes = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = object }, .{}), .content_type = "application/json" };
}

pub fn preflight(pending: placements.Pending, revision: ?[]const u8) bool {
    const expected = pending.base_revision orelse return false;
    const actual = revision orelse return false;
    return expected.len != 0 and mem.eql(u8, expected, actual);
}
