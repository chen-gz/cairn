//! Reverse contact projections and lossless vCard stash support.
const std = @import("std");
const format = @import("pim_format.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;

const creation_property = "X-CAIRN-CREATE-ID";
const overlay_property = "X-CAIRN-ORIGINAL-LINE";

pub const Entry = struct {
    raw: []const u8,
    line: format.ContentLine,
    used: bool = false,

    pub fn text(self: Entry, arena: Allocator) ![]const u8 {
        return format.unescape(arena, self.line.value);
    }

    pub fn parts(self: Entry, arena: Allocator, n: usize) ![][]const u8 {
        const raw = try format.splitUnescaped(arena, self.line.value, ';');
        const result = try arena.alloc([]const u8, n);
        for (result, 0..) |*part, i| part.* = if (i < raw.len) try format.unescape(arena, raw[i]) else "";
        return result;
    }

    pub fn hasType(self: Entry, name: []const u8) bool {
        var it = mem.splitScalar(u8, self.line.param("TYPE") orelse "", ',');
        while (it.next()) |part| if (std.ascii.eqlIgnoreCase(part, name)) return true;
        return false;
    }

    pub fn kind(self: Entry, phone: bool) ?[]const u8 {
        if (phone and (self.hasType("cell") or self.hasType("mobile"))) return "mobile";
        if (self.hasType("home")) return "home";
        if (self.hasType("work")) return "work";
        return null;
    }
};

pub const Card = struct {
    arena: Allocator,
    entries: []Entry,

    pub fn parse(arena: Allocator, body: []const u8) !Card {
        const components = try format.components(arena, body);
        if (components.len != 1 or !std.ascii.eqlIgnoreCase(components[0].name, "VCARD")) return error.InvalidPimDocument;
        var entries: std.ArrayList(Entry) = .empty;
        for (try format.unfold(arena, body)) |raw| {
            const line = format.ContentLine.parse(raw) orelse continue;
            if (line.is("BEGIN") or line.is("END") or line.is("VERSION") or line.is(creation_property) or line.is(overlay_property)) continue;
            try entries.append(arena, .{ .raw = raw, .line = line });
        }
        return .{ .arena = arena, .entries = entries.items };
    }

    pub fn take(self: Card, name: []const u8) ?Entry {
        for (self.entries) |*entry| {
            if (entry.used or !entry.line.is(name)) continue;
            entry.used = true;
            return entry.*;
        }
        return null;
    }

    pub fn text(self: Card, name: []const u8) !?[]const u8 {
        return if (self.take(name)) |entry| try entry.text(self.arena) else null;
    }

    pub fn parts(self: Card, name: []const u8, n: usize) ![][]const u8 {
        if (self.take(name)) |entry| return entry.parts(self.arena, n);
        const result = try self.arena.alloc([]const u8, n);
        @memset(result, "");
        return result;
    }

    /// Store unmapped properties and attach original parameters/formatting to
    /// the exact projected line. An external edit of that line invalidates
    /// its overlay, so an old stashed value cannot mask a newer server value.
    pub fn stash(self: Card, projected: []const u8, creation_key: ?[]const u8) ![]const u8 {
        const arena = self.arena;
        const lines = try format.unfold(arena, projected);
        const claimed = try arena.alloc(bool, lines.len);
        @memset(claimed, false);
        var result: std.ArrayList([]const u8) = .empty;
        for (self.entries) |entry| {
            if (!entry.used or entry.line.is("UID")) {
                try result.append(arena, entry.raw);
                continue;
            }
            var exact: ?usize = null;
            var same_value: ?usize = null;
            var single: ?usize = null;
            var count: usize = 0;
            const value = try entry.text(arena);
            for (lines, 0..) |raw, i| {
                if (claimed[i]) continue;
                const line = format.ContentLine.parse(raw) orelse continue;
                if (!line.is(entry.line.name)) continue;
                if (mem.eql(u8, raw, entry.raw)) {
                    exact = i;
                    break;
                }
                if (same_value == null and mem.eql(u8, value, try format.unescape(arena, line.value))) same_value = i;
                single = i;
                count += 1;
            }
            const index = exact orelse same_value orelse (if (count == 1) single else null) orelse {
                try result.append(arena, entry.raw);
                continue;
            };
            claimed[index] = true;
            if (mem.eql(u8, entry.raw, lines[index])) continue;
            const encoder = std.base64.standard.Encoder;
            const target_buf = try arena.alloc(u8, encoder.calcSize(lines[index].len));
            const original_buf = try arena.alloc(u8, encoder.calcSize(entry.raw.len));
            try result.append(arena, try std.fmt.allocPrint(arena, overlay_property ++ ":{s}.{s}", .{ encoder.encode(target_buf, lines[index]), encoder.encode(original_buf, entry.raw) }));
        }
        if (creation_key) |key| try result.append(arena, try std.fmt.allocPrint(arena, creation_property ++ ":{s}", .{key}));
        return mem.join(arena, "\n", result.items);
    }
};

pub fn creationKey(arena: Allocator, stash: []const u8) !?[]const u8 {
    for (try format.unfold(arena, stash)) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(creation_property) or line.value.len != 16) continue;
        for (line.value) |b| if (!std.ascii.isHex(b) or std.ascii.isUpper(b)) return null;
        return line.value;
    }
    return null;
}

fn decode(arena: Allocator, encoded: []const u8) !?[]const u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return null;
    const result = try arena.alloc(u8, size);
    decoder.decode(result, encoded) catch return null;
    if (mem.findAny(u8, result, "\r\n\x00") != null) return null;
    return result;
}

pub fn restore(arena: Allocator, body: []const u8) ![]const u8 {
    const lines = try format.unfold(arena, body);
    const Overlay = struct { target: []const u8, original: []const u8, used: bool = false };
    var overlays: std.ArrayList(Overlay) = .empty;
    for (lines) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (!line.is(overlay_property)) continue;
        const dot = mem.findScalar(u8, line.value, '.') orelse continue;
        const target = (try decode(arena, line.value[0..dot])) orelse continue;
        const original = (try decode(arena, line.value[dot + 1 ..])) orelse continue;
        const t = format.ContentLine.parse(target) orelse continue;
        const o = format.ContentLine.parse(original) orelse continue;
        if (!t.is(o.name) or t.is("BEGIN") or t.is("END") or t.is("VERSION") or t.is("UID") or t.is(creation_property) or t.is(overlay_property)) continue;
        try overlays.append(arena, .{ .target = target, .original = original });
    }
    var doc: format.Document = .{ .arena = arena };
    for (lines) |raw| {
        const line = format.ContentLine.parse(raw) orelse continue;
        if (line.is(creation_property) or line.is(overlay_property)) continue;
        for (overlays.items) |*overlay| {
            if (overlay.used or !mem.eql(u8, overlay.target, raw)) continue;
            overlay.used = true;
            try doc.line(overlay.original);
            break;
        } else try doc.line(raw);
    }
    return doc.finish();
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return mem.order(u8, a, b) == .lt;
}

pub fn equivalent(arena: Allocator, expected: []const u8, observed: []const u8) !bool {
    const left = try arena.dupe([]const u8, try format.unfold(arena, expected));
    const right = try arena.dupe([]const u8, try format.unfold(arena, observed));
    if (left.len != right.len) return false;
    std.mem.sort([]const u8, left, {}, less);
    std.mem.sort([]const u8, right, {}, less);
    for (left, right) |a, b| if (!mem.eql(u8, a, b)) return false;
    return true;
}

test "contact stash preserves parameters and does not conceal a remote edit" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const body = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:test\r\nFN:Alice\r\nEMAIL;TYPE=home:alice@example.test\r\nX-FIXTURE:preserved\r\nEND:VCARD\r\n";
    const card = try Card.parse(a, body);
    _ = card.take("FN");
    _ = card.take("EMAIL");
    const canonical = "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:id\r\nFN:Alice\r\nEMAIL:alice@example.test\r\nEND:VCARD\r\n";
    const stash = try card.stash(canonical, "1234567890abcdef");
    try std.testing.expectEqualStrings("1234567890abcdef", (try creationKey(a, stash)).?);
    const with_stash = try std.fmt.allocPrint(a, "BEGIN:VCARD\nVERSION:4.0\nFN:Alice\nEMAIL:alice@example.test\n{s}\nEND:VCARD\n", .{stash});
    try std.testing.expect(try equivalent(a, body, try restore(a, with_stash)));
    const changed = try std.fmt.allocPrint(a, "BEGIN:VCARD\nVERSION:4.0\nFN:Alice\nEMAIL:bob@example.test\n{s}\nEND:VCARD\n", .{stash});
    const actual = try restore(a, changed);
    try std.testing.expect(mem.find(u8, actual, "EMAIL:bob@example.test") != null);
    try std.testing.expect(mem.find(u8, actual, "alice@example.test") == null);
}
