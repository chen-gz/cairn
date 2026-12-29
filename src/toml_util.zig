//! Lightweight TOML reader helpers for Neverest/Himalaya account configs.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const rfc5322 = @import("rfc5322.zig");

fn sanitizeHeaderValue(arena: Allocator, raw: []const u8) ![]u8 {
    return rfc5322.sanitizeHeaderValue(arena, raw);
}

fn stripTomlComment(line: []const u8) []const u8 {
    var in_double = false;
    var in_single = false;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (in_double) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_double = false;
            }
        } else if (in_single) {
            if (c == '\'') {
                in_single = false;
            }
        } else {
            if (c == '"') {
                in_double = true;
            } else if (c == '\'') {
                in_single = true;
            } else if (c == '#') {
                return mem.trimEnd(u8, line[0..i], " \t\r");
            }
        }
    }
    return mem.trimEnd(u8, line, " \t\r");
}

const TomlSliceRem = struct {
    val: []const u8,
    rem: []const u8,
};

fn parseTomlBasicString(arena: Allocator, raw: []const u8) ?TomlSliceRem {
    if (raw.len < 2 or raw[0] != '"') return null;
    var out: std.ArrayList(u8) = .empty;
    var has_escape = false;
    var i: usize = 1;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '"') {
            const val = if (has_escape)
                out.toOwnedSlice(arena) catch return null
            else
                raw[1..i];
            return .{ .val = val, .rem = raw[i + 1 ..] };
        }
        if (c == '\\') {
            if (!has_escape) {
                has_escape = true;
                out.appendSlice(arena, raw[1..i]) catch return null;
            }
            i += 1;
            if (i >= raw.len) return null;
            const esc: u8 = switch (raw[i]) {
                '\\' => '\\',
                '"' => '"',
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => raw[i],
            };
            out.append(arena, esc) catch return null;
        } else if (has_escape) {
            out.append(arena, c) catch return null;
        }
    }
    return null;
}

fn parseTomlLiteralString(raw: []const u8) ?TomlSliceRem {
    if (raw.len < 2 or raw[0] != '\'') return null;
    const end = mem.findScalarPos(u8, raw, 1, '\'') orelse return null;
    return .{ .val = raw[1..end], .rem = raw[end + 1 ..] };
}

fn parseTomlKeySegment(arena: Allocator, raw: []const u8) ?TomlSliceRem {
    const s = mem.trimStart(u8, raw, " \t");
    if (s.len == 0) return null;
    if (s[0] == '"') return parseTomlBasicString(arena, s);
    if (s[0] == '\'') return parseTomlLiteralString(s);
    var len: usize = 0;
    while (len < s.len) : (len += 1) {
        const c = s[len];
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) break;
    }
    if (len == 0) return null;
    return .{ .val = s[0..len], .rem = s[len..] };
}

fn isAccountsSection(arena: Allocator, line: []const u8, account: []const u8) bool {
    if (line.len < 3 or line[0] != '[' or line[line.len - 1] != ']') return false;
    if (line[1] == '[') return false;
    const inner = mem.trim(u8, line[1 .. line.len - 1], " \t");
    const seg1 = parseTomlKeySegment(arena, inner) orelse return false;
    if (!mem.eql(u8, seg1.val, "accounts")) return false;
    const after_dot_ws = mem.trimStart(u8, seg1.rem, " \t");
    if (after_dot_ws.len == 0 or after_dot_ws[0] != '.') return false;
    const seg2 = parseTomlKeySegment(arena, after_dot_ws[1..]) orelse return false;
    if (mem.trim(u8, seg2.rem, " \t").len != 0) return false;
    return mem.eql(u8, seg2.val, account);
}

fn parseTomlStringValue(arena: Allocator, raw: []const u8) ?[]const u8 {
    const clean = mem.trim(u8, stripTomlComment(raw), " \t\r");
    if (clean.len == 0) return null;
    const parsed = if (clean[0] == '"')
        parseTomlBasicString(arena, clean) orelse return null
    else if (clean[0] == '\'')
        parseTomlLiteralString(clean) orelse return null
    else
        return null;
    if (mem.trim(u8, parsed.rem, " \t\r").len != 0) return null;
    return parsed.val;
}

pub fn accountConfigValue(arena: Allocator, toml: []const u8, account: []const u8, table: []const u8, key: []const u8) ?[]const u8 {
    const section_suffix = std.fmt.allocPrint(arena, ".{s}]", .{table}) catch return null;
    const dotted_key = std.fmt.allocPrint(arena, "{s}.{s}", .{ table, key }) catch return null;
    var mode: enum { none, account_section, subtable } = .none;
    var lines = mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, stripTomlComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            mode = .none;
            if (isAccountsSection(arena, line, account)) {
                mode = .account_section;
            } else if (mem.endsWith(u8, line, section_suffix)) {
                const parent = std.fmt.allocPrint(arena, "{s}]", .{line[0 .. line.len - section_suffix.len]}) catch return null;
                if (isAccountsSection(arena, parent, account)) mode = .subtable;
            }
            continue;
        }
        if (mode == .none) continue;
        const eq = mem.findScalar(u8, line, '=') orelse continue;
        const lhs = mem.trim(u8, line[0..eq], " \t");
        if (mem.eql(u8, lhs, if (mode == .subtable) key else dotted_key)) {
            return parseTomlStringValue(arena, line[eq + 1 ..]);
        }
    }
    return null;
}

fn needsRfc5322Quoting(s: []const u8) bool {
    for (s) |c| {
        switch (c) {
            '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '.', '[', ']' => return true,
            else => if ((c < 0x20 and c != '\t') or c == 0x7f) return true,
        }
    }
    return false;
}

fn formatDisplayName(arena: Allocator, dn: []const u8) ![]const u8 {
    if (!needsRfc5322Quoting(dn)) return dn;
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (dn) |c| {
        if (c == '"' or c == '\\') {
            try out.append(arena, '\\');
        }
        try out.append(arena, c);
    }
    try out.append(arena, '"');
    return out.toOwnedSlice(arena);
}

/// Parses `email` and `display-name` for `[accounts.<account>]` from `~/.config/himalaya/config.toml`.
pub fn parseFromFromToml(arena: Allocator, toml: []const u8, account: []const u8) ?[]u8 {
    var in_section = false;
    var email: ?[]const u8 = null;
    var display_name: ?[]const u8 = null;

    var lines = mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, stripTomlComment(raw_line), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            in_section = isAccountsSection(arena, line, account);
            continue;
        }
        if (!in_section) continue;
        const lhs = parseTomlKeySegment(arena, line) orelse continue;
        const after_key = mem.trimStart(u8, lhs.rem, " \t");
        if (after_key.len == 0 or after_key[0] != '=') continue;
        const val = parseTomlStringValue(arena, after_key[1..]) orelse continue;
        if (mem.eql(u8, lhs.val, "email")) {
            email = val;
        } else if (mem.eql(u8, lhs.val, "display-name")) {
            display_name = val;
        }
    }

    const addr = email orelse return null;
    if (display_name) |dn| {
        if (dn.len > 0) {
            const formatted_dn = formatDisplayName(arena, dn) catch return null;
            return std.fmt.allocPrint(arena, "{s} <{s}>", .{ formatted_dn, addr }) catch return null;
        }
    }
    return arena.dupe(u8, addr) catch return null;
}


test "parseFromFromToml supports quoted section keys, inline comments, literal strings, and RFC 5322 display-name quoting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const toml =
        \\# global comment
        \\[accounts."me@example.com"] # primary personal
        \\email = "me@example.com" # login address
        \\display-name = "Doe, John" # comma requires RFC 5322 quoting
        \\
        \\[accounts.'work@example.com'] # literal single-quoted section
        \\email = 'work@example.com' # literal string
        \\"display-name" = "Alice \"Ali\" \\ Team (Ops) #1" # hash inside quotes kept
        \\
        \\[accounts.plain]
        \\email = "plain@example.com"
        \\display-name = "Alice Smith"
        \\
        \\[accounts.plain.backend] # subsection must not leak into accounts.plain
        \\email = "wrong@example.com"
        \\
        \\[accounts."hash#key"]
        \\email = "hash@example.com"
        \\display-name = 'Dr. Jane <Support>' # specials require quoting
    ;

    try std.testing.expectEqualStrings(
        "\"Doe, John\" <me@example.com>",
        parseFromFromToml(arena, toml, "me@example.com").?,
    );
    try std.testing.expectEqualStrings(
        "\"Alice \\\"Ali\\\" \\\\ Team (Ops) #1\" <work@example.com>",
        parseFromFromToml(arena, toml, "work@example.com").?,
    );
    try std.testing.expectEqualStrings(
        "Alice Smith <plain@example.com>",
        parseFromFromToml(arena, toml, "plain").?,
    );
    try std.testing.expectEqualStrings(
        "\"Dr. Jane <Support>\" <hash@example.com>",
        parseFromFromToml(arena, toml, "hash#key").?,
    );
    try std.testing.expect(parseFromFromToml(arena, toml, "plain.backend") == null);
}
