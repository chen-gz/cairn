//! Mutable Graph and People contacts behind the isolated TLS proxy. Every
//! resource and revision is synthetic, and only the fixture serves it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Reply = @import("fake_graph_native.zig").Reply;
const graph = "https://graph.microsoft.com/v1.0/me";
const graph_root = "/v1.0/me";
const Value = std.json.Value;
const Object = std.json.ObjectMap;

const Record = struct {
    bytes: [32768]u8 = undefined,
    len: usize = 0,
    revision: u32 = 0,
    removed: bool = false,
};

pub const State = struct {
    kind: enum { graph, google },
    records: [8]Record = @splat(.{}),
    count: usize = 0,
    creates: std.atomic.Value(u32) = .init(0),
    updates: std.atomic.Value(u32) = .init(0),
    removes: std.atomic.Value(u32) = .init(0),
    lost: std.atomic.Value(bool) = .init(false),
    lost_update: std.atomic.Value(bool) = .init(false),
    strip_stash: std.atomic.Value(bool) = .init(false),
    race: std.atomic.Value(bool) = .init(false),
    unrelated_preserved: std.atomic.Value(bool) = .init(false),

    fn resource(arena: Allocator, index: usize) ![]const u8 {
        return std.fmt.allocPrint(arena, "fixture-{d}", .{index + 1});
    }

    fn revision(arena: Allocator, record: *const Record) ![]const u8 {
        return std.fmt.allocPrint(arena, "rev-{d}", .{record.revision});
    }

    fn save(record: *Record, arena: Allocator, object: Object) !void {
        const bytes = try std.json.Stringify.valueAlloc(arena, Value{ .object = object }, .{});
        if (bytes.len > record.bytes.len) return error.FixtureContactTooLarge;
        @memcpy(record.bytes[0..bytes.len], bytes);
        record.len = bytes.len;
    }

    fn body(record: *Record, arena: Allocator) !Object {
        return (try std.json.parseFromSliceLeaky(Value, arena, record.bytes[0..record.len], .{ .allocate = .alloc_always })).object;
    }

    fn stamped(self: *State, arena: Allocator, index: usize, object: Object) !Object {
        var result = object;
        const rev = try revision(arena, &self.records[index]);
        const id = try resource(arena, index);
        if (self.kind == .graph) {
            try result.put(arena, "id", .{ .string = id });
            try result.put(arena, "changeKey", .{ .string = rev });
            try result.put(arena, "@odata.etag", .{ .string = try std.fmt.allocPrint(arena, "\"{s}\"", .{rev}) });
        } else {
            try result.put(arena, "resourceName", .{ .string = try std.fmt.allocPrint(arena, "people/{s}", .{id}) });
            try result.put(arena, "etag", .{ .string = rev });
            const meta = try std.json.Stringify.valueAlloc(arena, .{ .sources = &.{.{ .type = "CONTACT", .id = id, .etag = rev }} }, .{});
            try result.put(arena, "metadata", try std.json.parseFromSliceLeaky(Value, arena, meta, .{}));
        }
        return result;
    }

    fn json(arena: Allocator, value: anytype, status: u16) !Reply {
        return .{ .body = try std.json.Stringify.valueAlloc(arena, value, .{}), .status = status };
    }

    fn find(self: *State, id: []const u8) ?usize {
        if (!mem.startsWith(u8, id, "fixture-")) return null;
        const number = std.fmt.parseInt(usize, id["fixture-".len..], 10) catch return null;
        return if (number > 0 and number <= self.count) number - 1 else null;
    }

    fn query(arena: Allocator, path: []const u8, key: []const u8) !?[]const u8 {
        const q = mem.findScalar(u8, path, '?') orelse return null;
        var it = mem.splitScalar(u8, path[q + 1 ..], '&');
        while (it.next()) |part| {
            const eq = mem.findScalar(u8, part, '=') orelse continue;
            if (mem.eql(u8, part[0..eq], key)) return try (std.Uri.Component{ .percent_encoded = part[eq + 1 ..] }).toRawMaybeAlloc(arena);
        }
        return null;
    }

    fn list(self: *State, arena: Allocator, path: []const u8) !Reply {
        var rows: std.ArrayList(Value) = .empty;
        for (self.records[0..self.count], 0..) |*record, index| {
            const id = try resource(arena, index);
            const rev = try revision(arena, record);
            const row = if (self.kind == .graph)
                try std.json.Stringify.valueAlloc(arena, .{ .id = id, .changeKey = rev, .@"@removed" = if (record.removed) @as(?struct { reason: []const u8 }, .{ .reason = "deleted" }) else null }, .{})
            else
                try std.json.Stringify.valueAlloc(arena, .{ .resourceName = try std.fmt.allocPrint(arena, "people/{s}", .{id}), .etag = rev, .metadata = .{ .deleted = record.removed } }, .{});
            try rows.append(arena, try std.json.parseFromSliceLeaky(Value, arena, row, .{}));
        }
        if (self.kind == .graph) {
            const endpoint = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
            return json(arena, .{ .value = rows.items, .@"@odata.deltaLink" = try std.fmt.allocPrint(arena, "{s}{s}?$deltatoken=fixture", .{ graph, endpoint[graph_root.len..] }) }, 200);
        }
        return json(arena, .{ .connections = rows.items, .nextSyncToken = "fixture-token" }, 200);
    }

    fn create(self: *State, arena: Allocator, raw: []const u8) !Reply {
        if (self.count == self.records.len) return error.TooManyFixtureContacts;
        const index = self.count;
        self.count += 1;
        var object = (try std.json.parseFromSliceLeaky(Value, arena, raw, .{})).object;
        if (self.kind == .google) {
            const data = object.getPtr("clientData") orelse return error.MissingCardStash;
            var extra: Object = .{};
            try extra.put(arena, "key", .{ .string = "other-application" });
            try extra.put(arena, "value", .{ .string = "untouched" });
            try data.array.append(.{ .object = extra });
        }
        if (self.strip_stash.swap(false, .acq_rel)) _ = object.orderedRemove(if (self.kind == .graph) "singleValueExtendedProperties" else "clientData");
        const record = &self.records[index];
        record.revision = 1;
        try save(record, arena, object);
        _ = self.creates.fetchAdd(1, .release);
        if (self.lost.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        return json(arena, Value{ .object = try self.stamped(arena, index, object) }, if (self.kind == .graph) 201 else 200);
    }

    fn mutate(self: *State, arena: Allocator, index: usize, method: []const u8, path: []const u8, match: ?[]const u8, raw: []const u8) !Reply {
        const record = &self.records[index];
        if (record.removed) return .{ .status = 404, .body = "" };
        const deleting = mem.eql(u8, method, "DELETE");
        var object = try body(record, arena);
        if (self.race.swap(false, .acq_rel)) {
            if (self.kind == .graph) {
                try object.put(arena, "displayName", .{ .string = "Independent remote edit" });
            } else {
                const names = try std.json.parseFromSliceLeaky(Value, arena, "[{\"unstructuredName\":\"Independent remote edit\"}]", .{});
                try object.put(arena, "names", names);
            }
            record.revision += 1;
            try save(record, arena, object);
        }
        if (self.kind == .graph) {
            const expected = try std.fmt.allocPrint(arena, "\"{s}\"", .{try revision(arena, record)});
            if (!mem.eql(u8, match orelse "", expected)) return .{ .status = 412, .body = "" };
        }
        if (deleting) {
            record.removed = true;
            record.revision += 1;
            _ = self.removes.fetchAdd(1, .release);
            return .{ .status = if (self.kind == .graph) 204 else 200, .body = "" };
        }
        const patch = (try std.json.parseFromSliceLeaky(Value, arena, raw, .{})).object;
        if (self.kind == .google) {
            const rev = patch.get("etag") orelse return error.MissingPeopleEtag;
            if (!mem.eql(u8, rev.string, try revision(arena, record))) return .{ .status = 400, .body = "" };
            if (patch.get("metadata") == null) return error.MissingPeopleSource;
            const mask = (try query(arena, path, "updatePersonFields")) orelse return error.MissingPeopleMask;
            var fields = mem.splitScalar(u8, mask, ',');
            while (fields.next()) |field| {
                const value = patch.get(field) orelse return error.MissingMaskedField;
                try object.put(arena, field, value);
            }
            if (object.get("clientData")) |data| for (data.array.items) |entry| {
                const key = entry.object.get("key") orelse continue;
                if (mem.eql(u8, key.string, "other-application") and mem.eql(u8, entry.object.get("value").?.string, "untouched")) self.unrelated_preserved.store(true, .release);
            };
        } else {
            var it = patch.iterator();
            while (it.next()) |entry| try object.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
        record.revision += 1;
        try save(record, arena, object);
        _ = self.updates.fetchAdd(1, .release);
        if (self.lost_update.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        return json(arena, Value{ .object = try self.stamped(arena, index, object) }, 200);
    }

    pub fn respond(self: *State, arena: Allocator, method: []const u8, path: []const u8, match: ?[]const u8, raw: []const u8) !Reply {
        const endpoint = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
        if (self.kind == .graph) {
            if (mem.eql(u8, endpoint, graph_root ++ "/contactFolders")) return json(arena, .{ .value = @as([]const Value, &.{}) }, 200);
            if (mem.eql(u8, endpoint, graph_root ++ "/contacts/delta")) return self.list(arena, path);
            if (mem.eql(u8, endpoint, graph_root ++ "/contacts") and mem.eql(u8, method, "POST")) return self.create(arena, raw);
        } else {
            if (mem.eql(u8, endpoint, "/v1/people/me/connections")) return self.list(arena, path);
            if (mem.eql(u8, endpoint, "/v1/people:createContact") and mem.eql(u8, method, "POST")) return self.create(arena, raw);
            if (mem.eql(u8, endpoint, "/v1/people:batchGet")) {
                var rows: std.ArrayList(Value) = .empty;
                const q = mem.findScalar(u8, path, '?') orelse return error.InvalidBatch;
                var parts = mem.splitScalar(u8, path[q + 1 ..], '&');
                while (parts.next()) |part| {
                    if (!mem.startsWith(u8, part, "resourceNames=")) continue;
                    const name = try (std.Uri.Component{ .percent_encoded = part["resourceNames=".len..] }).toRawMaybeAlloc(arena);
                    const index = self.find(name["people/".len..]) orelse return error.UnknownFixtureContact;
                    const contact = try self.stamped(arena, index, try body(&self.records[index], arena));
                    const row = try std.json.Stringify.valueAlloc(arena, .{ .requestedResourceName = name, .person = Value{ .object = contact } }, .{});
                    try rows.append(arena, try std.json.parseFromSliceLeaky(Value, arena, row, .{}));
                }
                return json(arena, .{ .responses = rows.items }, 200);
            }
        }
        const prefix = if (self.kind == .graph) graph_root ++ "/contacts/" else "/v1/people/";
        if (!mem.startsWith(u8, endpoint, prefix)) return error.UnknownFixtureContactEndpoint;
        const tail = endpoint[prefix.len..];
        const id = tail[0 .. mem.findScalar(u8, tail, ':') orelse tail.len];
        const index = self.find(id) orelse return .{ .status = 404, .body = "" };
        if (mem.eql(u8, method, "GET")) {
            if (self.records[index].removed) return .{ .status = 404, .body = "" };
            return json(arena, Value{ .object = try self.stamped(arena, index, try body(&self.records[index], arena)) }, 200);
        }
        return self.mutate(arena, index, method, path, match, raw);
    }
};
