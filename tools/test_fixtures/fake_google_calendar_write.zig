//! Mutable synthetic Google Calendar API behind the isolated HTTPS proxy.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Reply = @import("fake_graph_native.zig").Reply;
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const endpoint = "/calendar/v3/calendars/fixture/events";

const Record = struct {
    bytes: [65536]u8 = undefined,
    len: usize = 0,
    revision: u32 = 0,
};

pub const State = struct {
    records: [12]Record = @splat(.{}),
    count: usize = 0,
    master_count: u32 = 0,
    creates: std.atomic.Value(u32) = .init(0),
    master_updates: std.atomic.Value(u32) = .init(0),
    instance_updates: std.atomic.Value(u32) = .init(0),
    cancellations: std.atomic.Value(u32) = .init(0),
    removes: std.atomic.Value(u32) = .init(0),
    invites: std.atomic.Value(u32) = .init(0),
    quiet_created: std.atomic.Value(bool) = .init(false),
    unrelated_preserved: std.atomic.Value(bool) = .init(false),
    lost_create: std.atomic.Value(bool) = .init(false),
    lost_override: std.atomic.Value(bool) = .init(false),
    lost_update: std.atomic.Value(bool) = .init(false),
    race: std.atomic.Value(bool) = .init(false),

    fn rawObject(arena: Allocator, raw: []const u8) !Object {
        return (try std.json.parseFromSliceLeaky(Value, arena, raw, .{ .allocate = .alloc_always })).object;
    }

    fn json(arena: Allocator, value: anytype, status: u16) !Reply {
        return .{ .body = try std.json.Stringify.valueAlloc(arena, value, .{}), .status = status };
    }

    fn object(arena: Allocator, record: *const Record) !Object {
        return rawObject(arena, record.bytes[0..record.len]);
    }

    fn save(arena: Allocator, record: *Record, value: Object) !void {
        const bytes = try std.json.Stringify.valueAlloc(arena, Value{ .object = value }, .{});
        if (bytes.len > record.bytes.len) return error.FixtureEventTooLarge;
        @memcpy(record.bytes[0..bytes.len], bytes);
        record.len = bytes.len;
    }

    fn str(value: Object, field: []const u8) []const u8 {
        const item = value.get(field) orelse return "";
        return if (item == .string) item.string else "";
    }

    fn etag(arena: Allocator, revision: u32) ![]const u8 {
        return std.fmt.allocPrint(arena, "\"rev-{d}\"", .{revision});
    }

    fn stamp(arena: Allocator, value: *Object, revision: u32) !void {
        try value.put(arena, "etag", .{ .string = try etag(arena, revision) });
        try value.put(arena, "updated", .{ .string = "2026-12-30T12:00:00Z" });
    }

    fn find(self: *State, arena: Allocator, id: []const u8) !?usize {
        for (self.records[0..self.count], 0..) |*record, index| {
            if (mem.eql(u8, str(try object(arena, record), "id"), id)) return index;
        }
        return null;
    }

    fn addRecord(self: *State, arena: Allocator, value: Object) !usize {
        if (self.count == self.records.len) return error.TooManyFixtureEvents;
        const index = self.count;
        self.count += 1;
        self.records[index].revision = 1;
        try save(arena, &self.records[index], value);
        return index;
    }

    fn query(arena: Allocator, path: []const u8, name: []const u8) !?[]const u8 {
        const q = mem.findScalar(u8, path, '?') orelse return null;
        var it = mem.splitScalar(u8, path[q + 1 ..], '&');
        while (it.next()) |part| {
            const eq = mem.findScalar(u8, part, '=') orelse continue;
            if (mem.eql(u8, part[0..eq], name)) return try (std.Uri.Component{ .percent_encoded = part[eq + 1 ..] }).toRawMaybeAlloc(arena);
        }
        return null;
    }

    fn list(self: *State, arena: Allocator, path: []const u8) !Reply {
        const uid = try query(arena, path, "iCalUID");
        var rows: std.ArrayList(Value) = .empty;
        for (self.records[0..self.count]) |*record| {
            const value = try object(arena, record);
            if (uid) |wanted| if (!mem.eql(u8, wanted, str(value, "iCalUID"))) continue;
            try rows.append(arena, .{ .object = value });
        }
        return if (uid != null) json(arena, .{ .items = rows.items }, 200) else json(arena, .{ .items = rows.items, .nextSyncToken = "calendar-write-token" }, 200);
    }

    fn hasAttendees(value: Object) bool {
        const attendees = value.get("attendees") orelse return false;
        return attendees == .array and attendees.array.items.len != 0;
    }

    fn privateValues(value: *Object) ?*Object {
        const extension = value.getPtr("extendedProperties") orelse return null;
        if (extension.* != .object) return null;
        const private = extension.object.getPtr("private") orelse return null;
        return if (private.* == .object) &private.object else null;
    }

    fn create(self: *State, arena: Allocator, path: []const u8, raw: []const u8) !Reply {
        var value = try rawObject(arena, raw);
        if (value.contains("id") or value.contains("etag") or value.contains("originalStartTime")) return error.InvalidFixtureCreateBody;
        const imported = mem.startsWith(u8, path, endpoint ++ "/import");
        if (imported and str(value, "iCalUID").len == 0) return error.ImportWithoutUid;
        if (!imported and value.contains("organizer")) return error.InsertOrganizer;
        self.master_count += 1;
        const id = try std.fmt.allocPrint(arena, "event-{d}", .{self.master_count});
        try value.put(arena, "id", .{ .string = id });
        if (str(value, "iCalUID").len == 0) try value.put(arena, "iCalUID", .{ .string = id });
        if (!value.contains("status")) try value.put(arena, "status", .{ .string = "confirmed" });
        if (!value.contains("visibility")) try value.put(arena, "visibility", .{ .string = "default" });
        if (!value.contains("transparency")) try value.put(arena, "transparency", .{ .string = "opaque" });
        if (!value.contains("organizer")) try value.put(arena, "organizer", .{ .object = try rawObject(arena, "{\"email\":\"fixture\"}") });
        const private = privateValues(&value) orelse return error.NoCalendarStash;
        if (!private.contains("cairn.creation")) return error.NoCalendarCreationMarker;
        if (private.contains("cairn.quiet")) {
            if (hasAttendees(value) or !mem.eql(u8, (try query(arena, path, "sendUpdates")) orelse "", "none")) return error.PrematureCalendarInvitation;
            self.quiet_created.store(true, .release);
        }
        try private.put(arena, "other-app", .{ .string = "retained" });
        const extension = value.getPtr("extendedProperties").?;
        try extension.object.put(arena, "shared", .{ .object = try rawObject(arena, "{\"foreign\":\"shared\"}") });
        try stamp(arena, &value, 1);
        _ = try self.addRecord(arena, value);
        _ = self.creates.fetchAdd(1, .release);
        if (mem.eql(u8, (try query(arena, path, "sendUpdates")) orelse "", "all") and hasAttendees(value)) _ = self.invites.fetchAdd(1, .release);
        if (self.lost_create.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        return json(arena, Value{ .object = value }, 200);
    }

    // The test's recurring master starts at 13:00 UTC on December 27.
    // It generates one ordinary occurrence on each of the following days.
    fn generated(self: *State, arena: Allocator, master_id: []const u8, day: u8) !?Object {
        const id = try std.fmt.allocPrint(arena, "{s}-d{d}", .{ master_id, day });
        if (try self.find(arena, id)) |index| return try object(arena, &self.records[index]);
        const master_index = (try self.find(arena, master_id)) orelse return null;
        var value = try object(arena, &self.records[master_index]);
        const recurrence = value.get("recurrence") orelse return null;
        if (recurrence != .array or recurrence.array.items.len == 0) return null;
        const start = try std.fmt.allocPrint(arena, "2026-12-{d}T13:00:00Z", .{day});
        const end = try std.fmt.allocPrint(arena, "2026-12-{d}T13:30:00Z", .{day});
        var start_obj: Object = .{};
        try start_obj.put(arena, "dateTime", .{ .string = start });
        try start_obj.put(arena, "timeZone", .{ .string = "UTC" });
        var end_obj: Object = .{};
        try end_obj.put(arena, "dateTime", .{ .string = end });
        try end_obj.put(arena, "timeZone", .{ .string = "UTC" });
        try value.put(arena, "id", .{ .string = id });
        try value.put(arena, "recurringEventId", .{ .string = master_id });
        try value.put(arena, "originalStartTime", .{ .object = start_obj });
        try value.put(arena, "start", .{ .object = start_obj });
        try value.put(arena, "end", .{ .object = end_obj });
        _ = value.orderedRemove("recurrence");
        _ = value.orderedRemove("extendedProperties");
        try stamp(arena, &value, 0);
        return value;
    }

    fn instances(self: *State, arena: Allocator, id: []const u8) !Reply {
        var rows: std.ArrayList(Value) = .empty;
        for ([_]u8{ 28, 29 }) |day| if (try self.generated(arena, id, day)) |value| try rows.append(arena, .{ .object = value });
        return json(arena, .{ .items = rows.items }, 200);
    }

    fn mergePrivate(arena: Allocator, value: *Object, patch: Object) !void {
        const extensions = patch.get("extendedProperties") orelse return;
        if (extensions != .object or extensions.object.contains("shared")) return error.OverwroteSharedCalendarProperties;
        const changed = extensions.object.get("private") orelse return;
        if (changed != .object) return error.InvalidCalendarPrivatePatch;
        if (!value.contains("extendedProperties")) try value.put(arena, "extendedProperties", .{ .object = try rawObject(arena, "{\"private\":{}}") });
        const stored = privateValues(value) orelse return error.InvalidFixturePrivate;
        for (changed.object.keys(), changed.object.values()) |key, item| {
            if (item == .null) {
                _ = stored.orderedRemove(key);
            } else try stored.put(arena, key, item);
        }
    }

    fn mutate(self: *State, arena: Allocator, id: []const u8, method: []const u8, path: []const u8, match: ?[]const u8, raw: []const u8) !Reply {
        var index = try self.find(arena, id);
        var value: Object = undefined;
        var revision: u32 = 0;
        if (index) |i| {
            value = try object(arena, &self.records[i]);
            revision = self.records[i].revision;
        } else {
            const dash = mem.find(u8, id, "-d") orelse return .{ .status = 404, .body = "" };
            const day = std.fmt.parseInt(u8, id[dash + 2 ..], 10) catch return error.InvalidFixtureInstance;
            if (day != 28 and day != 29) return .{ .status = 404, .body = "" };
            value = (try self.generated(arena, id[0..dash], day)) orelse return .{ .status = 404, .body = "" };
        }
        const instance = str(value, "recurringEventId").len != 0;
        if (!instance and self.race.swap(false, .acq_rel)) {
            const i = index orelse return error.InvalidFixtureEvent;
            revision += 1;
            self.records[i].revision = revision;
            try value.put(arena, "summary", .{ .string = "Independent remote calendar edit" });
            try stamp(arena, &value, revision);
            try save(arena, &self.records[i], value);
        }
        if (!mem.eql(u8, match orelse "", try etag(arena, revision))) return .{ .status = 412, .body = "" };
        const notify = mem.eql(u8, (try query(arena, path, "sendUpdates")) orelse "", "all");
        const deleting = mem.eql(u8, method, "DELETE");
        if (deleting) {
            if (str(value, "status").len == "cancelled".len and mem.eql(u8, str(value, "status"), "cancelled")) return .{ .status = 410, .body = "" };
            try value.put(arena, "status", .{ .string = "cancelled" });
        } else {
            const patch = try rawObject(arena, raw);
            if (patch.contains("organizer") or patch.contains("iCalUID") or patch.contains("originalStartTime")) return error.WroteReadOnlyCalendarField;
            try mergePrivate(arena, &value, patch);
            for (patch.keys(), patch.values()) |name, item| if (!mem.eql(u8, name, "extendedProperties")) try value.put(arena, name, item);
        }
        revision += 1;
        try stamp(arena, &value, revision);
        if (index == null) index = try self.addRecord(arena, value);
        self.records[index.?].revision = revision;
        try save(arena, &self.records[index.?], value);
        if (deleting) {
            if (instance) _ = self.cancellations.fetchAdd(1, .release) else _ = self.removes.fetchAdd(1, .release);
        } else if (instance) {
            _ = self.instance_updates.fetchAdd(1, .release);
        } else {
            _ = self.master_updates.fetchAdd(1, .release);
            if (notify) _ = self.invites.fetchAdd(1, .release);
            if (privateValues(&value)) |private| if (mem.eql(u8, str(private.*, "other-app"), "retained")) {
                self.unrelated_preserved.store(true, .release);
            };
        }
        if (instance and !deleting and self.lost_override.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        if (!instance and !deleting and self.lost_update.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        return if (deleting) .{ .status = 204, .body = "" } else json(arena, Value{ .object = value }, 200);
    }

    pub fn respond(self: *State, arena: Allocator, method: []const u8, path: []const u8, match: ?[]const u8, raw: []const u8) !Reply {
        const route = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
        if (mem.eql(u8, route, "/calendar/v3/users/me/calendarList")) return json(arena, .{ .items = &.{.{ .id = "fixture", .summary = "Fixture", .primary = true, .timeZone = "America/New_York" }} }, 200);
        if (mem.eql(u8, route, endpoint) or mem.eql(u8, route, endpoint ++ "/import")) {
            if (mem.eql(u8, method, "GET")) return self.list(arena, path);
            if (mem.eql(u8, method, "POST")) return self.create(arena, path, raw);
        }
        if (!mem.startsWith(u8, route, endpoint ++ "/")) return error.InvalidFixtureCalendarRoute;
        const tail = route[(endpoint ++ "/").len..];
        if (mem.endsWith(u8, tail, "/instances")) return self.instances(arena, tail[0 .. tail.len - "/instances".len]);
        if (mem.eql(u8, method, "GET")) {
            const index = (try self.find(arena, tail)) orelse return .{ .status = 404, .body = "" };
            return json(arena, Value{ .object = try object(arena, &self.records[index]) }, 200);
        }
        return self.mutate(arena, tail, method, path, match, raw);
    }
};
