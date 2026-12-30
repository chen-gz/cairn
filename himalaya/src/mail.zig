const std = @import("std");
const mime = @import("mime.zig");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const max_message_bytes = 64 * 1024 * 1024;

/// Content names are exactly BLAKE3 / lowercase RFC 4648 base32, no padding.
pub fn hash(bytes: []const u8) [52]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &digest, .{});
    const alphabet = "abcdefghijklmnopqrstuvwxyz234567";
    var result: [52]u8 = undefined;
    var buffer: u16 = 0;
    var bits: u4 = 0;
    var pos: usize = 0;
    for (digest) |byte| {
        buffer = (buffer << 8) | byte;
        bits += 8;
        while (bits >= 5) {
            bits -= 5;
            result[pos] = alphabet[(buffer >> bits) & 31];
            pos += 1;
        }
    }
    if (bits != 0) result[pos] = alphabet[(buffer << (5 - bits)) & 31];
    return result;
}

pub fn validHash(value: []const u8) bool {
    if (value.len != 52) return false;
    for (value) |byte| if (!(byte >= 'a' and byte <= 'z') and !(byte >= '2' and byte <= '7')) return false;
    return true;
}

const ws = " \t\r\n";

/// Split RFC 5322 mailbox lists while respecting quoted names, quoted local
/// parts, comments, angle addresses, domain literals and group delimiters.
pub fn addresses(arena: Allocator, raw: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    var token: std.ArrayList(u8) = .empty;
    var quoted = false;
    var escaped = false;
    var comments: usize = 0;
    var angle = false;
    var literal = false;
    for (raw) |byte| {
        if (escaped) {
            if (comments == 0) try token.append(arena, byte);
            escaped = false;
            continue;
        }
        if (byte == '\\' and (quoted or comments != 0)) {
            if (comments == 0) try token.append(arena, byte);
            escaped = true;
            continue;
        }
        if (!quoted and !literal and byte == '(') {
            comments += 1;
            continue;
        }
        if (comments != 0) {
            if (byte == ')') comments -= 1;
            continue;
        }
        if (byte == '"' and !literal) quoted = !quoted;
        if (!quoted) {
            switch (byte) {
                '<' => if (!literal) {
                    angle = true;
                },
                '>' => if (!literal) {
                    angle = false;
                },
                '[' => literal = true,
                ']' => literal = false,
                ':' => if (!angle and !literal) {
                    token.clearRetainingCapacity();
                    continue;
                },
                ',', ';' => if (!angle and !literal) {
                    try appendAddress(arena, &result, token.items);
                    token.clearRetainingCapacity();
                    continue;
                },
                else => {},
            }
        }
        try token.append(arena, byte);
    }
    if (quoted or escaped or comments != 0 or angle or literal) return error.InvalidAddress;
    try appendAddress(arena, &result, token.items);
    return result.toOwnedSlice(arena);
}

fn appendAddress(arena: Allocator, list: *std.ArrayList([]const u8), raw: []const u8) !void {
    var address = mem.trim(u8, raw, ws);
    if (address.len == 0) return;
    if (mem.findScalarLast(u8, address, '<')) |start| {
        const end = mem.findScalarPos(u8, address, start + 1, '>') orelse return error.InvalidAddress;
        if (mem.trim(u8, address[end + 1 ..], ws).len != 0) return error.InvalidAddress;
        address = mem.trim(u8, address[start + 1 .. end], ws);
    }
    const at = mem.findScalarLast(u8, address, '@') orelse return error.InvalidAddress;
    if (at == 0 or at + 1 == address.len) return error.InvalidAddress;
    var quoted = false;
    var escaped = false;
    for (address, 0..) |byte, i| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidAddress;
        if (escaped) {
            escaped = false;
            continue;
        }
        if (quoted and byte == '\\') {
            escaped = true;
            continue;
        }
        if (byte == '"' and i < at) {
            quoted = !quoted;
            continue;
        }
        if (!quoted and (byte == ' ' or byte == '<' or byte == '>' or byte == ',' or byte == ';')) return error.InvalidAddress;
        if (!quoted and byte == '@' and i != at) return error.InvalidAddress;
    }
    if (quoted or escaped) return error.InvalidAddress;
    try list.append(arena, try arena.dupe(u8, address));
}

pub const Envelope = struct {
    from: []const u8,
    rcpts: []const []const u8,
    subject: ?[]const u8,
};

pub fn envelope(arena: Allocator, raw: []const u8) !Envelope {
    if (raw.len > max_message_bytes) return error.MessageTooLarge;
    const headers = try mime.parseHeaders(arena, mime.splitHeaderAndBody(raw).headers);
    const from = try addresses(arena, mime.findHeader(headers, "From") orelse return error.MissingSender);
    if (from.len == 0) return error.MissingSender;
    var rcpts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "To", "Cc", "Bcc" }) |name| {
        if (mime.findHeader(headers, name)) |value| try rcpts.appendSlice(arena, try addresses(arena, value));
    }
    if (rcpts.items.len == 0) return error.MissingRecipient;
    return .{ .from = from[0], .rcpts = try rcpts.toOwnedSlice(arena), .subject = if (mime.findHeader(headers, "Subject")) |s| try mime.decodeEncodedWords(arena, s) else null };
}

/// Strip RFC 5322 comments while preserving quoted text.
fn uncomment(arena: Allocator, raw: []const u8) ![]const u8 {
    var clean: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (raw) |byte| {
        if (escaped) {
            if (depth == 0) try clean.append(arena, byte);
            escaped = false;
            continue;
        }
        if (byte == '\\' and (quoted or depth != 0)) {
            if (depth == 0) try clean.append(arena, byte);
            escaped = true;
            continue;
        }
        if (!quoted and byte == '(') {
            depth += 1;
            continue;
        }
        if (depth != 0) {
            if (byte == ')') depth -= 1;
            continue;
        }
        if (byte == '"') quoted = !quoted;
        try clean.append(arena, byte);
    }
    return clean.toOwnedSlice(arena);
}

pub fn messageId(arena: Allocator, raw: []const u8) !?[]const u8 {
    const clean = mem.trim(u8, try uncomment(arena, raw), ws);
    if (mem.findScalar(u8, clean, '<')) |start| {
        const end = mem.findScalarPos(u8, clean, start + 1, '>') orelse return null;
        const id = mem.trim(u8, clean[start + 1 .. end], ws);
        return if (id.len == 0) null else id;
    }
    if (mem.count(u8, clean, "@") != 1 or mem.findAny(u8, clean, ws ++ "<>\"") != null) return null;
    return clean;
}

fn digits(raw: []const u8) ?i32 {
    if (raw.len == 0) return null;
    for (raw) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(i32, raw, 10) catch null;
}

fn daysInMonth(year: i32, month: i32) i32 {
    const days = [_]i32{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return days[@intCast(month - 1)] + @as(i32, if (month == 2 and @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 1 else 0);
}

fn offsetMinutes(zone: []const u8) ?i32 {
    if (zone.len == 5 and (zone[0] == '+' or zone[0] == '-')) {
        const hours = digits(zone[1..3]) orelse return null;
        const minutes = digits(zone[3..5]) orelse return null;
        if (minutes > 59) return null;
        return (hours * 60 + minutes) * @as(i32, if (zone[0] == '-') -1 else 1);
    }
    const names = [_][]const u8{ "UT", "GMT", "EDT", "EST", "CDT", "CST", "MDT", "MST", "PDT", "PST" };
    const offsets = [_]i32{ 0, 0, -4, -5, -5, -6, -6, -7, -7, -8 };
    for (names, offsets) |name, offset| if (std.ascii.eqlIgnoreCase(zone, name)) return offset * 60;
    if (zone.len == 1 and std.ascii.isAlphabetic(zone[0]) and std.ascii.toUpper(zone[0]) != 'J') return 0;
    return null;
}

pub fn dateInstant(arena: Allocator, raw: []const u8) !?[]const u8 {
    const clean = try uncomment(arena, raw);
    const text = if (mem.findScalar(u8, clean, ',')) |comma| clean[comma + 1 ..] else clean;
    var squeezed: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        if (byte == ':') {
            while (squeezed.items.len > 0 and mem.findScalar(u8, ws, squeezed.items[squeezed.items.len - 1]) != null) _ = squeezed.pop();
        } else if (mem.findScalar(u8, ws, byte) != null and squeezed.items.len > 0 and squeezed.items[squeezed.items.len - 1] == ':') continue;
        try squeezed.append(arena, byte);
    }
    var words = mem.tokenizeAny(u8, squeezed.items, ws);
    const day_word = words.next() orelse return null;
    if (day_word.len > 2) return null;
    var day = digits(day_word) orelse return null;
    const month_word = words.next() orelse return null;
    var month: i32 = 0;
    for ([_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }, 1..) |name, index| {
        if (std.ascii.eqlIgnoreCase(name, month_word)) month = @intCast(index);
    }
    if (month == 0) return null;
    const year_word = words.next() orelse return null;
    var year = digits(year_word) orelse return null;
    if (year_word.len < 2) return null;
    if (year_word.len == 2 or year_word.len == 3) year += if (year_word.len == 2 and year < 50) @as(i32, 2000) else 1900;
    if (year < 1900 or year > 9999 or day < 1 or day > daysInMonth(year, month)) return null;
    const clock = words.next() orelse return null;
    if (clock.len != 5 and clock.len != 8) return null;
    if (clock[2] != ':' or (clock.len == 8 and clock[5] != ':')) return null;
    const hour = digits(clock[0..2]) orelse return null;
    const minute = digits(clock[3..5]) orelse return null;
    const second = if (clock.len == 8) digits(clock[6..8]) orelse return null else 0;
    if (hour > 23 or minute > 59 or second > 60) return null;
    const offset = offsetMinutes(words.next() orelse return null) orelse return null;
    if (words.next() != null) return null;
    const utc_minutes = hour * 60 + minute - offset;
    day += @divFloor(utc_minutes, 1440);
    while (day < 1) {
        month -= 1;
        if (month == 0) {
            month = 12;
            year -= 1;
        }
        day += daysInMonth(year, month);
    }
    while (day > daysInMonth(year, month)) {
        day -= daysInMonth(year, month);
        month += 1;
        if (month == 13) {
            month = 1;
            year += 1;
        }
    }
    if (year > 9999) return null;
    const utc_hour = @divFloor(@mod(utc_minutes, 1440), 60);
    const utc_minute = @mod(utc_minutes, 60);
    return try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u32, @intCast(year)),     @as(u32, @intCast(month)),      @as(u32, @intCast(day)),
        @as(u32, @intCast(utc_hour)), @as(u32, @intCast(utc_minute)), @as(u32, @intCast(@min(second, 59))),
    });
}

/// Derive the message's canonical pimdir link key from its headers.
pub fn linkId(arena: Allocator, raw: []const u8) !?[]const u8 {
    const headers = try mime.parseHeaders(arena, mime.splitHeaderAndBody(raw).headers);
    if (mime.findHeader(headers, "Message-ID")) |value| {
        if (try messageId(arena, value)) |id| {
            for ([_][]const u8{ "alt:", "hash:", "dup:", "part:", "file:", "esc:" }) |prefix| {
                if (mem.startsWith(u8, id, prefix)) return try std.fmt.allocPrint(arena, "esc:{s}", .{id});
            }
            return id;
        }
    }
    const date = if (mime.findHeader(headers, "Date")) |value| try dateInstant(arena, value) else null;
    const subject = if (mime.findHeader(headers, "Subject")) |value| try mime.decodeEncodedWords(arena, value) else "";
    const from = if (mime.findHeader(headers, "From")) |value| addresses(arena, value) catch |err| switch (err) {
        error.InvalidAddress => &.{},
        else => return err,
    } else &.{};
    return try std.fmt.allocPrint(arena, "alt:{s}|{s}|{s}", .{ subject, date orelse "", if (from.len > 0) try std.ascii.allocLowerString(arena, from[0]) else "" });
}

pub fn normalizeFlag(raw: []const u8) ![]const u8 {
    const names = [_][]const u8{ "Seen", "Answered", "Flagged", "Draft", "Deleted", "Important", "Junk" };
    const canonical = [_][]const u8{ "\\Seen", "\\Answered", "\\Flagged", "\\Draft", "\\Deleted", "$Important", "$Junk" };
    for (names, canonical) |name, flag| {
        if (std.ascii.eqlIgnoreCase(raw, name) or std.ascii.eqlIgnoreCase(raw, flag)) return flag;
    }
    if (raw.len == 0) return error.InvalidFlag;
    for (raw) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidFlag;
    return raw;
}

pub fn hasFlag(flags: []const []const u8, wanted: []const u8) bool {
    for (flags) |flag| if (mem.eql(u8, flag, wanted)) return true;
    return false;
}

pub fn decodeFlags(arena: Allocator, marks: u64, keywords: []const u8) ![]const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    const known = [_][]const u8{ "\\Seen", "\\Answered", "\\Flagged", "\\Draft", "\\Deleted" };
    for (known, 0..) |name, bit| if ((marks & (@as(u64, 1) << @intCast(bit))) != 0) try flags.append(arena, name);
    var words = mem.tokenizeScalar(u8, keywords, ' ');
    while (words.next()) |word| try flags.append(arena, word);
    return flags.toOwnedSlice(arena);
}

pub fn flagsSorted(arena: Allocator, input: []const []const u8) ![]const []const u8 {
    const normalized = try arena.alloc([]const u8, input.len);
    for (input, 0..) |raw, index| normalized[index] = try normalizeFlag(raw);
    return sortRawFlags(arena, normalized);
}

pub fn sortRawFlags(arena: Allocator, input: []const []const u8) ![]const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    for (input) |flag| {
        if (!hasFlag(flags.items, flag)) try flags.append(arena, flag);
    }
    mem.sortUnstable([]const u8, flags.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return mem.order(u8, a, b) == .lt;
        }
    }.less);
    return flags.toOwnedSlice(arena);
}

test "pimdir hashes and submission envelopes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "From: \"Doe, Jane\" <jane@example.com>\r\nTo: Group: a@example.com, B <b@example.com>;\r\nCc: c@example.com\r\nBcc: d@example.com\r\nSubject: Test\r\n\r\nBody";
    const parsed = try envelope(arena, body);
    try std.testing.expectEqualStrings("jane@example.com", parsed.from);
    try std.testing.expectEqual(@as(usize, 4), parsed.rcpts.len);
    try std.testing.expectEqualStrings("b@example.com", parsed.rcpts[1]);
    try std.testing.expectEqualStrings("alt:Test||jane@example.com", (try linkId(arena, body)).?);
    try std.testing.expectEqualStrings("v4jutopv7gq2nicajxvdnxgjjgn4wjojvxarfn6mtkj4vza7gjra", &hash(""));
    try std.testing.expectEqualStrings("alt:Test|2025-12-31T22:30:00Z|jane@example.com", (try linkId(arena, "From: jane@example.com\r\nSubject: Test\r\nDate: Thu, 1 Jan 2026 00:30:00 +0200\r\n\r\n")).?);
    try std.testing.expectEqualStrings("esc:alt:fake", (try linkId(arena, "Message-ID: (ignored) <alt:fake>\r\n\r\n")).?);
}
