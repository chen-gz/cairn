//! Mutable Microsoft Graph calendar behind the private test HTTPS proxy.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Reply = @import("fake_graph_native.zig").Reply;
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const root = "/v1.0/me";
const events = root ++ "/events/";
const collection = root ++ "/calendars/fixture/events";
const stash_id = "String {c8e5e5cf-3f6c-4f0a-9d4e-52f1e7b2a9d3} Name pimalaya-ical";

const Record = struct {
    bytes: [65536]u8 = undefined,
    len: usize = 0,
    revision: u32 = 0,
    removed: bool = false,
    inherits_attendees: bool = true,
};

pub const State = struct {
    records: [16]Record = @splat(.{}),
    count: usize = 0,
    master_count: u32 = 0,
    creates: std.atomic.Value(u32) = .init(0),
    updates: std.atomic.Value(u32) = .init(0),
    instance_updates: std.atomic.Value(u32) = .init(0),
    cancellations: std.atomic.Value(u32) = .init(0),
    removes: std.atomic.Value(u32) = .init(0),
    invites: std.atomic.Value(u32) = .init(0),
    quiet_created: std.atomic.Value(bool) = .init(false),
    preserved: std.atomic.Value(bool) = .init(false),
    lost_create: std.atomic.Value(bool) = .init(false),
    lost_update: std.atomic.Value(bool) = .init(false),
    lost_override: std.atomic.Value(bool) = .init(false),
    race: std.atomic.Value(bool) = .init(false),
    external_instance_edit: std.atomic.Value(bool) = .init(false),
    omit_etag: std.atomic.Value(bool) = .init(false),

    fn rawObject(arena: Allocator, bytes: []const u8) !Object {
        return (try std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always })).object;
    }

    fn json(arena: Allocator, value: anytype, status: u16) !Reply {
        return .{ .body = try std.json.Stringify.valueAlloc(arena, value, .{}), .status = status };
    }

    fn read(arena: Allocator, record: *const Record) !Object {
        return rawObject(arena, record.bytes[0..record.len]);
    }

    fn save(arena: Allocator, record: *Record, object: Object) !void {
        const bytes = try std.json.Stringify.valueAlloc(arena, Value{ .object = object }, .{});
        if (bytes.len > record.bytes.len) return error.FixtureEventTooLarge;
        @memcpy(record.bytes[0..bytes.len], bytes);
        record.len = bytes.len;
    }

    fn str(object: Object, name: []const u8) []const u8 {
        const value = object.get(name) orelse return "";
        return if (value == .string) value.string else "";
    }

    fn stamp(self: *State, arena: Allocator, object: *Object, revision: u32) !void {
        const key = try std.fmt.allocPrint(arena, "rev-{d}", .{revision});
        try object.put(arena, "changeKey", .{ .string = key });
        if (self.omit_etag.load(.acquire)) {
            _ = object.orderedRemove("@odata.etag");
        } else try object.put(arena, "@odata.etag", .{ .string = try std.fmt.allocPrint(arena, "W/\"{s}\"", .{key}) });
        try object.put(arena, "lastModifiedDateTime", .{ .string = "2026-12-30T12:00:00Z" });
    }

    fn find(self: *State, arena: Allocator, id: []const u8) !?usize {
        for (self.records[0..self.count], 0..) |*record, index| if (mem.eql(u8, str(try read(arena, record), "id"), id)) return index;
        return null;
    }

    fn add(self: *State, arena: Allocator, object: Object, revision: u32) !usize {
        if (self.count == self.records.len) return error.TooManyFixtureEvents;
        const index = self.count;
        self.count += 1;
        self.records[index].revision = revision;
        try save(arena, &self.records[index], object);
        return index;
    }

    fn hasAttendees(object: Object) bool {
        const value = object.get("attendees") orelse return false;
        return value == .array and value.array.items.len != 0;
    }

    fn eventStash(object: Object) ?[]const u8 {
        const properties = object.get("singleValueExtendedProperties") orelse return null;
        if (properties != .array) return null;
        for (properties.array.items) |entry| {
            if (entry != .object) continue;
            if (mem.eql(u8, str(entry.object, "id"), stash_id)) return str(entry.object, "value");
        }
        return null;
    }

    fn create(self: *State, arena: Allocator, raw: []const u8) !Reply {
        var object = try rawObject(arena, raw);
        if (object.contains("id") or object.contains("organizer") or object.contains("iCalUId") or object.contains("changeKey")) return error.WroteReadOnlyGraphField;
        const stash = eventStash(object) orelse return error.NoGraphCalendarStash;
        if (str(object, "transactionId").len != 16 or mem.find(u8, stash, "X-CAIRN-CREATE-ID:") == null) return error.NoGraphCalendarCreationKey;
        if (mem.find(u8, stash, "X-CAIRN-QUIET:TRUE") != null) {
            if (hasAttendees(object)) return error.PrematureGraphInvitation;
            self.quiet_created.store(true, .release);
        }
        self.master_count += 1;
        const id = try std.fmt.allocPrint(arena, "graph-event-{d}", .{self.master_count});
        try object.put(arena, "id", .{ .string = id });
        try object.put(arena, "iCalUId", .{ .string = try std.fmt.allocPrint(arena, "opaque-{s}", .{id}) });
        try object.put(arena, "organizer", .{ .object = try rawObject(arena, "{\"emailAddress\":{\"address\":\"fixture@example.invalid\"}}") });
        const recurrence = object.get("recurrence");
        try object.put(arena, "type", .{ .string = if (recurrence != null and recurrence.? == .object) "seriesMaster" else "singleInstance" });
        if (!object.contains("showAs")) try object.put(arena, "showAs", .{ .string = "busy" });
        if (!object.contains("sensitivity")) try object.put(arena, "sensitivity", .{ .string = "normal" });
        if (!object.contains("importance")) try object.put(arena, "importance", .{ .string = "normal" });
        const properties = object.getPtr("singleValueExtendedProperties").?;
        try properties.array.append(.{ .object = try rawObject(arena, "{\"id\":\"unrelated-application\",\"value\":\"preserved\"}") });
        try self.stamp(arena, &object, 1);
        _ = try self.add(arena, object, 1);
        _ = self.creates.fetchAdd(1, .release);
        if (hasAttendees(object)) _ = self.invites.fetchAdd(1, .release);
        if (self.lost_create.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        return json(arena, Value{ .object = object }, 201);
    }

    fn list(self: *State, arena: Allocator) !Reply {
        var rows: std.ArrayList(Value) = .empty;
        for (self.records[0..self.count]) |*record| {
            if (record.removed) continue;
            const object = try read(arena, record);
            if (str(object, "seriesMasterId").len != 0) continue;
            try rows.append(arena, .{ .object = object });
        }
        return json(arena, .{ .value = rows.items }, 200);
    }

    fn generated(self: *State, arena: Allocator, master_id: []const u8, day: u8) !?Object {
        const id = try std.fmt.allocPrint(arena, "{s}-d{d}", .{ master_id, day });
        if (try self.find(arena, id)) |i| {
            if (self.records[i].removed) return null;
            var value = try read(arena, &self.records[i]);
            if (self.external_instance_edit.swap(false, .acq_rel)) {
                self.records[i].revision += 1;
                try value.put(arena, "subject", .{ .string = "Independent instance edit" });
                try self.stamp(arena, &value, self.records[i].revision);
                try save(arena, &self.records[i], value);
            }
            return value;
        }
        const master_index = (try self.find(arena, master_id)) orelse return null;
        if (self.records[master_index].removed) return null;
        var value = try read(arena, &self.records[master_index]);
        if (!mem.eql(u8, str(value, "type"), "seriesMaster")) return null;
        const date = try std.fmt.allocPrint(arena, "2026-12-{d}", .{day});
        if (value.get("cancelledOccurrences")) |cancelled| for (cancelled.array.items) |entry| {
            if (entry == .string and mem.endsWith(u8, entry.string, date)) return null;
        };
        const start = try std.fmt.allocPrint(arena, "{s}T13:00:00", .{date});
        const end = try std.fmt.allocPrint(arena, "{s}T13:30:00", .{date});
        var start_value: Object = .{};
        try start_value.put(arena, "dateTime", .{ .string = start });
        try start_value.put(arena, "timeZone", .{ .string = "UTC" });
        var end_value: Object = .{};
        try end_value.put(arena, "dateTime", .{ .string = end });
        try end_value.put(arena, "timeZone", .{ .string = "UTC" });
        try value.put(arena, "id", .{ .string = id });
        try value.put(arena, "type", .{ .string = "occurrence" });
        try value.put(arena, "seriesMasterId", .{ .string = master_id });
        try value.put(arena, "originalStart", .{ .string = try std.fmt.allocPrint(arena, "{s}Z", .{start}) });
        try value.put(arena, "start", .{ .object = start_value });
        try value.put(arena, "end", .{ .object = end_value });
        _ = value.orderedRemove("recurrence");
        _ = value.orderedRemove("singleValueExtendedProperties");
        _ = value.orderedRemove("transactionId");
        _ = value.orderedRemove("cancelledOccurrences");
        try self.stamp(arena, &value, 0);
        return value;
    }

    fn instances(self: *State, arena: Allocator, id: []const u8) !Reply {
        var rows: std.ArrayList(Value) = .empty;
        for ([_]u8{ 28, 29 }) |day| if (try self.generated(arena, id, day)) |value| try rows.append(arena, .{ .object = value });
        return json(arena, .{ .value = rows.items }, 200);
    }

    fn generatedById(self: *State, arena: Allocator, id: []const u8) !?Object {
        const dash = mem.find(u8, id, "-d") orelse return null;
        const day = std.fmt.parseInt(u8, id[dash + 2 ..], 10) catch return null;
        if (day != 28 and day != 29) return null;
        return self.generated(arena, id[0..dash], day);
    }

    fn updateStash(self: *State, object: *Object, patch: Value) !void {
        if (patch != .array or patch.array.items.len != 1 or !mem.eql(u8, str(patch.array.items[0].object, "id"), stash_id)) return error.OverwroteUnrelatedGraphProperties;
        const properties = object.getPtr("singleValueExtendedProperties") orelse return error.MissingGraphCalendarStash;
        for (properties.array.items) |*entry| {
            if (mem.eql(u8, str(entry.object, "id"), stash_id)) entry.* = patch.array.items[0];
            if (mem.eql(u8, str(entry.object, "id"), "unrelated-application") and mem.eql(u8, str(entry.object, "value"), "preserved")) self.preserved.store(true, .release);
        }
    }

    fn cancelInstance(self: *State, arena: Allocator, value: Object) !void {
        const id = str(value, "seriesMasterId");
        const master_index = (try self.find(arena, id)) orelse return error.UnknownGraphSeries;
        const record = &self.records[master_index];
        var master = try read(arena, record);
        const original = str(value, "originalStart");
        if (original.len < 10) return error.InvalidFixtureOriginal;
        const marker = try std.fmt.allocPrint(arena, "OID.{s}", .{original[0..10]});
        if (!master.contains("cancelledOccurrences")) try master.put(arena, "cancelledOccurrences", try std.json.parseFromSliceLeaky(Value, arena, "[]", .{}));
        try master.getPtr("cancelledOccurrences").?.array.append(.{ .string = marker });
        record.revision += 1;
        try self.stamp(arena, &master, record.revision);
        try save(arena, record, master);
    }

    fn propagateAttendees(self: *State, arena: Allocator, master: Object, attendees: Value) !void {
        const id = str(master, "id");
        for (self.records[0..self.count]) |*record| {
            if (record.removed or !record.inherits_attendees) continue;
            var value = try read(arena, record);
            if (!mem.eql(u8, str(value, "seriesMasterId"), id)) continue;
            try value.put(arena, "attendees", attendees);
            record.revision += 1;
            try self.stamp(arena, &value, record.revision);
            try save(arena, record, value);
        }
    }

    fn mutate(self: *State, arena: Allocator, id: []const u8, method: []const u8, match: ?[]const u8, raw: []const u8) !Reply {
        var index = try self.find(arena, id);
        var value: Object = undefined;
        var revision: u32 = 0;
        if (index) |i| {
            if (self.records[i].removed) return .{ .status = 404, .body = "" };
            value = try read(arena, &self.records[i]);
            revision = self.records[i].revision;
        } else value = (try self.generatedById(arena, id)) orelse return .{ .status = 404, .body = "" };
        const instance = str(value, "seriesMasterId").len != 0;
        if (!instance and self.race.swap(false, .acq_rel)) {
            const i = index orelse return error.InvalidFixtureEvent;
            revision += 1;
            self.records[i].revision = revision;
            try value.put(arena, "subject", .{ .string = "Independent Graph event edit" });
            try self.stamp(arena, &value, revision);
            try save(arena, &self.records[i], value);
        }
        if (!self.omit_etag.load(.acquire) and !mem.eql(u8, match orelse "", str(value, "@odata.etag"))) return .{ .status = 412, .body = "" };
        if (mem.eql(u8, method, "DELETE")) {
            if (instance) {
                try self.cancelInstance(arena, value);
                _ = self.cancellations.fetchAdd(1, .release);
            } else _ = self.removes.fetchAdd(1, .release);
            if (index) |i| self.records[i].removed = true;
            return .{ .status = 204, .body = "" };
        }
        const patch = try rawObject(arena, raw);
        if (patch.contains("organizer") or patch.contains("iCalUId") or patch.contains("originalStart") or patch.contains("transactionId")) return error.WroteReadOnlyGraphField;
        if (patch.get("singleValueExtendedProperties")) |properties| {
            if (instance) return error.WroteGraphInstanceStash;
            try self.updateStash(&value, properties);
        }
        for (patch.keys(), patch.values()) |name, item| if (!mem.eql(u8, name, "singleValueExtendedProperties")) try value.put(arena, name, item);
        revision += 1;
        if (instance) try value.put(arena, "type", .{ .string = "exception" });
        try self.stamp(arena, &value, revision);
        if (index == null) index = try self.add(arena, value, revision);
        self.records[index.?].revision = revision;
        try save(arena, &self.records[index.?], value);
        if (instance) {
            if (patch.contains("attendees")) {
                self.records[index.?].inherits_attendees = false;
                if (hasAttendees(value)) _ = self.invites.fetchAdd(1, .release);
            }
            _ = self.instance_updates.fetchAdd(1, .release);
            if (self.lost_override.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        } else {
            _ = self.updates.fetchAdd(1, .release);
            if (patch.get("attendees")) |attendees| {
                if (hasAttendees(value)) _ = self.invites.fetchAdd(1, .release);
                try self.propagateAttendees(arena, value, attendees);
            }
            if (self.lost_update.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
        }
        return json(arena, Value{ .object = value }, 200);
    }

    pub fn respond(self: *State, arena: Allocator, method: []const u8, path: []const u8, match: ?[]const u8, raw: []const u8) !Reply {
        const route = path[0 .. mem.findScalar(u8, path, '?') orelse path.len];
        if (mem.eql(u8, route, root ++ "/calendars")) return json(arena, .{ .value = &.{.{ .id = "fixture", .name = "Fixture calendar", .isDefaultCalendar = true }} }, 200);
        if (mem.eql(u8, route, collection)) {
            if (mem.eql(u8, method, "GET")) return self.list(arena);
            if (mem.eql(u8, method, "POST")) return self.create(arena, raw);
        }
        if (!mem.startsWith(u8, route, events)) return error.InvalidGraphCalendarRoute;
        const id = route[events.len..];
        if (mem.endsWith(u8, id, "/instances")) return self.instances(arena, id[0 .. id.len - "/instances".len]);
        if (mem.eql(u8, method, "GET")) {
            if (try self.find(arena, id)) |index| {
                if (self.records[index].removed) return .{ .status = 404, .body = "" };
                var value = try read(arena, &self.records[index]);
                if (self.omit_etag.load(.acquire)) _ = value.orderedRemove("@odata.etag");
                return json(arena, Value{ .object = value }, 200);
            }
            if (try self.generatedById(arena, id)) |value| return json(arena, Value{ .object = value }, 200);
            return .{ .status = 404, .body = "" };
        }
        return self.mutate(arena, id, method, match, raw);
    }
};
