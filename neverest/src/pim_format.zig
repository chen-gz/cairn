//! vCard and iCalendar content lines, identity and storage-v1 summaries.
//! The original bytes are retained by the owner; this parser supplies the
//! common local representation for Graph, Google and DAV connectors.
const std = @import("std");
const time = @import("pim_time.zig");
const unicode = @import("unicode_lower.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const ContentLine = struct {
    head: []const u8,
    name: []const u8,
    value: []const u8,

    pub fn parse(raw: []const u8) ?ContentLine {
        const colon = unquotedSeparator(raw, ':') orelse return null;
        const head = raw[0..colon];
        const property = head[0 .. unquotedSeparator(head, ';') orelse head.len];
        const name = mem.trim(u8, if (mem.findScalarLast(u8, property, '.')) |dot| property[dot + 1 ..] else property, " \t");
        if (name.len == 0) return null;
        return .{ .head = head, .name = name, .value = raw[colon + 1 ..] };
    }

    pub fn is(self: ContentLine, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.name, name);
    }

    pub fn param(self: ContentLine, name: []const u8) ?[]const u8 {
        var rest = self.head;
        const semicolon = unquotedSeparator(rest, ';') orelse return null;
        rest = rest[semicolon + 1 ..];
        while (rest.len != 0) {
            const end = unquotedSeparator(rest, ';') orelse rest.len;
            const part = rest[0..end];
            rest = if (end < rest.len) rest[end + 1 ..] else "";
            const eq = mem.findScalar(u8, part, '=') orelse continue;
            if (!std.ascii.eqlIgnoreCase(mem.trim(u8, part[0..eq], " \t"), name)) continue;
            return mem.trim(u8, mem.trim(u8, part[eq + 1 ..], " \t"), "\"");
        }
        return null;
    }
};

fn unquotedSeparator(value: []const u8, separator: u8) ?usize {
    var quoted = false;
    for (value, 0..) |byte, index| {
        if (byte == '"') quoted = !quoted else if (!quoted and byte == separator) return index;
    }
    return null;
}

pub fn splitUnescaped(arena: Allocator, text: []const u8, separator: u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var escaped = false;
    for (text, 0..) |byte, index| {
        if (escaped) {
            escaped = false;
        } else if (byte == '\\') {
            escaped = true;
        } else if (byte == separator) {
            try result.append(arena, text[start..index]);
            start = index + 1;
        }
    }
    try result.append(arena, text[start..]);
    return result.toOwnedSlice(arena);
}

pub fn lossyUtf8(arena: Allocator, raw: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    var result: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < raw.len) {
        const count = std.unicode.utf8ByteSequenceLength(raw[index]) catch 0;
        if (count != 0 and index + count <= raw.len and std.unicode.utf8ValidateSlice(raw[index..][0..count])) {
            try result.appendSlice(arena, raw[index..][0..count]);
            index += count;
        } else {
            try result.appendSlice(arena, "\xef\xbf\xbd");
            index += 1;
        }
    }
    return result.toOwnedSlice(arena);
}

/// A leading space or tab is removed together with the preceding CRLF.
/// Logical lines may contain a folded UTF-8 codepoint, so validation
/// occurs after unfolding.
pub fn unfold(arena: Allocator, raw: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var active = false;
    var physical = mem.splitScalar(u8, raw, '\n');
    while (physical.next()) |piece| {
        const line = mem.trimEnd(u8, piece, "\r");
        if (active and line.len > 0 and (line[0] == ' ' or line[0] == '\t')) {
            try current.appendSlice(arena, line[1..]);
        } else {
            if (active) {
                const owned = try current.toOwnedSlice(arena);
                try lines.append(arena, try lossyUtf8(arena, owned));
            }
            try current.appendSlice(arena, line);
            active = true;
        }
    }
    if (active) {
        const owned = try current.toOwnedSlice(arena);
        try lines.append(arena, try lossyUtf8(arena, owned));
    }
    return lines.toOwnedSlice(arena);
}

pub fn unescape(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.findScalar(u8, raw, '\\') == null) return raw;
    var result: std.ArrayList(u8) = .empty;
    var escaped = false;
    for (raw) |byte| {
        if (escaped) {
            try result.append(arena, if (byte == 'n' or byte == 'N') '\n' else byte);
            escaped = false;
        } else if (byte == '\\') {
            escaped = true;
        } else try result.append(arena, byte);
    }
    if (escaped) try result.append(arena, '\\');
    return result.toOwnedSlice(arena);
}

pub fn decodeParameter(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.findScalar(u8, raw, '^') == null) return raw;
    var result: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        if (raw[index] == '^' and index + 1 < raw.len) {
            const decoded: ?u8 = switch (raw[index + 1]) {
                '^' => '^',
                '\'' => '"',
                'n', 'N' => '\n',
                else => null,
            };
            if (decoded) |byte| {
                try result.append(arena, byte);
                index += 1;
                continue;
            }
        }
        try result.append(arena, raw[index]);
    }
    return result.toOwnedSlice(arena);
}

pub fn escape(arena: Allocator, raw: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        switch (raw[i]) {
            '\r' => {
                try result.appendSlice(arena, "\\n");
                if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            },
            '\n' => try result.appendSlice(arena, "\\n"),
            '\\', ';', ',' => {
                try result.append(arena, '\\');
                try result.append(arena, raw[i]);
            },
            0 => try result.appendSlice(arena, "\xef\xbf\xbd"),
            else => try result.append(arena, raw[i]),
        }
    }
    return result.toOwnedSlice(arena);
}

pub const Document = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn line(self: *Document, raw_line: []const u8) !void {
        if (mem.findAny(u8, raw_line, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(raw_line)) return error.InvalidPimLine;
        var start: usize = 0;
        var width: usize = 75;
        while (raw_line.len - start > width) {
            var end = start + width;
            while ((raw_line[end] & 0xc0) == 0x80) end -= 1;
            try self.bytes.appendSlice(self.arena, raw_line[start..end]);
            try self.bytes.appendSlice(self.arena, "\r\n ");
            start = end;
            width = 74;
        }
        try self.bytes.appendSlice(self.arena, raw_line[start..]);
        try self.bytes.appendSlice(self.arena, "\r\n");
    }

    pub fn raw(self: *Document, name: []const u8, value: []const u8) !void {
        try self.line(try std.fmt.allocPrint(self.arena, "{s}:{s}", .{ name, value }));
    }

    pub fn text(self: *Document, name: []const u8, value: []const u8) !void {
        try self.raw(name, try escape(self.arena, value));
    }

    pub fn optionalText(self: *Document, name: []const u8, value: ?[]const u8) !void {
        if (value) |text_value| {
            if (text_value.len != 0) try self.text(name, text_value);
        }
    }

    pub fn structured(self: *Document, name: []const u8, values: []const []const u8, separator: []const u8) !void {
        const escaped = try self.arena.alloc([]const u8, values.len);
        for (values, escaped) |component, *out| out.* = try escape(self.arena, component);
        try self.raw(name, try mem.join(self.arena, separator, escaped));
    }

    pub fn finish(self: *Document) ![]const u8 {
        return self.bytes.toOwnedSlice(self.arena);
    }
};

fn named(value: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.ascii.eqlIgnoreCase(value, choice)) return true;
    return false;
}

/// Restore provider-side stashed content lines, including complete allowed
/// subcomponents. An incomplete or unexpected block cannot escape the
/// containing event or calendar and change its identity.
pub fn appendRemainder(doc: *Document, lines: []const []const u8, allowed: []const []const u8, excluded: []const []const u8) !void {
    var block: std.ArrayList([]const u8) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    const nested_forbidden: []const []const u8 = &.{ "VCALENDAR", "VEVENT", "VTODO", "VJOURNAL", "VCARD" };
    var valid = false;
    for (lines) |raw_line| {
        const line = ContentLine.parse(raw_line) orelse continue;
        if (line.is("BEGIN")) {
            if (stack.items.len == 0) {
                block.clearRetainingCapacity();
                valid = named(line.value, allowed) or std.ascii.startsWithIgnoreCase(line.value, "X-");
            } else if (named(line.value, nested_forbidden)) valid = false;
            if (stack.items.len >= 64) return error.InvalidPimDocument;
            try stack.append(doc.arena, line.value);
            try block.append(doc.arena, raw_line);
        } else if (stack.items.len != 0) {
            try block.append(doc.arena, raw_line);
            if (!line.is("END")) continue;
            if (!std.ascii.eqlIgnoreCase(stack.pop().?, line.value)) valid = false;
            if (stack.items.len == 0 and valid) {
                for (block.items) |member| try doc.line(member);
            }
        } else if (!line.is("END") and !named(line.name, excluded)) {
            try doc.line(raw_line);
        }
    }
}

pub const Component = struct {
    name: []const u8,
    parent: ?usize,
    properties: std.ArrayList(ContentLine) = .empty,

    pub fn first(self: Component, name: []const u8) ?ContentLine {
        for (self.properties.items) |line| if (line.is(name)) return line;
        return null;
    }

    pub fn value(self: Component, name: []const u8) ?[]const u8 {
        return (self.first(name) orelse return null).value;
    }

    pub fn text(self: Component, arena: Allocator, name: []const u8) !?[]const u8 {
        return try unescape(arena, self.value(name) orelse return null);
    }
};

pub fn components(arena: Allocator, raw: []const u8) ![]const Component {
    const lines = try unfold(arena, raw);
    var result: std.ArrayList(Component) = .empty;
    var stack: std.ArrayList(usize) = .empty;
    for (lines) |raw_line| {
        const line = ContentLine.parse(raw_line) orelse continue;
        if (line.is("BEGIN")) {
            if (stack.items.len >= 64) return error.InvalidPimDocument;
            try result.append(arena, .{ .name = line.value, .parent = if (stack.items.len == 0) null else stack.items[stack.items.len - 1] });
            try stack.append(arena, result.items.len - 1);
        } else if (line.is("END")) {
            const index = stack.pop() orelse return error.InvalidPimDocument;
            if (!std.ascii.eqlIgnoreCase(result.items[index].name, line.value)) return error.InvalidPimDocument;
        } else if (stack.items.len != 0) {
            try result.items[stack.items[stack.items.len - 1]].properties.append(arena, line);
        }
    }
    if (stack.items.len != 0 or result.items.len == 0) return error.InvalidPimDocument;
    return result.toOwnedSlice(arena);
}

pub const Person = struct {
    role: []const u8,
    address: []const u8,
    name: ?[]const u8 = null,
};

pub const Boundary = struct {
    value: []const u8,
    tzid: ?[]const u8,
    date: bool,

    fn from(line: ContentLine) Boundary {
        return .{ .value = line.value, .tzid = line.param("TZID"), .date = if (line.param("VALUE")) |value| std.ascii.eqlIgnoreCase(value, "DATE") else false };
    }

    pub fn valueType(self: Boundary) []const u8 {
        return if (self.date) "date" else "date-time";
    }
};

pub const Summary = struct {
    component: enum { contact, event, task, journal },
    uid: ?[]const u8 = null,
    title: []const u8 = "",
    org: ?[]const u8 = null,
    card_kind: ?[]const u8 = null,
    location: ?[]const u8 = null,
    dtstart: ?Boundary = null,
    dtend: ?[]const u8 = null,
    recurring: ?bool = null,
    until: ?[]const u8 = null,
    due: ?Boundary = null,
    status: ?[]const u8 = null,
    completed: ?[]const u8 = null,
    percent: ?i64 = null,
    priority: ?i64 = null,
    parent: ?[]const u8 = null,
    mid: ?[]const u8 = null,
    created: ?[]const u8 = null,
    people: []const Person = &.{},
};

pub const Derived = struct {
    link: []const u8,
    sort_key: []const u8 = "",
    summary: ?Summary = null,
};

pub fn linkKey(arena: Allocator, uid: ?[]const u8, body: []const u8) ![]const u8 {
    if (uid) |value| {
        if (mem.trim(u8, value, " \t").len != 0) {
            for ([_][]const u8{ "alt:", "hash:", "dup:", "part:", "file:", "esc:" }) |prefix| {
                if (mem.startsWith(u8, value, prefix)) return std.fmt.allocPrint(arena, "esc:{s}", .{value});
            }
            return value;
        }
    }
    var hash: u64 = 0xcbf29ce484222325;
    for (body) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return std.fmt.allocPrint(arena, "hash:{x:0>16}", .{hash});
}

pub fn canonicalAddress(arena: Allocator, raw: []const u8) ![]const u8 {
    var text = unicode.trim(raw);
    if (mem.findScalar(u8, text, '<')) |start| {
        if (mem.findScalarLast(u8, text, '>')) |end| {
            if (start < end) text = unicode.trim(text[start + 1 .. end]);
        }
    }
    if (std.ascii.startsWithIgnoreCase(text, "mailto:")) text = unicode.trim(text[7..]);
    return unicode.lower(arena, text);
}

pub fn deriveCard(arena: Allocator, raw: []const u8) !Derived {
    const parsed = try components(arena, raw);
    if (!std.ascii.eqlIgnoreCase(parsed[0].name, "VCARD") or parsed[0].parent != null) return error.InvalidPimDocument;
    const card = parsed[0];
    var summary: Summary = .{
        .component = .contact,
        .uid = card.value("UID"),
        .title = (try card.text(arena, "FN")) orelse "",
        .card_kind = if (card.value("KIND")) |kind| try unicode.lower(arena, unicode.trim(kind)) else null,
    };
    if (card.value("ORG")) |org| {
        const parts = try splitUnescaped(arena, org, ';');
        summary.org = try unescape(arena, parts[0]);
    }
    var people: std.ArrayList(Person) = .empty;
    for (card.properties.items) |line| if (line.is("EMAIL")) {
        try people.append(arena, .{ .role = "email", .address = try canonicalAddress(arena, line.value) });
    };
    summary.people = try people.toOwnedSlice(arena);
    return .{
        .link = try linkKey(arena, summary.uid, raw),
        .sort_key = unicode.trim(try unicode.lower(arena, summary.title)),
        .summary = summary,
    };
}

pub fn calendarMaster(parsed: []const Component) ?Component {
    var first: ?Component = null;
    for (parsed) |candidate| {
        const parent = candidate.parent orelse continue;
        if (!std.ascii.eqlIgnoreCase(parsed[parent].name, "VCALENDAR")) continue;
        if (!std.ascii.eqlIgnoreCase(candidate.name, "VEVENT") and !std.ascii.eqlIgnoreCase(candidate.name, "VTODO") and !std.ascii.eqlIgnoreCase(candidate.name, "VJOURNAL")) continue;
        if (candidate.first("RECURRENCE-ID") == null) return candidate;
        if (first == null) first = candidate;
    }
    return first;
}

pub fn deriveCalendar(arena: Allocator, io: Io, raw: []const u8) !Derived {
    const parsed = try components(arena, raw);
    if (!std.ascii.eqlIgnoreCase(parsed[0].name, "VCALENDAR") or parsed[0].parent != null) return error.InvalidPimDocument;
    const master = calendarMaster(parsed) orelse {
        const fallback = for (parsed) |component| {
            if (!std.ascii.eqlIgnoreCase(component.name, "VTIMEZONE") and component.parent == 0) {
                if (component.value("UID")) |uid| break uid;
            }
        } else null;
        return .{ .link = try linkKey(arena, fallback, raw) };
    };
    var summary: Summary = .{
        .component = if (std.ascii.eqlIgnoreCase(master.name, "VEVENT")) .event else if (std.ascii.eqlIgnoreCase(master.name, "VTODO")) .task else .journal,
        .uid = master.value("UID"),
        .title = (try master.text(arena, "SUMMARY")) orelse "",
        .dtstart = if (master.first("DTSTART")) |line| Boundary.from(line) else null,
    };
    var people: std.ArrayList(Person) = .empty;
    for (master.properties.items) |line| {
        const role: []const u8 = if (line.is("ORGANIZER"))
            "organizer"
        else if (line.is("ATTENDEE"))
            "attendee"
        else
            continue;
        if (line.is("ORGANIZER")) {
            var seen = false;
            for (people.items) |person| if (mem.eql(u8, person.role, role)) {
                seen = true;
                break;
            };
            if (seen) continue;
        }
        try people.append(arena, .{ .role = role, .address = try canonicalAddress(arena, line.value), .name = if (line.param("CN")) |name| try decodeParameter(arena, name) else null });
    }
    if (summary.component == .event or summary.component == .task) {
        const rule = master.value("RRULE");
        summary.recurring = rule != null or master.value("RDATE") != null;
        summary.until = if (rule) |value| rulePart(value, "UNTIL") else null;
    }
    if (summary.component == .event) {
        summary.location = try master.text(arena, "LOCATION");
        summary.dtend = master.value("DTEND");
    } else if (summary.component == .task) {
        summary.due = if (master.first("DUE")) |line| Boundary.from(line) else null;
        summary.status = if (master.value("STATUS")) |status| try std.ascii.allocUpperString(arena, mem.trim(u8, status, " \t")) else null;
        summary.completed = master.value("COMPLETED");
        summary.percent = if (master.value("PERCENT-COMPLETE")) |percent| std.fmt.parseInt(i64, mem.trim(u8, percent, " \t"), 10) catch null else null;
        summary.priority = if (master.value("PRIORITY")) |priority| std.fmt.parseInt(i64, mem.trim(u8, priority, " \t"), 10) catch null else null;
        if (summary.priority) |priority| if (priority < 0 or priority > 9) {
            summary.priority = null;
        };
        for (master.properties.items) |line| {
            if (line.is("CATEGORIES")) {
                for (try splitUnescaped(arena, line.value, ',')) |category| {
                    const decoded = try unescape(arena, category);
                    if (decoded.len != 0) try people.append(arena, .{ .role = "category", .address = decoded });
                }
            } else if (line.is("RELATED-TO") and summary.parent == null and std.ascii.eqlIgnoreCase(line.param("RELTYPE") orelse "PARENT", "PARENT")) {
                summary.parent = line.value;
            } else if (line.is("CONTACT")) {
                const text = try unescape(arena, line.value);
                const alternate = line.param("ALTREP");
                const address = if (alternate) |value| if (std.ascii.startsWithIgnoreCase(value, "mailto:")) value else text else text;
                if (address.len != 0) try people.append(arena, .{ .role = "contact", .address = try canonicalAddress(arena, address), .name = if (text.len == 0 or mem.eql(u8, address, text) and mem.findScalar(u8, text, '@') != null) null else text });
            } else if ((line.is("ATTACH") or line.is("URL")) and summary.mid == null and std.ascii.startsWithIgnoreCase(line.value, "mid:")) {
                const id = line.value[4..][0 .. mem.findScalar(u8, line.value[4..], '/') orelse line.value.len - 4];
                summary.mid = try (std.Uri.Component{ .percent_encoded = id }).toRawMaybeAlloc(arena);
            }
        }
        for ([_][]const u8{ "CREATED", "DTSTAMP" }) |name| {
            if (master.first(name)) |line| {
                if (try boundaryInstant(arena, io, Boundary.from(line), parsed)) |instant| {
                    summary.created = instant;
                    break;
                }
            }
        }
    }
    summary.people = try people.toOwnedSlice(arena);
    const key_time = if (summary.due) |due| (try boundaryInstant(arena, io, due, parsed)) else null;
    const sort_key = key_time orelse if (summary.dtstart) |start| (try boundaryInstant(arena, io, start, parsed)) orelse "" else "";
    return .{ .link = try linkKey(arena, summary.uid, raw), .sort_key = sort_key, .summary = summary };
}

pub fn rulePart(rule: []const u8, name: []const u8) ?[]const u8 {
    var parts = mem.splitScalar(u8, rule, ';');
    while (parts.next()) |part| {
        const eq = mem.findScalar(u8, part, '=') orelse continue;
        if (std.ascii.eqlIgnoreCase(part[0..eq], name)) return part[eq + 1 ..];
    }
    return null;
}

pub fn boundaryInstant(arena: Allocator, io: Io, boundary: Boundary, parsed: []const Component) !?[]const u8 {
    const value = time.DateTime.parse(boundary.value) orelse return null;
    var instant = value.unix();
    if (!value.date_only and value.offset == null) {
        if (boundary.tzid) |tzid| {
            if (embeddedInstant(parsed, tzid, value)) |embedded| {
                instant = embedded;
            } else if (try time.Zone.load(arena, io, tzid)) |zone| {
                instant = zone.instant(value);
            }
        }
    }
    return try time.DateTime.isoUtc(instant, arena);
}

/// Interpret explicit VTIMEZONE changes and annual time-zone rules before
/// consulting the system tzdb, as an imported calendar can define its own zone.
pub fn embeddedInstant(parsed: []const Component, tzid: []const u8, value: time.DateTime) ?i64 {
    const zone_index = for (parsed, 0..) |zone, index| {
        if (std.ascii.eqlIgnoreCase(zone.name, "VTIMEZONE") and mem.eql(u8, zone.value("TZID") orelse "", tzid)) break index;
    } else return null;
    var result: ?i32 = null;
    var latest: i64 = std.math.minInt(i64);
    var earliest: i64 = std.math.maxInt(i64);
    var initial: i32 = 0;
    const wall = value.wallSeconds();
    for (parsed) |observance| {
        if (observance.parent == null or observance.parent.? != zone_index) continue;
        const onset = time.DateTime.parse(observance.value("DTSTART") orelse continue) orelse continue;
        const from = time.parseOffset(observance.value("TZOFFSETFROM") orelse continue) orelse continue;
        const to = time.parseOffset(observance.value("TZOFFSETTO") orelse continue) orelse continue;
        const first = onset.wallSeconds();
        if (first < earliest) {
            earliest = first;
            initial = from;
        }
        considerTransition(wall, first, from, to, &latest, &result);
        for (observance.properties.items) |line| {
            if (!line.is("RDATE")) continue;
            var dates = mem.splitScalar(u8, line.value, ',');
            while (dates.next()) |date| {
                const transition = time.DateTime.parse(date) orelse continue;
                considerTransition(wall, transition.wallSeconds(), from, to, &latest, &result);
            }
        }
        const rule = observance.value("RRULE") orelse continue;
        for ([_]i32{ value.year - 1, value.year }) |year| {
            const transition = annualTransition(onset, rule, year) orelse continue;
            considerTransition(wall, transition.wallSeconds(), from, to, &latest, &result);
        }
    }
    if (earliest == std.math.maxInt(i64)) return null;
    return wall - (result orelse initial);
}

fn considerTransition(wall: i64, onset: i64, from: i32, to: i32, latest: *i64, result: *?i32) void {
    const threshold = @max(onset, onset + to - from);
    if (threshold <= wall and threshold >= latest.*) {
        latest.* = threshold;
        result.* = to;
    }
}

fn annualTransition(onset: time.DateTime, rule: []const u8, year: i32) ?time.DateTime {
    if (year < onset.year or !std.ascii.eqlIgnoreCase(rulePart(rule, "FREQ") orelse "", "YEARLY")) return null;
    var date = onset;
    date.year = year;
    if (rulePart(rule, "BYMONTH")) |month| date.month = std.fmt.parseInt(u8, month, 10) catch return null;
    if (date.month == 0 or date.month > 12) return null;
    const max_day: i32 = time.daysInMonth(year, date.month);
    if (rulePart(rule, "BYYEARDAY")) |day| {
        const number = std.fmt.parseInt(i32, day, 10) catch return null;
        const year_days: i32 = if (time.daysInMonth(year, 2) == 29) 366 else 365;
        const selected = if (number < 0) year_days + number + 1 else number;
        if (selected < 1 or selected > year_days) return null;
        const january: time.DateTime = .{ .year = year, .month = 1, .day = 1 };
        const value = time.DateTime.fromUnix(january.wallSeconds() + (@as(i64, selected) - 1) * 86400);
        date.month = value.month;
        date.day = value.day;
    } else if (rulePart(rule, "BYMONTHDAY")) |day| {
        const number = std.fmt.parseInt(i32, day, 10) catch return null;
        const selected = if (number < 0) max_day + number + 1 else number;
        if (selected < 1 or selected > max_day) return null;
        date.day = @intCast(selected);
    } else if (rulePart(rule, "BYDAY")) |day| {
        if (day.len < 2) return null;
        const suffix = day[day.len - 2 ..];
        const weekday = for ([_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" }, 0..) |name, index| {
            if (std.ascii.eqlIgnoreCase(name, suffix)) break @as(i32, @intCast(index));
        } else return null;
        const ordinal = if (day.len > 2) std.fmt.parseInt(i32, day[0 .. day.len - 2], 10) catch return null else 1;
        if (ordinal == 0 or ordinal < -5 or ordinal > 5) return null;
        date.day = if (ordinal > 0) 1 else @intCast(max_day);
        const current: i32 = @intCast(@mod(@divFloor(date.wallSeconds(), 86400) + 4, 7));
        const chosen = if (ordinal > 0) 1 + @mod(weekday - current, 7) + (ordinal - 1) * 7 else max_day - @mod(current - weekday, 7) + (ordinal + 1) * 7;
        if (chosen < 1 or chosen > max_day) return null;
        date.day = @intCast(chosen);
    }
    if (date.day == 0 or date.day > time.daysInMonth(year, date.month) or date.wallSeconds() < onset.wallSeconds()) return null;
    if (rulePart(rule, "UNTIL")) |until| {
        const last = time.DateTime.parse(until) orelse return null;
        if (date.wallSeconds() > last.wallSeconds()) return null;
    }
    return date;
}

test "vCard derives folded Unicode names and canonical addresses" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const card = try deriveCard(arena, "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:hash:literal\r\nFN:İlkay Şahin\r\nORG:Example\\, Inc.;Unit\r\nitem1.EMAIL;LABEL=\"internet: personal\":MAILTO:İLKAY@ÖRNEK.COM\r\nEND:VCARD\r\n");
    try std.testing.expectEqualStrings("esc:hash:literal", card.link);
    try std.testing.expectEqualStrings("i\xcc\x87lkay şahin", card.sort_key);
    try std.testing.expectEqualStrings("Example, Inc.", card.summary.?.org.?);
    try std.testing.expectEqualStrings("i\xcc\x87lkay@örnek.com", card.summary.?.people[0].address);
    var output: Document = .{ .arena = arena };
    const long_name = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA你好";
    try output.text("FN", long_name);
    const lines = try unfold(arena, try output.finish());
    try std.testing.expectEqualStrings("FN:" ++ long_name, lines[0]);
}

test "calendar derives the recurrence master and its actual timezone instant" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const raw = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:series\r\nRECURRENCE-ID:20261101T013000\r\nSUMMARY:Exception\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:series\r\nSUMMARY:Master\r\nDTSTART;TZID=America/New_York:20261101T013000\r\nRRULE:FREQ=WEEKLY;COUNT=4\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const item = try deriveCalendar(arena, std.testing.io, raw);
    try std.testing.expectEqualStrings("series", item.link);
    try std.testing.expectEqualStrings("Master", item.summary.?.title);
    try std.testing.expect(item.summary.?.recurring.?);
    if (try time.Zone.load(arena, std.testing.io, "America/New_York") != null) {
        try std.testing.expectEqualStrings("2026-11-01T05:30:00Z", item.sort_key);
    }
}
