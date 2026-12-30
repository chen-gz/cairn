//! Namespace-aware XML for DAV multistatus and discovery responses.
//! The parser handles text, numeric references, comments and CDATA, without
//! expanding DTDs or external entities from a remote server.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const dav = "DAV:";
pub const card = "urn:ietf:params:xml:ns:carddav";
pub const cal = "urn:ietf:params:xml:ns:caldav";

pub const Attribute = struct { name: []const u8, value: []const u8 };

pub const Node = struct {
    qname: []const u8,
    ns: []const u8,
    name: []const u8,
    parent: ?usize,
    first: ?usize = null,
    last: ?usize = null,
    next: ?usize = null,
    attributes: []const Attribute = &.{},
    text: std.ArrayList(u8) = .empty,

    pub fn is(self: Node, ns: []const u8, name: []const u8) bool {
        return mem.eql(u8, self.ns, ns) and mem.eql(u8, self.name, name);
    }

    pub fn value(self: Node) []const u8 {
        return self.text.items;
    }

    pub fn trimmed(self: Node) []const u8 {
        return mem.trim(u8, self.value(), " \r\n\t");
    }

    pub fn attr(self: Node, name: []const u8) ?[]const u8 {
        for (self.attributes) |attribute| if (mem.eql(u8, attribute.name, name)) return attribute.value;
        return null;
    }
};

pub const Document = struct {
    nodes: []const Node,

    pub fn child(self: Document, parent: usize, ns: []const u8, name: []const u8) ?usize {
        var current = self.nodes[parent].first;
        while (current) |index| : (current = self.nodes[index].next) {
            if (self.nodes[index].is(ns, name)) return index;
        }
        return null;
    }

    pub fn childText(self: Document, parent: usize, ns: []const u8, name: []const u8) ?[]const u8 {
        const index = self.child(parent, ns, name) orelse return null;
        return self.nodes[index].trimmed();
    }

    pub fn contains(self: Document, ns: []const u8, name: []const u8) bool {
        for (self.nodes) |node| if (node.is(ns, name)) return true;
        return false;
    }

    /// DAV multistatus properties only count when their propstat succeeded.
    /// Some servers supply both successful and failed propstat blocks.
    pub fn property(self: Document, response: usize, ns: []const u8, name: []const u8) !?usize {
        var current = self.nodes[response].first;
        while (current) |index| : (current = self.nodes[index].next) {
            if (!self.nodes[index].is(dav, "propstat")) continue;
            const code = try statusCode(self.childText(index, dav, "status") orelse return error.InvalidDavXml);
            if (code < 200 or code >= 300) continue;
            const prop = self.child(index, dav, "prop") orelse return error.InvalidDavXml;
            if (self.child(prop, ns, name)) |result| return result;
        }
        return null;
    }

    pub fn status(self: Document, response: usize) !?u16 {
        const text = self.childText(response, dav, "status") orelse return null;
        return try statusCode(text);
    }
};

pub fn statusCode(text: []const u8) !u16 {
    var tokens = mem.tokenizeAny(u8, text, " \t");
    const protocol = tokens.next() orelse return error.InvalidDavXml;
    if (!mem.startsWith(u8, protocol, "HTTP/")) return error.InvalidDavXml;
    const number = tokens.next() orelse return error.InvalidDavXml;
    if (number.len != 3) return error.InvalidDavXml;
    const code = std.fmt.parseInt(u16, number, 10) catch return error.InvalidDavXml;
    if (code < 100 or code > 599) return error.InvalidDavXml;
    return code;
}

const Binding = struct { prefix: []const u8, ns: []const u8 };
const Frame = struct { node: usize, namespaces: usize };

const Parser = struct {
    arena: Allocator,
    input: []const u8,
    index: usize = 0,
    nodes: std.ArrayList(Node) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    stack: std.ArrayList(Frame) = .empty,

    fn remaining(self: Parser) []const u8 {
        return self.input[self.index..];
    }

    fn skipWhitespace(self: *Parser) void {
        while (self.index < self.input.len and isWhitespace(self.input[self.index])) self.index += 1;
    }

    fn take(self: *Parser, value: []const u8) bool {
        if (!mem.startsWith(u8, self.remaining(), value)) return false;
        self.index += value.len;
        return true;
    }

    fn until(self: *Parser, value: []const u8) ![]const u8 {
        const end = mem.find(u8, self.remaining(), value) orelse return error.InvalidDavXml;
        const result = self.remaining()[0..end];
        self.index += end + value.len;
        return result;
    }

    fn name(self: *Parser) ![]const u8 {
        const start = self.index;
        if (start == self.input.len or !nameStart(self.input[start])) return error.InvalidDavXml;
        self.index += 1;
        while (self.index < self.input.len and nameContinue(self.input[self.index])) self.index += 1;
        const result = self.input[start..self.index];
        if (mem.findScalar(u8, result, ':')) |colon| {
            if (colon == 0 or colon + 1 == result.len or mem.findScalar(u8, result[colon + 1 ..], ':') != null or !nameStart(result[colon + 1])) return error.InvalidDavXml;
        }
        return result;
    }

    fn namespace(self: Parser, prefix: []const u8) ![]const u8 {
        if (mem.eql(u8, prefix, "xml")) return "http://www.w3.org/XML/1998/namespace";
        var index = self.bindings.items.len;
        while (index > 0) {
            index -= 1;
            const binding = self.bindings.items[index];
            if (mem.eql(u8, binding.prefix, prefix)) return binding.ns;
        }
        if (prefix.len != 0) return error.InvalidDavXml;
        return "";
    }

    fn startElement(self: *Parser) !void {
        if (self.stack.items.len >= 128 or self.nodes.items.len >= 1_000_000) return error.InvalidDavXml;
        const qname = try self.name();
        const namespaces = self.bindings.items.len;
        var attrs: std.ArrayList(Attribute) = .empty;
        var empty = false;
        while (true) {
            const before = self.index;
            self.skipWhitespace();
            if (self.take("/>")) {
                empty = true;
                break;
            }
            if (self.take(">")) break;
            if (before == self.index) return error.InvalidDavXml;
            const key = try self.name();
            self.skipWhitespace();
            if (!self.take("=")) return error.InvalidDavXml;
            self.skipWhitespace();
            const quote = if (self.take("\"")) "\"" else if (self.take("'")) "'" else return error.InvalidDavXml;
            const raw = try self.until(quote);
            if (mem.findScalar(u8, raw, '<') != null) return error.InvalidDavXml;
            const value = try decode(self.arena, raw, true);
            const prefix = if (mem.eql(u8, key, "xmlns")) "" else if (mem.startsWith(u8, key, "xmlns:")) key[6..] else null;
            if (prefix) |alias| {
                for (self.bindings.items[namespaces..]) |binding| if (mem.eql(u8, binding.prefix, alias)) return error.InvalidDavXml;
                if (mem.eql(u8, alias, "xmlns") or (alias.len > 0 and value.len == 0)) return error.InvalidDavXml;
                if (mem.eql(u8, alias, "xml") and !mem.eql(u8, value, "http://www.w3.org/XML/1998/namespace")) return error.InvalidDavXml;
                try self.bindings.append(self.arena, .{ .prefix = alias, .ns = value });
            } else {
                for (attrs.items) |attribute| if (mem.eql(u8, attribute.name, key)) return error.InvalidDavXml;
                try attrs.append(self.arena, .{ .name = key, .value = value });
            }
        }
        const colon = mem.findScalar(u8, qname, ':');
        const prefix = if (colon) |at| qname[0..at] else "";
        const local_name = if (colon) |at| qname[at + 1 ..] else qname;
        const ns = try self.namespace(prefix);
        const parent = if (self.stack.items.len != 0) self.stack.items[self.stack.items.len - 1].node else null;
        if (parent == null and self.nodes.items.len != 0) return error.InvalidDavXml;
        const node = self.nodes.items.len;
        try self.nodes.append(self.arena, .{ .qname = qname, .ns = ns, .name = local_name, .parent = parent, .attributes = try attrs.toOwnedSlice(self.arena) });
        if (parent) |index| {
            if (self.nodes.items[index].last) |last| {
                self.nodes.items[last].next = node;
            } else self.nodes.items[index].first = node;
            self.nodes.items[index].last = node;
        }
        if (empty) {
            self.bindings.shrinkRetainingCapacity(namespaces);
        } else try self.stack.append(self.arena, .{ .node = node, .namespaces = namespaces });
    }

    fn endElement(self: *Parser) !void {
        const qname = try self.name();
        self.skipWhitespace();
        if (!self.take(">")) return error.InvalidDavXml;
        const frame = self.stack.pop() orelse return error.InvalidDavXml;
        if (!mem.eql(u8, self.nodes.items[frame.node].qname, qname)) return error.InvalidDavXml;
        self.bindings.shrinkRetainingCapacity(frame.namespaces);
    }

    fn text(self: *Parser, raw: []const u8, entities: bool) !void {
        if (self.stack.items.len == 0) {
            if (mem.trim(u8, raw, " \r\n\t").len != 0) return error.InvalidDavXml;
            return;
        }
        const node = self.stack.items[self.stack.items.len - 1].node;
        try self.nodes.items[node].text.appendSlice(self.arena, try decode(self.arena, raw, entities));
    }

    fn parse(self: *Parser) !Document {
        _ = self.take("\xef\xbb\xbf");
        while (self.index < self.input.len) {
            if (self.take("<!--")) {
                _ = try self.until("-->");
            } else if (self.take("<?")) {
                _ = try self.until("?>");
            } else if (self.take("<![CDATA[")) {
                if (self.stack.items.len == 0) return error.InvalidDavXml;
                try self.text(try self.until("]]>"), false);
            } else if (self.take("<!")) {
                return error.UntrustedDavXmlDeclaration;
            } else if (self.take("</")) {
                try self.endElement();
            } else if (self.take("<")) {
                try self.startElement();
            } else {
                const end = mem.findScalar(u8, self.remaining(), '<') orelse self.remaining().len;
                const raw = self.remaining()[0..end];
                self.index += end;
                try self.text(raw, true);
            }
        }
        if (self.stack.items.len != 0 or self.nodes.items.len == 0) return error.InvalidDavXml;
        return .{ .nodes = try self.nodes.toOwnedSlice(self.arena) };
    }
};

fn isWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\r' or byte == '\n' or byte == '\t';
}

fn nameStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte == ':' or byte >= 0x80;
}

fn nameContinue(byte: u8) bool {
    return nameStart(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '.';
}

fn validChar(character: u21) bool {
    return character == 9 or character == 10 or character == 13 or (character >= 0x20 and character <= 0xd7ff) or
        (character >= 0xe000 and character <= 0xfffd) or (character >= 0x10000 and character <= 0x10ffff);
}

fn entity(raw: []const u8) !u21 {
    if (mem.startsWith(u8, raw, "#")) {
        const hex = mem.startsWith(u8, raw, "#x");
        const number = std.fmt.parseInt(u21, raw[if (hex) 2 else 1..], if (hex) 16 else 10) catch return error.InvalidDavXmlEntity;
        if (!validChar(number)) return error.InvalidDavXmlEntity;
        return number;
    }
    const names = [_][]const u8{ "amp", "lt", "gt", "quot", "apos" };
    const values = [_]u21{ '&', '<', '>', '"', '\'' };
    for (names, values) |name, value| if (mem.eql(u8, raw, name)) return value;
    return error.UntrustedDavXmlEntity;
}

fn decode(arena: Allocator, raw: []const u8, entities: bool) ![]const u8 {
    if (mem.findAny(u8, raw, if (entities) "&\r" else "\r") == null) return raw;
    var result: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        if (entities and raw[index] == '&') {
            const tail = raw[index + 1 ..];
            const end = mem.findScalar(u8, tail, ';') orelse return error.InvalidDavXmlEntity;
            var bytes: [4]u8 = undefined;
            const count = try std.unicode.utf8Encode(try entity(tail[0..end]), &bytes);
            try result.appendSlice(arena, bytes[0..count]);
            index += end + 1;
        } else if (raw[index] == '\r') {
            try result.append(arena, '\n');
            if (index + 1 < raw.len and raw[index + 1] == '\n') index += 1;
        } else try result.append(arena, raw[index]);
    }
    return result.toOwnedSlice(arena);
}

pub fn parse(arena: Allocator, bytes: []const u8) !Document {
    if (bytes.len == 0 or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidDavXml;
    for (bytes) |byte| if (byte < 0x20 and !isWhitespace(byte)) return error.InvalidDavXml;
    var parser: Parser = .{ .arena = arena, .input = bytes };
    return parser.parse();
}

pub fn escape(arena: Allocator, raw: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    for (raw) |byte| {
        switch (byte) {
            '&' => try output.appendSlice(arena, "&amp;"),
            '<' => try output.appendSlice(arena, "&lt;"),
            '>' => try output.appendSlice(arena, "&gt;"),
            '"' => try output.appendSlice(arena, "&quot;"),
            '\'' => try output.appendSlice(arena, "&apos;"),
            // A character reference survives XML newline normalization.
            '\r' => try output.appendSlice(arena, "&#13;"),
            else => try output.append(arena, byte),
        }
    }
    return output.toOwnedSlice(arena);
}

test "DAV XML resolves namespaces and successful propstats, including CDATA and escaped data" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const raw = "<?xml version=\"1.0\"?><multistatus xmlns=\"DAV:\"><response><href>/book/a&amp;b.vcf</href><propstat>" ++
        "<prop><getetag>\"old\"</getetag></prop><status>HTTP/1.1 404 Not Found</status></propstat>" ++
        "<propstat><prop><getetag>&quot;new&quot;</getetag><C:address-data xmlns:C=\"urn:ietf:params:xml:ns:carddav\">" ++
        "<![CDATA[BEGIN:VCARD\r\nFN:A&B]]>&#13;&#10;END:VCARD</C:address-data></prop><status>HTTP/1.1 200 OK</status></propstat></response>" ++
        "<sync-token>opaque&amp;token</sync-token></multistatus>";
    const doc = try parse(a, raw);
    try std.testing.expect(doc.nodes[0].is(dav, "multistatus"));
    const response = doc.child(0, dav, "response").?;
    try std.testing.expectEqualStrings("/book/a&b.vcf", doc.childText(response, dav, "href").?);
    try std.testing.expectEqualStrings("\"new\"", doc.nodes[(try doc.property(response, dav, "getetag")).?].value());
    const data = doc.nodes[(try doc.property(response, card, "address-data")).?].value();
    try std.testing.expectEqualStrings("BEGIN:VCARD\nFN:A&B\r\nEND:VCARD", data);
    try std.testing.expectEqualStrings("opaque&token", doc.childText(0, dav, "sync-token").?);
    try std.testing.expectError(error.UntrustedDavXmlDeclaration, parse(a, "<!DOCTYPE x SYSTEM 'file:///private'><x/>"));
    try std.testing.expectError(error.UntrustedDavXmlEntity, parse(a, "<x>&remote;</x>"));
    try std.testing.expectError(error.InvalidDavXml, parse(a, "<a><b></a>"));
}
