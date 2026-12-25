const std = @import("std");
const build_options = @import("build_options");
const mem = std.mem;
const ascii = std.ascii;
const Allocator = mem.Allocator;

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Attachment = struct {
    filename: []const u8,
    content_type: []const u8,
    size: usize,
};

pub const EmailHeaders = struct {
    subject: []const u8 = "",
    from: []const u8 = "",
    to: []const u8 = "",
    cc: []const u8 = "",
    date: []const u8 = "",
    message_id: []const u8 = "",
    content_type: []const u8 = "",
    content_transfer_encoding: []const u8 = "",
};

pub const Email = struct {
    uid: u32 = 0,
    flags: []const []const u8 = &.{},
    subject: []const u8 = "",
    from: []const u8 = "",
    to: []const u8 = "",
    cc: []const u8 = "",
    date: []const u8 = "",
    message_id: []const u8 = "",
    text_body: ?[]const u8 = null,
    html_body: ?[]const u8 = null,
    attachments: []const Attachment = &.{},
    headers: []const Header = &.{},
};

pub const ParseError = error{OutOfMemory};

const max_multipart_depth = 16;
const max_inline_image_bytes = 2 * 1024 * 1024; // 2 MiB per inline cid: image

const InlinePart = struct {
    cid: []const u8,
    content_type: []const u8,
    data: []const u8,
};

/// Splits an RFC 5322 message (or MIME entity) into raw headers and body,
/// choosing whichever header terminator (`\r\n\r\n` or `\n\n`) appears first.
pub fn splitHeaderAndBody(raw: []const u8) struct { headers: []const u8, body: []const u8 } {
    const crlf_idx = mem.find(u8, raw, "\r\n\r\n");
    const lf_idx = mem.find(u8, raw, "\n\n");

    if (crlf_idx != null and (lf_idx == null or crlf_idx.? < lf_idx.?)) {
        const idx = crlf_idx.?;
        return .{ .headers = raw[0..idx], .body = raw[idx + 4 ..] };
    }
    if (lf_idx) |idx| {
        return .{ .headers = raw[0..idx], .body = raw[idx + 2 ..] };
    }
    // Check if the message is empty header followed by body.
    if (mem.startsWith(u8, raw, "\r\n")) {
        return .{ .headers = "", .body = raw[2..] };
    }
    if (mem.startsWith(u8, raw, "\n")) {
        return .{ .headers = "", .body = raw[1..] };
    }
    return .{ .headers = raw, .body = "" };
}

/// Parses raw RFC 5322 headers into unfolded `Header` entries allocated in `arena`.
pub fn parseHeaders(arena: Allocator, raw_headers: []const u8) ParseError![]Header {
    var list: std.ArrayList(Header) = .empty;
    var current_name: ?[]const u8 = null;
    var current_value: std.ArrayList(u8) = .empty;

    var lines = mem.splitScalar(u8, raw_headers, '\n');
    while (lines.next()) |raw_line| {
        const line = trimTrailingCr(raw_line);
        if (line.len == 0) break;

        if (line[0] == ' ' or line[0] == '\t') {
            // Folded header continuation line.
            if (current_name != null) {
                const trimmed = mem.trim(u8, line, " \t");
                if (trimmed.len > 0) {
                    if (current_value.items.len > 0) {
                        try current_value.append(arena, ' ');
                    }
                    try current_value.appendSlice(arena, trimmed);
                }
            }
            continue;
        }

        if (current_name) |name| {
            const raw_val = try current_value.toOwnedSlice(arena);
            try list.append(arena, .{
                .name = try sanitizeUtf8(arena, name),
                .value = try sanitizeUtf8(arena, raw_val),
            });
            current_name = null;
        }

        const colon = mem.findScalar(u8, line, ':') orelse continue;
        const name = mem.trim(u8, line[0..colon], " \t");
        if (name.len == 0) continue;
        const val = mem.trim(u8, line[colon + 1 ..], " \t");

        current_name = try arena.dupe(u8, name);
        current_value = .empty;
        try current_value.appendSlice(arena, val);
    }

    if (current_name) |name| {
        const raw_val = try current_value.toOwnedSlice(arena);
        try list.append(arena, .{
            .name = try sanitizeUtf8(arena, name),
            .value = try sanitizeUtf8(arena, raw_val),
        });
    }

    return list.toOwnedSlice(arena);
}

pub fn findHeader(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

/// Parses common header fields from a raw header block (such as IMAP HEADER.FIELDS).
/// All returned slices are allocated in `arena`.
pub fn parseEmailHeaders(arena: Allocator, raw_headers: []const u8) ParseError!EmailHeaders {
    const split = splitHeaderAndBody(raw_headers);
    const headers = try parseHeaders(arena, split.headers);
    return .{
        .subject = if (findHeader(headers, "Subject")) |v| try decodeEncodedWords(arena, v) else "",
        .from = if (findHeader(headers, "From")) |v| try decodeEncodedWords(arena, v) else "",
        .to = if (findHeader(headers, "To")) |v| try decodeEncodedWords(arena, v) else "",
        .cc = if (findHeader(headers, "Cc")) |v| try decodeEncodedWords(arena, v) else "",
        .date = if (findHeader(headers, "Date")) |v| v else "",
        .message_id = if (findHeader(headers, "Message-ID")) |v| v else "",
        .content_type = if (findHeader(headers, "Content-Type")) |v| v else "",
        .content_transfer_encoding = if (findHeader(headers, "Content-Transfer-Encoding")) |v| v else "",
    };
}

/// Parses a full RFC 5322 / MIME email into an `Email` struct.
/// All returned memory is allocated from `arena`.
pub fn parseEmail(arena: Allocator, raw_message: []const u8) ParseError!Email {
    const split = splitHeaderAndBody(raw_message);
    const headers = try parseHeaders(arena, split.headers);

    var email: Email = .{
        .subject = if (findHeader(headers, "Subject")) |v| try decodeEncodedWords(arena, v) else "",
        .from = if (findHeader(headers, "From")) |v| try decodeEncodedWords(arena, v) else "",
        .to = if (findHeader(headers, "To")) |v| try decodeEncodedWords(arena, v) else "",
        .cc = if (findHeader(headers, "Cc")) |v| try decodeEncodedWords(arena, v) else "",
        .date = if (findHeader(headers, "Date")) |v| v else "",
        .message_id = if (findHeader(headers, "Message-ID")) |v| v else "",
        .headers = headers,
    };

    var attachments: std.ArrayList(Attachment) = .empty;
    var inlines: std.ArrayList(InlinePart) = .empty;
    try parseEntity(arena, headers, split.body, &email, &attachments, &inlines, 0);
    if (email.html_body) |html| {
        if (inlines.items.len > 0) {
            email.html_body = try replaceCidUrls(arena, html, inlines.items);
        }
    }
    email.attachments = try attachments.toOwnedSlice(arena);
    return email;
}

fn parseEntity(
    arena: Allocator,
    headers: []const Header,
    body: []const u8,
    email: *Email,
    attachments: *std.ArrayList(Attachment),
    inlines: *std.ArrayList(InlinePart),
    depth: usize,
) ParseError!void {
    if (depth > max_multipart_depth) return;

    const ct_raw = findHeader(headers, "Content-Type") orelse "text/plain";
    const media_type = extractMediaType(ct_raw);
    const disp_raw = findHeader(headers, "Content-Disposition") orelse "";
    const cte = findHeader(headers, "Content-Transfer-Encoding") orelse "";
    const cid_raw = findHeader(headers, "Content-ID");

    if (startsWithIgnoreCase(media_type, "multipart/")) {
        if (try extractParamAlloc(arena, ct_raw, "boundary")) |boundary_raw| {
            try parseMultipart(arena, body, boundary_raw, email, attachments, inlines, depth + 1);
            return;
        }
        // Malformed multipart/* without boundary: keep text if empty instead of making an unnamed attachment.
        if (email.text_body == null and body.len > 0) {
            const decoded_fallback = try decodeBody(arena, body, cte);
            const charset = (try extractParamAlloc(arena, ct_raw, "charset")) orelse "";
            email.text_body = try convertToUtf8(arena, decoded_fallback, charset);
        }
        return;
    }

    const decoded = try decodeBody(arena, body, cte);

    const disp_trimmed = mem.trim(u8, disp_raw, " \t");
    const is_attachment = startsWithIgnoreCase(disp_trimmed, "attachment");
    const filename = if (try extractParamAlloc(arena, disp_raw, "filename")) |f|
        try decodeEncodedWords(arena, f)
    else if (try extractParamAlloc(arena, ct_raw, "name")) |n|
        try decodeEncodedWords(arena, n)
    else
        null;

    // Inline Content-ID images are embedded into html_body as data: URIs instead of listed as attachments.
    if (!is_attachment and cid_raw != null and startsWithIgnoreCase(media_type, "image/") and isSafeMediaType(media_type)) {
        const cid = normalizeContentId(cid_raw.?);
        if (cid.len > 0) {
            if (decoded.len <= max_inline_image_bytes) {
                try inlines.append(arena, .{
                    .cid = try arena.dupe(u8, cid),
                    .content_type = try arena.dupe(u8, media_type),
                    .data = decoded,
                });
            }
            return;
        }
    }

    if (is_attachment or (filename != null and !ascii.eqlIgnoreCase(media_type, "text/plain") and !ascii.eqlIgnoreCase(media_type, "text/html"))) {
        try attachments.append(arena, .{
            .filename = filename orelse "unnamed",
            .content_type = try arena.dupe(u8, media_type),
            .size = decoded.len,
        });
        return;
    }

    const charset = (try extractParamAlloc(arena, ct_raw, "charset")) orelse "";

    if (ascii.eqlIgnoreCase(media_type, "text/plain")) {
        if (email.text_body == null) {
            email.text_body = try convertToUtf8(arena, decoded, charset);
        }
    } else if (ascii.eqlIgnoreCase(media_type, "text/html")) {
        if (email.html_body == null) {
            email.html_body = try convertToUtf8(arena, decoded, charset);
        }
    } else if (ascii.eqlIgnoreCase(media_type, "message/rfc822")) {
        // Record forwarded message as an attachment when a body already exists; otherwise use as fallback body.
        if (email.text_body == null and email.html_body == null) {
            email.text_body = try convertToUtf8(arena, decoded, charset);
        } else {
            try attachments.append(arena, .{
                .filename = filename orelse "unnamed",
                .content_type = try arena.dupe(u8, media_type),
                .size = decoded.len,
            });
        }
    } else {
        try attachments.append(arena, .{
            .filename = filename orelse "unnamed",
            .content_type = try arena.dupe(u8, media_type),
            .size = decoded.len,
        });
    }
}

fn parseMultipart(
    arena: Allocator,
    body: []const u8,
    boundary: []const u8,
    email: *Email,
    attachments: *std.ArrayList(Attachment),
    inlines: *std.ArrayList(InlinePart),
    depth: usize,
) ParseError!void {
    if (boundary.len == 0) return;

    const delim = try std.fmt.allocPrint(arena, "--{s}", .{boundary});
    var pos: usize = 0;
    var found_first = false;

    while (pos < body.len) {
        const next_idx = findBoundaryLine(body, pos, delim) orelse break;
        const after_delim = next_idx + delim.len;

        if (found_first) {
            var part_end = next_idx;
            if (part_end >= pos + 2 and body[part_end - 2] == '\r' and body[part_end - 1] == '\n') {
                part_end -= 2;
            } else if (part_end >= pos + 1 and body[part_end - 1] == '\n') {
                part_end -= 1;
            }
            const part = body[pos..part_end];
            const split = splitHeaderAndBody(part);
            const part_headers = try parseHeaders(arena, split.headers);
            try parseEntity(arena, part_headers, split.body, email, attachments, inlines, depth);
        }

        // Closing boundary `--boundary--`.
        if (after_delim + 2 <= body.len and body[after_delim] == '-' and body[after_delim + 1] == '-') {
            break;
        }

        // Advance past optional trailing spaces and CRLF/LF on boundary line.
        var line_end = after_delim;
        while (line_end < body.len and body[line_end] != '\n') : (line_end += 1) {}
        if (line_end < body.len and body[line_end] == '\n') {
            line_end += 1;
        }
        pos = line_end;
        found_first = true;
    }
}

fn findBoundaryLine(body: []const u8, start: usize, delim: []const u8) ?usize {
    var pos = start;
    while (pos < body.len) {
        const found = mem.findPos(u8, body, pos, delim) orelse return null;
        const at_line_start = (found == start) or (body[found - 1] == '\n');
        if (at_line_start) {
            var after = found + delim.len;
            // Allow optional closing `--` immediately after boundary.
            if (after + 2 <= body.len and body[after] == '-' and body[after + 1] == '-') {
                after += 2;
            }
            // Per RFC 2046 §5.1.1, only optional transport padding (SP/HTAB) may follow before CRLF/LF/EOF.
            while (after < body.len and (body[after] == ' ' or body[after] == '\t')) : (after += 1) {}
            const valid_end = after == body.len or body[after] == '\r' or body[after] == '\n';
            if (valid_end) return found;
        }
        pos = found + 1;
    }
    return null;
}

/// Extracts the bare media type (e.g. "multipart/mixed") from a Content-Type value.
pub fn extractMediaType(content_type: []const u8) []const u8 {
    const semi = mem.findScalar(u8, content_type, ';') orelse content_type.len;
    return mem.trim(u8, content_type[0..semi], " \t");
}

const ExtractedParam = struct {
    val: []const u8,
    quoted: bool,
};

fn extractParamRaw(header_value: []const u8, param_name: []const u8) ?ExtractedParam {
    var i: usize = 0;
    // Skip primary value up to the first unquoted ';'.
    while (i < header_value.len and header_value[i] != ';') : (i += 1) {}
    if (i >= header_value.len) return null;
    i += 1;

    while (i < header_value.len) {
        while (i < header_value.len and (header_value[i] == ' ' or header_value[i] == '\t')) : (i += 1) {}
        const name_start = i;
        while (i < header_value.len and header_value[i] != '=' and header_value[i] != ';') : (i += 1) {}
        if (i >= header_value.len or header_value[i] == ';') {
            if (i < header_value.len) i += 1;
            continue;
        }
        const name = mem.trim(u8, header_value[name_start..i], " \t");
        i += 1; // Skip '='.
        while (i < header_value.len and (header_value[i] == ' ' or header_value[i] == '\t')) : (i += 1) {}

        var val: []const u8 = "";
        var quoted = false;
        if (i < header_value.len and header_value[i] == '"') {
            quoted = true;
            i += 1;
            const val_start = i;
            var escaped = false;
            while (i < header_value.len) : (i += 1) {
                const c = header_value[i];
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\') {
                    escaped = true;
                    continue;
                }
                if (c == '"') break;
            }
            val = header_value[val_start..i];
            if (i < header_value.len and header_value[i] == '"') i += 1;
            while (i < header_value.len and header_value[i] != ';') : (i += 1) {}
        } else {
            const val_start = i;
            while (i < header_value.len and header_value[i] != ';') : (i += 1) {}
            val = mem.trim(u8, header_value[val_start..i], " \t");
            if (mem.findAny(u8, val, " \t")) |ws| {
                val = val[0..ws];
            }
        }
        if (i < header_value.len and header_value[i] == ';') i += 1;

        if (ascii.eqlIgnoreCase(name, param_name)) {
            return .{ .val = val, .quoted = quoted };
        }
    }
    return null;
}

/// Extracts a named parameter (e.g. `boundary`, `filename`, `name`) from a header value,
/// respecting quoted strings that may contain semicolons or escaped characters.
pub fn extractParam(header_value: []const u8, param_name: []const u8) ?[]const u8 {
    const p = extractParamRaw(header_value, param_name) orelse return null;
    return p.val;
}

fn extractParamAlloc(arena: Allocator, header_value: []const u8, param_name: []const u8) ParseError!?[]const u8 {
    const p = extractParamRaw(header_value, param_name) orelse return null;
    if (!p.quoted or mem.findScalar(u8, p.val, '\\') == null) {
        return p.val;
    }
    return try unescapeQuotedParam(arena, p.val);
}

fn unescapeQuotedParam(arena: Allocator, raw: []const u8) ParseError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            try out.append(arena, raw[i + 1]);
            i += 2;
        } else {
            try out.append(arena, raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

pub fn decodeBody(arena: Allocator, body: []const u8, transfer_encoding: []const u8) ParseError![]const u8 {
    const enc = mem.trim(u8, transfer_encoding, " \t");
    if (ascii.eqlIgnoreCase(enc, "base64")) {
        return decodeBase64(arena, body) catch try arena.dupe(u8, body);
    }
    if (ascii.eqlIgnoreCase(enc, "quoted-printable")) {
        return decodeQuotedPrintable(arena, body, false);
    }
    return arena.dupe(u8, body);
}

pub fn decodeBase64(arena: Allocator, input: []const u8) (error{InvalidCharacter, InvalidPadding, NoSpaceLeft} || Allocator.Error)![]u8 {
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const upper = decoder.calcSizeUpperBound(input.len);
    const buf = try arena.alloc(u8, upper);
    const len = try decoder.decode(buf, input);
    return buf[0..len];
}

pub fn decodeQuotedPrintable(arena: Allocator, input: []const u8, underscore_is_space: bool) ParseError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (underscore_is_space and c == '_') {
            try out.append(arena, ' ');
            i += 1;
            continue;
        }
        if (c == '=') {
            if (i + 1 < input.len and input[i + 1] == '\n') {
                i += 2;
                continue;
            }
            if (i + 2 < input.len and input[i + 1] == '\r' and input[i + 2] == '\n') {
                i += 3;
                continue;
            }
            if (i + 2 < input.len) {
                if (hexVal(input[i + 1])) |hi| {
                    if (hexVal(input[i + 2])) |lo| {
                        try out.append(arena, (hi << 4) | lo);
                        i += 3;
                        continue;
                    }
                }
            }
        }
        try out.append(arena, c);
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

/// Decodes RFC 2047 encoded words (`=?charset?Q?...?=` and `=?charset?B?...?=`).
pub fn decodeEncodedWords(arena: Allocator, input: []const u8) ParseError![]const u8 {
    if (mem.find(u8, input, "=?") == null) {
        return sanitizeUtf8(arena, input);
    }

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var prev_was_encoded = false;
    var interword_ws: usize = 0;

    while (i < input.len) {
        if (i + 2 <= input.len and input[i] == '=' and input[i + 1] == '?') {
            if (parseEncodedWord(arena, input[i..])) |parsed| {
                // RFC 2047 §6.2: ignore literal whitespace strictly between adjacent encoded words.
                if (prev_was_encoded and interword_ws > 0) {
                    out.items.len -= interword_ws;
                }
                try out.appendSlice(arena, parsed.decoded);
                i += parsed.consumed;
                prev_was_encoded = true;
                interword_ws = 0;
                continue;
            }
        }
        const ch = input[i];
        try out.append(arena, ch);
        if (ch == ' ' or ch == '\t') {
            if (prev_was_encoded) interword_ws += 1;
        } else {
            prev_was_encoded = false;
            interword_ws = 0;
        }
        i += 1;
    }

    const raw_out = try out.toOwnedSlice(arena);
    return sanitizeUtf8(arena, raw_out);
}

const EncodedWordResult = struct {
    decoded: []const u8,
    consumed: usize,
};

fn parseEncodedWord(arena: Allocator, slice: []const u8) ?EncodedWordResult {
    // Format: =?charset[*language]?encoding?encoded_text?=
    if (!mem.startsWith(u8, slice, "=?")) return null;
    const q1 = mem.findScalarPos(u8, slice, 2, '?') orelse return null;
    const q2 = mem.findScalarPos(u8, slice, q1 + 1, '?') orelse return null;
    if (q2 != q1 + 2) return null; // Encoding must be single char ('B' or 'Q').
    const end = mem.findPos(u8, slice, q2 + 1, "?=") orelse return null;

    const raw_charset = slice[2..q1];
    const charset = if (mem.findScalar(u8, raw_charset, '*')) |star| raw_charset[0..star] else raw_charset;
    const encoding = ascii.toUpper(slice[q1 + 1]);
    const payload = slice[q2 + 1 .. end];

    const decoded: []const u8 = switch (encoding) {
        'B' => decodeBase64(arena, payload) catch return null,
        'Q' => decodeQuotedPrintable(arena, payload, true) catch return null,
        else => return null,
    };

    const utf8 = convertToUtf8(arena, decoded, charset) catch return null;
    return .{
        .decoded = utf8,
        .consumed = end + 2,
    };
}

const win1252_80_9f = [32]u21{
    0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD,
    0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178,
};

fn isLatin1OrWin1252(charset_raw: []const u8) bool {
    const cs = mem.trim(u8, charset_raw, " \t\"'");
    return ascii.eqlIgnoreCase(cs, "iso-8859-1") or
        ascii.eqlIgnoreCase(cs, "iso8859-1") or
        ascii.eqlIgnoreCase(cs, "iso88591") or
        ascii.eqlIgnoreCase(cs, "latin1") or
        ascii.eqlIgnoreCase(cs, "latin-1") or
        ascii.eqlIgnoreCase(cs, "l1") or
        ascii.eqlIgnoreCase(cs, "cp819") or
        ascii.eqlIgnoreCase(cs, "ibm819") or
        ascii.eqlIgnoreCase(cs, "csisolatin1") or
        ascii.eqlIgnoreCase(cs, "windows-1252") or
        ascii.eqlIgnoreCase(cs, "cp1252") or
        ascii.eqlIgnoreCase(cs, "win-1252");
}

fn isUtf8OrAscii(charset_raw: []const u8) bool {
    const cs = mem.trim(u8, charset_raw, " \t\"'");
    return cs.len == 0 or
        ascii.eqlIgnoreCase(cs, "utf-8") or
        ascii.eqlIgnoreCase(cs, "utf8") or
        ascii.eqlIgnoreCase(cs, "us-ascii") or
        ascii.eqlIgnoreCase(cs, "ascii");
}

/// Converts decoded body/header bytes from `charset` to valid UTF-8.
/// Handles ISO-8859-1 / Latin-1 / Windows-1252 natively, legacy charsets
/// (GB2312 / GBK / GB18030 / Big5 / Shift_JIS / EUC-JP / EUC-KR / etc.) via
/// system `iconv` when enabled, and replaces any remaining invalid UTF-8 bytes
/// with U+FFFD so JSON serialization never degrades `[]const u8` fields into integer arrays.
pub fn convertToUtf8(arena: Allocator, input: []const u8, charset: []const u8) ParseError![]const u8 {
    if (isAllAscii(input)) return input;
    if (isLatin1OrWin1252(charset)) {
        return decodeWindows1252(arena, input);
    }
    if (!isUtf8OrAscii(charset)) {
        if (build_options.use_iconv) {
            if (try decodeWithIconv(arena, input, charset)) |converted| {
                return converted;
            }
        }
    }
    return sanitizeUtf8(arena, input);
}

const iconv_t = *anyopaque;
const iconv_err: iconv_t = @ptrFromInt(std.math.maxInt(usize));
const iconv_failed: usize = std.math.maxInt(usize);

extern "c" fn iconv_open(tocode: [*:0]const u8, fromcode: [*:0]const u8) iconv_t;
extern "c" fn iconv(cd: iconv_t, inbuf: ?*?[*]const u8, inbytesleft: *usize, outbuf: ?*?[*]u8, outbytesleft: *usize) usize;
extern "c" fn iconv_close(cd: iconv_t) c_int;

fn normalizeIconvCharset(arena: Allocator, charset_raw: []const u8) ParseError![]const [:0]const u8 {
    const cs = mem.trim(u8, charset_raw, " \t\"'");
    if (ascii.eqlIgnoreCase(cs, "gb2312") or
        ascii.eqlIgnoreCase(cs, "csgb2312") or
        ascii.eqlIgnoreCase(cs, "gb_2312") or
        ascii.eqlIgnoreCase(cs, "gb_2312-80") or
        ascii.eqlIgnoreCase(cs, "gbk") or
        ascii.eqlIgnoreCase(cs, "cp936") or
        ascii.eqlIgnoreCase(cs, "ms936") or
        ascii.eqlIgnoreCase(cs, "x-gbk"))
    {
        return &.{ "GB18030", "GBK", "GB2312" };
    }
    if (ascii.eqlIgnoreCase(cs, "big5") or ascii.eqlIgnoreCase(cs, "csbig5") or ascii.eqlIgnoreCase(cs, "big5-hkscs")) {
        return &.{ "BIG5-HKSCS", "BIG5" };
    }
    if (ascii.eqlIgnoreCase(cs, "shift_jis") or ascii.eqlIgnoreCase(cs, "shift-jis") or ascii.eqlIgnoreCase(cs, "sjis") or ascii.eqlIgnoreCase(cs, "x-sjis")) {
        return &.{ "CP932", "SHIFT_JIS" };
    }
    if (ascii.eqlIgnoreCase(cs, "ks_c_5601-1987") or ascii.eqlIgnoreCase(cs, "ks_c_5601-1989") or ascii.eqlIgnoreCase(cs, "ksc5601") or ascii.eqlIgnoreCase(cs, "x-euc-kr")) {
        return &.{ "EUC-KR", "CP949" };
    }
    const z = try arena.alloc(u8, cs.len + 1);
    @memcpy(z[0..cs.len], cs);
    z[cs.len] = 0;
    const list = try arena.alloc([:0]const u8, 1);
    list[0] = z[0..cs.len :0];
    return list;
}

fn decodeWithIconv(arena: Allocator, input: []const u8, charset: []const u8) ParseError!?[]const u8 {
    if (input.len == 0) return input;
    const candidates = try normalizeIconvCharset(arena, charset);
    var cd: iconv_t = iconv_err;
    for (candidates) |cand| {
        cd = iconv_open("UTF-8", cand.ptr);
        if (cd != iconv_err) break;
    }
    if (cd == iconv_err) return null;
    defer _ = iconv_close(cd);

    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, input.len * 2 + 16);

    var in_ptr: ?[*]const u8 = input.ptr;
    var in_left: usize = input.len;

    while (in_left > 0) {
        if (out.capacity - out.items.len < 16) {
            try out.ensureTotalCapacity(arena, out.capacity + @max(in_left * 2, 64));
        }
        const avail = out.capacity - out.items.len;
        var out_ptr: ?[*]u8 = out.items.ptr + out.items.len;
        var out_left: usize = avail;
        const rc = iconv(cd, &in_ptr, &in_left, &out_ptr, &out_left);
        out.items.len += avail - out_left;
        if (rc != iconv_failed) break;

        const err_no = std.c._errno().*;
        if (err_no == @intFromEnum(std.c.E.@"2BIG")) {
            try out.ensureTotalCapacity(arena, out.capacity * 2 + 64);
            continue;
        }
        if (err_no == @intFromEnum(std.c.E.ILSEQ) or err_no == @intFromEnum(std.c.E.INVAL)) {
            try out.appendSlice(arena, "\xEF\xBF\xBD");
            if (in_ptr) |p| in_ptr = p + 1;
            in_left -= 1;
            continue;
        }
        break;
    }

    // Flush any remaining shift-state bytes (e.g. ISO-2022-JP).
    while (true) {
        if (out.capacity - out.items.len < 16) {
            try out.ensureTotalCapacity(arena, out.capacity + 64);
        }
        const avail = out.capacity - out.items.len;
        var out_ptr: ?[*]u8 = out.items.ptr + out.items.len;
        var out_left: usize = avail;
        const rc = iconv(cd, null, &in_left, &out_ptr, &out_left);
        out.items.len += avail - out_left;
        if (rc == iconv_failed and std.c._errno().* == @intFromEnum(std.c.E.@"2BIG")) {
            try out.ensureTotalCapacity(arena, out.capacity * 2 + 64);
            continue;
        }
        break;
    }

    return try sanitizeUtf8(arena, try out.toOwnedSlice(arena));
}

fn isAllAscii(input: []const u8) bool {
    for (input) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

fn decodeWindows1252(arena: Allocator, input: []const u8) ParseError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, input.len);
    for (input) |b| {
        if (b < 0x80) {
            try out.append(arena, b);
        } else {
            const cp: u21 = if (b < 0xA0) win1252_80_9f[b - 0x80] else b;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            try out.appendSlice(arena, buf[0..n]);
        }
    }
    return out.toOwnedSlice(arena);
}

/// Guarantees valid UTF-8 by replacing invalid byte sequences with U+FFFD.
pub fn sanitizeUtf8(arena: Allocator, input: []const u8) ParseError![]const u8 {
    if (isAllAscii(input) or std.unicode.utf8ValidateSlice(input)) return input;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, input.len);
    var i: usize = 0;
    while (i < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch {
            try out.appendSlice(arena, "\xEF\xBF\xBD");
            i += 1;
            continue;
        };
        if (i + seq_len > input.len) {
            try out.appendSlice(arena, "\xEF\xBF\xBD");
            i += 1;
            continue;
        }
        if (std.unicode.utf8Decode(input[i .. i + seq_len])) |_| {
            try out.appendSlice(arena, input[i .. i + seq_len]);
            i += seq_len;
        } else |_| {
            try out.appendSlice(arena, "\xEF\xBF\xBD");
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn trimTrailingCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') {
        return line[0 .. line.len - 1];
    }
    return line;
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn normalizeContentId(raw: []const u8) []const u8 {
    var s = mem.trim(u8, raw, " \t\r\n");
    if (s.len >= 2 and s[0] == '<' and s[s.len - 1] == '>') {
        s = mem.trim(u8, s[1 .. s.len - 1], " \t");
    }
    return s;
}

fn isSafeMediaType(mt: []const u8) bool {
    if (mt.len == 0 or mt.len > 64) return false;
    for (mt) |c| {
        const ok = ascii.isAlphanumeric(c) or c == '/' or c == '+' or c == '-' or c == '.';
        if (!ok) return false;
    }
    return true;
}

fn isCidDelimiter(c: u8) bool {
    return c == '"' or c == '\'' or c == ')' or c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '>';
}

fn replaceCidUrls(arena: Allocator, html: []const u8, inlines: []const InlinePart) ParseError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var changed = false;

    while (i < html.len) {
        if (i + 4 <= html.len and ascii.eqlIgnoreCase(html[i .. i + 4], "cid:")) {
            const rest = html[i + 4 ..];
            var matched: ?InlinePart = null;
            for (inlines) |item| {
                if (rest.len >= item.cid.len and ascii.eqlIgnoreCase(rest[0..item.cid.len], item.cid)) {
                    const after_idx = item.cid.len;
                    if (after_idx == rest.len or isCidDelimiter(rest[after_idx])) {
                        matched = item;
                        break;
                    }
                }
            }
            if (matched) |item| {
                const enc = std.base64.standard.Encoder;
                const b64_len = enc.calcSize(item.data.len);
                const b64_buf = try arena.alloc(u8, b64_len);
                const b64 = enc.encode(b64_buf, item.data);
                try out.appendSlice(arena, "data:");
                try out.appendSlice(arena, item.content_type);
                try out.appendSlice(arena, ";base64,");
                try out.appendSlice(arena, b64);
                i += 4 + item.cid.len;
                changed = true;
                continue;
            }
        }
        try out.append(arena, html[i]);
        i += 1;
    }
    if (!changed) return html;
    return out.toOwnedSlice(arena);
}

test "parse simple plain text email with folded header" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        "From: Alice <alice@example.com>\r\n" ++
        "To: Bob <bob@example.com>\r\n" ++
        "Subject: Hello\r\n" ++
        " World\r\n" ++
        "Date: Wed, 23 Dec 2026 10:00:00 -0800\r\n" ++
        "Message-ID: <abc@example.com>\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "\r\n" ++
        "Hi Bob!\r\n";

    const email = try parseEmail(arena, raw);
    try std.testing.expectEqualStrings("Alice <alice@example.com>", email.from);
    try std.testing.expectEqualStrings("Bob <bob@example.com>", email.to);
    try std.testing.expectEqualStrings("Hello World", email.subject);
    try std.testing.expectEqualStrings("<abc@example.com>", email.message_id);
    try std.testing.expectEqualStrings("Hi Bob!\r\n", email.text_body.?);
    try std.testing.expect(email.html_body == null);
    try std.testing.expectEqual(@as(usize, 0), email.attachments.len);
}

test "decode RFC 2047 Q and B encoded words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const q = try decodeEncodedWords(arena, "=?UTF-8?Q?Hello_World!?=");
    try std.testing.expectEqualStrings("Hello World!", q);

    const b = try decodeEncodedWords(arena, "=?UTF-8?B?SGVsbG8gV29ybGQ=?=");
    try std.testing.expectEqualStrings("Hello World", b);

    const adj = try decodeEncodedWords(arena, "=?UTF-8?Q?Zig_?= =?UTF-8?Q?0.17?=");
    try std.testing.expectEqualStrings("Zig 0.17", adj);
}

test "parse multipart mixed email with text, html, and attachment" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        "From: sender@example.com\r\n" ++
        "Subject: Report\r\n" ++
        "Content-Type: multipart/mixed; boundary=\"BOUND123\"\r\n" ++
        "\r\n" ++
        "--BOUND123\r\n" ++
        "Content-Type: multipart/alternative; boundary=ALT456\r\n" ++
        "\r\n" ++
        "--ALT456\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Transfer-Encoding: quoted-printable\r\n" ++
        "\r\n" ++
        "Hello =\r\n" ++
        "from QP=21\r\n" ++
        "--ALT456\r\n" ++
        "Content-Type: text/html; charset=utf-8\r\n" ++
        "\r\n" ++
        "<p>Hello HTML</p>\r\n" ++
        "--ALT456--\r\n" ++
        "--BOUND123\r\n" ++
        "Content-Type: application/pdf; name=\"report.pdf\"\r\n" ++
        "Content-Disposition: attachment; filename=\"report.pdf\"\r\n" ++
        "Content-Transfer-Encoding: base64\r\n" ++
        "\r\n" ++
        "SGVsbG8=\r\n" ++
        "--BOUND123--\r\n";

    const email = try parseEmail(arena, raw);
    try std.testing.expectEqualStrings("Report", email.subject);
    try std.testing.expectEqualStrings("Hello from QP!", email.text_body.?);
    try std.testing.expectEqualStrings("<p>Hello HTML</p>", email.html_body.?);
    try std.testing.expectEqual(@as(usize, 1), email.attachments.len);
    try std.testing.expectEqualStrings("report.pdf", email.attachments[0].filename);
    try std.testing.expectEqualStrings("application/pdf", email.attachments[0].content_type);
    try std.testing.expectEqual(@as(usize, 5), email.attachments[0].size);
}

test "splitHeaderAndBody prefers earliest terminator and extractParam preserves quoted semicolons" {
    const mixed = "Subject: Test\n\nBody line 1\r\n\r\nBody line 2";
    const split = splitHeaderAndBody(mixed);
    try std.testing.expectEqualStrings("Subject: Test", split.headers);
    try std.testing.expectEqualStrings("Body line 1\r\n\r\nBody line 2", split.body);

    const ct = "application/pdf; name=\"a;b.pdf\"; charset=utf-8";
    try std.testing.expectEqualStrings("a;b.pdf", extractParam(ct, "name").?);
    try std.testing.expectEqualStrings("utf-8", extractParam(ct, "charset").?);

    // Reject boundary line with trailing non-padding characters.
    try std.testing.expect(findBoundaryLine("--BOUND extra\r\n", 0, "--BOUND") == null);
    try std.testing.expect(findBoundaryLine("--BOUND  \r\n", 0, "--BOUND") == 0);
    try std.testing.expect(findBoundaryLine("--BOUND--\r\n", 0, "--BOUND") == 0);
}

test "convert iso-8859-1 and windows-1252 emails and headers to valid UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        "Subject: =?ISO-8859-1?Q?Order_2=D7_rice_=92test=92?=\r\n" ++
        "Content-Type: multipart/alternative; boundary=\"B\"\r\n" ++
        "\r\n" ++
        "--B\r\n" ++
        "Content-Type: text/plain; charset=iso-8859-1\r\n" ++
        "Content-Transfer-Encoding: quoted-printable\r\n" ++
        "\r\n" ++
        "Qty: 2=D7 item\r\n" ++
        "--B\r\n" ++
        "Content-Type: text/html; charset=iso-8859-1\r\n" ++
        "Content-Transfer-Encoding: quoted-printable\r\n" ++
        "\r\n" ++
        "<p>2=D7=A0item</p>\r\n" ++
        "--B--\r\n";

    const email = try parseEmail(arena, raw);
    try std.testing.expectEqualStrings("Order 2× rice ’test’", email.subject);
    try std.testing.expectEqualStrings("Qty: 2× item", email.text_body.?);
    try std.testing.expectEqualStrings("<p>2×\u{00A0}item</p>", email.html_body.?);

    const json = try std.json.Stringify.valueAlloc(arena, email, .{});
    try std.testing.expect(mem.find(u8, json, "\"text_body\":\"Qty: 2× item\"") != null);
    try std.testing.expect(mem.find(u8, json, "\"html_body\":\"<p>2×\u{00A0}item</p>\"") != null);

    // Unknown charset with invalid UTF-8 bytes falls back to U+FFFD rather than JSON byte arrays.
    const sanitized = try convertToUtf8(arena, "ok\xFFbad", "unknown-charset");
    try std.testing.expectEqualStrings("ok\xEF\xBF\xBDbad", sanitized);
}

test "decode GB2312/GBK/GB18030 RFC 2047 header and body via iconv" {
    if (!build_options.use_iconv) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        "From: =?gb2312?B?v7XE3SDB9Q==?= <connie-l@outlook.com>\r\n" ++
        "Subject: =?GBK?B?suLK1A==?=\r\n" ++
        "Content-Type: text/plain; charset=\"gb2312\"\r\n" ++
        "Content-Transfer-Encoding: base64\r\n" ++
        "\r\n" ++
        "v7XE3SDB9Q==\r\n";

    const email = try parseEmail(arena, raw);
    try std.testing.expectEqualStrings("康妮 刘 <connie-l@outlook.com>", email.from);
    try std.testing.expectEqualStrings("测试", email.subject);
    try std.testing.expectEqualStrings("康妮 刘", email.text_body.?);
}

test "inline cid images render as data URIs and stay out of attachments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        "Subject: Inline Logo\r\n" ++
        "Content-Type: multipart/related; boundary=\"REL\"\r\n" ++
        "\r\n" ++
        "--REL\r\n" ++
        "Content-Type: text/html; charset=utf-8\r\n" ++
        "\r\n" ++
        "<img src=\"cid:logo@example.com\"><img src=\"cid:logo@example.com2\">\r\n" ++
        "--REL\r\n" ++
        "Content-Type: image/png\r\n" ++
        "Content-Disposition: inline\r\n" ++
        "Content-ID: <logo@example.com>\r\n" ++
        "Content-Transfer-Encoding: base64\r\n" ++
        "\r\n" ++
        "iVBORw==\r\n" ++
        "--REL\r\n" ++
        "Content-Type: application/pdf; name=\"doc.pdf\"\r\n" ++
        "Content-Disposition: attachment; filename=\"doc.pdf\"\r\n" ++
        "Content-Transfer-Encoding: base64\r\n" ++
        "\r\n" ++
        "SGVsbG8=\r\n" ++
        "--REL--\r\n";

    const email = try parseEmail(arena, raw);
    try std.testing.expectEqual(@as(usize, 1), email.attachments.len);
    try std.testing.expectEqualStrings("doc.pdf", email.attachments[0].filename);
    try std.testing.expect(mem.find(u8, email.html_body.?, "src=\"data:image/png;base64,iVBORw==\"") != null);
    // Prefix match must not rewrite cid:logo@example.com2.
    try std.testing.expect(mem.find(u8, email.html_body.?, "src=\"cid:logo@example.com2\"") != null);
}

test "parseMultipart handles empty back-to-back parts without panicking" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][]const u8{
        "Content-Type: multipart/mixed; boundary=\"B\"\r\n\r\n--B\r\n--B--\r\n",
        "Content-Type: multipart/mixed; boundary=\"B\"\n\n--B\n--B--\n",
        "Content-Type: multipart/mixed; boundary=\"B\"\r\n\r\n--B\r\n--B\r\n",
        "Content-Type: multipart/mixed; boundary=\"B\"\r\n\r\n--B\r\n--B\r\nContent-Type: text/plain\r\n\r\nHi\r\n--B--\r\n",
    };

    for (cases) |raw| {
        const email = try parseEmail(arena, raw);
        try std.testing.expect(email.text_body != null);
        try std.testing.expect(std.unicode.utf8ValidateSlice(email.text_body.?));
    }
}

test "decodeEncodedWords enforces valid UTF-8 and strips RFC 2231 language suffix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const malformed = try decodeEncodedWords(arena, "bad=?x\xFF");
    try std.testing.expect(std.unicode.utf8ValidateSlice(malformed));
    try std.testing.expectEqualStrings("bad=?x\xEF\xBF\xBD", malformed);

    const mixed = try decodeEncodedWords(arena, "=?UTF-8?Q?hi?= \xFF =?UTF-8?Q?ok?=");
    try std.testing.expect(std.unicode.utf8ValidateSlice(mixed));
    try std.testing.expectEqualStrings("hi \xEF\xBF\xBD ok", mixed);

    const rfc2231 = try decodeEncodedWords(arena, "=?ISO-8859-1*en?Q?2=D7?=");
    try std.testing.expectEqualStrings("2×", rfc2231);

    const win_lang = try decodeEncodedWords(arena, "=?windows-1252*en-US?Q?=93hello=94?=");
    try std.testing.expectEqualStrings("“hello”", win_lang);
}

test "malformed multipart without boundary sanitizes and converts fallback body to valid UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw_invalid_utf8 =
        "Subject: Broken\r\n" ++
        "Content-Type: multipart/mixed\r\n" ++
        "\r\n" ++
        "raw\xFFbody";
    const email_utf8 = try parseEmail(arena, raw_invalid_utf8);
    try std.testing.expect(email_utf8.text_body != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(email_utf8.text_body.?));
    try std.testing.expectEqualStrings("raw\xEF\xBF\xBDbody", email_utf8.text_body.?);

    const raw_latin1 =
        "Subject: Broken Latin1\r\n" ++
        "Content-Type: multipart/mixed; charset=iso-8859-1\r\n" ++
        "Content-Transfer-Encoding: quoted-printable\r\n" ++
        "\r\n" ++
        "2=D7=A0item";
    const email_latin1 = try parseEmail(arena, raw_latin1);
    try std.testing.expectEqualStrings("2×\u{00A0}item", email_latin1.text_body.?);
}

test "extractParam preserves signature while parseEntity unescapes quoted filename and name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const disp = "attachment; filename=\"a\\\"b\\\\c.txt\"";
    try std.testing.expectEqualStrings("a\\\"b\\\\c.txt", extractParam(disp, "filename").?);

    const raw =
        "Subject: Escaped Filename\r\n" ++
        "Content-Type: multipart/mixed; boundary=\"B\"\r\n" ++
        "\r\n" ++
        "--B\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "hello\r\n" ++
        "--B\r\n" ++
        "Content-Type: application/octet-stream; name=\"x\\\"y\\\\z.bin\"\r\n" ++
        "Content-Disposition: attachment; filename=\"a\\\"b\\\\c.txt\"\r\n" ++
        "\r\n" ++
        "data\r\n" ++
        "--B\r\n" ++
        "Content-Type: application/octet-stream; name=\"n\\\"m\\\\k.bin\"\r\n" ++
        "\r\n" ++
        "123\r\n" ++
        "--B--\r\n";

    const email = try parseEmail(arena, raw);
    try std.testing.expectEqual(@as(usize, 2), email.attachments.len);
    try std.testing.expectEqualStrings("a\"b\\c.txt", email.attachments[0].filename);
    try std.testing.expectEqualStrings("n\"m\\k.bin", email.attachments[1].filename);
}

test "message/rfc822 attached or forwarded parts are recorded in attachments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        "Subject: Fwd: Report\r\n" ++
        "Content-Type: multipart/mixed; boundary=\"FWD\"\r\n" ++
        "\r\n" ++
        "--FWD\r\n" ++
        "Content-Type: text/plain; charset=utf-8\r\n" ++
        "\r\n" ++
        "See attached message.\r\n" ++
        "--FWD\r\n" ++
        "Content-Type: message/rfc822\r\n" ++
        "\r\n" ++
        "From: bob@example.com\r\nSubject: Inner\r\n\r\nInner body\r\n" ++
        "--FWD\r\n" ++
        "Content-Type: message/rfc822; name=\"inner.eml\"\r\n" ++
        "Content-Disposition: attachment; filename=\"fwd.eml\"\r\n" ++
        "\r\n" ++
        "From: carol@example.com\r\n\r\nHi\r\n" ++
        "--FWD--\r\n";

    const email = try parseEmail(arena, raw);
    try std.testing.expectEqualStrings("See attached message.", email.text_body.?);
    try std.testing.expectEqual(@as(usize, 2), email.attachments.len);
    try std.testing.expectEqualStrings("unnamed", email.attachments[0].filename);
    try std.testing.expectEqualStrings("message/rfc822", email.attachments[0].content_type);
    try std.testing.expectEqualStrings("fwd.eml", email.attachments[1].filename);
    try std.testing.expectEqualStrings("message/rfc822", email.attachments[1].content_type);
}
