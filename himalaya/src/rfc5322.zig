//! RFC 5322 message and draft composition helpers.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const mime = @import("mime.zig");
const toml_util = @import("mail_config").toml;

pub const SendEmailRequest = struct {
    to: []const u8 = "",
    cc: []const u8 = "",
    subject: []const u8 = "",
    body: []const u8 = "",
    html_body: []const u8 = "",
    in_reply_to: []const u8 = "",
    references: []const u8 = "",
};

/// Removes CR/LF characters from header values to prevent RFC 5322 header injection.
pub fn sanitizeHeaderValue(arena: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (c == '\r' or c == '\n' or c == 0) continue;
        try out.append(arena, c);
    }
    const slice = try out.toOwnedSlice(arena);
    return arena.dupe(u8, mem.trim(u8, slice, " \t"));
}

fn normalizeCrlf(arena: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\r') {
            try out.appendSlice(arena, "\r\n");
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
        } else if (text[i] == '\n') {
            try out.appendSlice(arena, "\r\n");
        } else {
            try out.append(arena, text[i]);
        }
    }
    return out.toOwnedSlice(arena);
}

/// Builds a standards-compliant RFC 5322 UTF-8 plain-text message ready for `himalaya pimdir message send`.
pub fn buildRfc5322(arena: Allocator, from: []const u8, req: SendEmailRequest) ![]u8 {
    return buildRfc5322Impl(arena, from, req, true);
}

/// Builds an RFC 5322 draft message where `To` is optional.
pub fn buildRfc5322Draft(arena: Allocator, from: []const u8, req: SendEmailRequest) ![]u8 {
    return buildRfc5322Impl(arena, from, req, false);
}

fn encodeBase64Wrapped(arena: Allocator, input: []const u8) ![]u8 {
    const encoder = std.base64.standard.Encoder;
    const raw_len = encoder.calcSize(input.len);
    const raw = try arena.alloc(u8, raw_len);
    _ = encoder.encode(raw, input);
    if (raw.len <= 76) return raw;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len + (raw.len / 76 + 1) * 2);
    var i: usize = 0;
    while (i < raw.len) : (i += 76) {
        if (i > 0) try out.appendSlice(arena, "\r\n");
        const end = @min(i + 76, raw.len);
        try out.appendSlice(arena, raw[i..end]);
    }
    return out.toOwnedSlice(arena);
}

fn pickAlternativeBoundary(arena: Allocator, plain: []const u8, html: []const u8) ![]const u8 {
    var suffix: usize = 0;
    while (true) : (suffix += 1) {
        const b = if (suffix == 0)
            try arena.dupe(u8, "----=_Cairn_Alt_001")
        else
            try std.fmt.allocPrint(arena, "----=_Cairn_Alt_{d}", .{suffix});
        if (mem.find(u8, plain, b) == null and mem.find(u8, html, b) == null) return b;
    }
}

fn buildRfc5322Impl(arena: Allocator, from: []const u8, req: SendEmailRequest, require_to: bool) ![]u8 {
    const s_from = try sanitizeHeaderValue(arena, from);
    const s_to = try sanitizeHeaderValue(arena, req.to);
    const s_cc = try sanitizeHeaderValue(arena, req.cc);
    const s_subj = try sanitizeHeaderValue(arena, req.subject);
    const s_irt = try sanitizeHeaderValue(arena, req.in_reply_to);
    const s_refs = try sanitizeHeaderValue(arena, req.references);
    if (require_to and s_to.len == 0) return error.InvalidArg;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "From: {s}\r\n", .{s_from}));
    if (s_to.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "To: {s}\r\n", .{s_to}));
    }
    if (s_cc.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "Cc: {s}\r\n", .{s_cc}));
    }
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "Subject: {s}\r\n", .{s_subj}));
    if (s_irt.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "In-Reply-To: {s}\r\n", .{s_irt}));
    }
    if (s_refs.len > 0) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "References: {s}\r\n", .{s_refs}));
    }
    try out.appendSlice(arena, "MIME-Version: 1.0\r\n");

    const plain_body = try normalizeCrlf(arena, req.body);
    if (req.html_body.len > 0) {
        const html_body = try normalizeCrlf(arena, req.html_body);
        const boundary = try pickAlternativeBoundary(arena, plain_body, html_body);
        const b64_plain = try encodeBase64Wrapped(arena, plain_body);
        const b64_html = try encodeBase64Wrapped(arena, html_body);
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "Content-Type: multipart/alternative; boundary=\"{s}\"\r\n\r\n", .{boundary}));
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "--{s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n{s}\r\n", .{ boundary, b64_plain }));
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "--{s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n{s}\r\n--{s}--\r\n", .{ boundary, b64_html, boundary }));
    } else {
        try out.appendSlice(arena, "Content-Type: text/plain; charset=utf-8\r\n");
        try out.appendSlice(arena, "\r\n");
        try out.appendSlice(arena, plain_body);
        if (plain_body.len == 0 or !mem.endsWith(u8, plain_body, "\r\n")) {
            try out.appendSlice(arena, "\r\n");
        }
    }
    return out.toOwnedSlice(arena);
}

test "buildRfc5322 sanitizes header injection and parses himalaya TOML From" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const toml =
        \\[accounts.gmail]
        \\email = "alice@gmail.com"
        \\display-name = "Alice"
        \\
        \\[accounts.icloud]
        \\email = "alice@example.com"
    ;
    try std.testing.expectEqualStrings("Alice <alice@gmail.com>", toml_util.parseFromFromToml(arena, toml, "gmail").?);
    try std.testing.expectEqualStrings("alice@example.com", toml_util.parseFromFromToml(arena, toml, "icloud").?);
    try std.testing.expect(toml_util.parseFromFromToml(arena, toml, "missing") == null);

    const msg = try buildRfc5322(arena, "Alice <alice@gmail.com>", .{
        .to = "bob@example.com\r\nBcc: evil@attacker.com",
        .subject = "Re: Hello",
        .in_reply_to = "<123@example.com>",
        .body = "Line 1\nLine 2",
    });
    try std.testing.expect(mem.find(u8, msg, "\r\nBcc:") == null);
    try std.testing.expect(mem.find(u8, msg, "In-Reply-To: <123@example.com>\r\n") != null);
    try std.testing.expect(mem.endsWith(u8, msg, "\r\n\r\nLine 1\r\nLine 2\r\n"));

    // Drafts allow omitting `To`.
    const draft = try buildRfc5322Draft(arena, "Alice <alice@gmail.com>", .{
        .subject = "WIP",
        .body = "draft text",
    });
    try std.testing.expect(mem.find(u8, draft, "To:") == null);

    // Providing html_body produces a standards-compliant multipart/alternative message.
    const mp = try buildRfc5322(arena, "Alice <alice@gmail.com>", .{
        .to = "bob@example.com",
        .subject = "Fwd: Order",
        .body = "FYI\n----=_Cairn_Alt_001\n你好",
        .html_body = "<html><body><p>FYI</p><div><strong>Order #123 你好</strong></div></body></html>",
    });
    try std.testing.expect(mem.find(u8, mp, "Content-Type: multipart/alternative; boundary=\"----=_Cairn_Alt_1\"") != null);
    const parsed_mp = try mime.parseEmail(arena, mp);
    try std.testing.expectEqualStrings("FYI\r\n----=_Cairn_Alt_001\r\n你好", parsed_mp.text_body.?);
    try std.testing.expectEqualStrings("<html><body><p>FYI</p><div><strong>Order #123 你好</strong></div></body></html>", parsed_mp.html_body.?);
    try std.testing.expect(mem.find(u8, draft, "Subject: WIP\r\n") != null);
}
