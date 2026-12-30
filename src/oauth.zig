//! OAuth 2 authorization-code flow (PKCE) and managed refresh credentials.
const std = @import("std");
const config = @import("cairn_config.zig");
const credentials = @import("credential_store.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Provider = config.Provider;
const private_file: Io.File.Permissions = .fromMode(0o600);
const private_dir: Io.File.Permissions = .fromMode(0o700);

pub const Client = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    redirect_uri: []const u8,
};

pub const Request = struct {
    provider: Provider,
    email: []const u8,
    sync_contacts: bool = false,
    sync_calendar: bool = false,
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
};

pub const Token = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    expires_in: i64 = 3600,
    token_type: ?[]const u8 = null,
    scope: ?[]const u8 = null,
};

pub const Record = struct {
    provider: Provider,
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    refresh_token: []const u8,
    access_token: []const u8,
    expires_at: i64,
    scope: []const u8,
    outlook_folders: ?config.OutlookFolders = null,
    outlook_imap_access_token: ?[]const u8 = null,
    outlook_imap_expires_at: i64 = 0,
};

const google_authorize = "https://accounts.google.com/o/oauth2/v2/auth";
const google_token = "https://oauth2.googleapis.com/token";
const microsoft_authorize = "https://login.microsoftonline.com/common/oauth2/v2.0/authorize";
const microsoft_token = "https://login.microsoftonline.com/common/oauth2/v2.0/token";
pub const outlook_imap_scope = "https://outlook.office.com/IMAP.AccessAsUser.All";
const Audience = enum { mail, outlook_imap };

pub fn supported(provider: Provider) bool {
    return provider == .gmail or provider == .outlook;
}

fn tokenEndpoint(provider: Provider) ![]const u8 {
    return switch (provider) {
        .gmail => google_token,
        .outlook => microsoft_token,
        .icloud => error.OAuthUnsupported,
    };
}

fn mailScopes(arena: Allocator, provider: Provider, contacts: bool, calendar: bool) ![]const u8 {
    const base: []const u8, const contact_scope: []const u8, const calendar_scope: []const u8 = switch (provider) {
        .gmail => .{ "openid email https://mail.google.com/", " https://www.googleapis.com/auth/contacts", " https://www.googleapis.com/auth/calendar" },
        .outlook => .{ "openid email offline_access User.Read Mail.ReadWrite Mail.Send", " Contacts.ReadWrite", " Calendars.ReadWrite" },
        .icloud => return error.OAuthUnsupported,
    };
    return std.mem.concat(arena, u8, &.{ base, if (contacts) contact_scope else "", if (calendar) calendar_scope else "" });
}

pub fn scopes(arena: Allocator, provider: Provider, contacts: bool, calendar: bool) ![]const u8 {
    const mail_scopes = try mailScopes(arena, provider, contacts, calendar);
    if (provider != .outlook) return mail_scopes;
    // The Microsoft authorization endpoint can consent to both resources.
    // Token requests below always select a single resource audience.
    return std.mem.concat(arena, u8, &.{ mail_scopes, " ", outlook_imap_scope });
}

const Param = struct { []const u8, []const u8 };

fn form(arena: Allocator, params: []const Param) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (params, 0..) |param, index| {
        if (index > 0) try result.append(arena, '&');
        try result.appendSlice(arena, param[0]);
        try result.append(arena, '=');
        for (param[1]) |c| {
            if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null) {
                try result.append(arena, c);
            } else {
                try result.append(arena, '%');
                const hex = std.fmt.bytesToHex([_]u8{c}, .upper);
                try result.appendSlice(arena, &hex);
            }
        }
    }
    return result.items;
}

fn randomUrlSafe(arena: Allocator, io: Io) ![]const u8 {
    var bytes: [32]u8 = undefined;
    try io.randomSecure(&bytes);
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const result = try arena.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(result, &bytes);
}

pub fn challenge(arena: Allocator, verifier: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const result = try arena.alloc(u8, encoder.calcSize(digest.len));
    return encoder.encode(result, &digest);
}

pub fn authorizationUrl(arena: Allocator, provider: Provider, client: Client, email: []const u8, scope: []const u8, state: []const u8, verifier: []const u8) ![]const u8 {
    var params: std.ArrayList(Param) = .empty;
    try params.appendSlice(arena, &.{
        .{ "client_id", client.client_id },
        .{ "redirect_uri", client.redirect_uri },
        .{ "response_type", "code" },
        .{ "scope", scope },
        .{ "state", state },
        .{ "code_challenge_method", "S256" },
        .{ "code_challenge", try challenge(arena, verifier) },
        .{ "login_hint", email },
    });
    const endpoint = switch (provider) {
        .gmail => blk: {
            try params.appendSlice(arena, &.{ .{ "access_type", "offline" }, .{ "prompt", "consent" } });
            break :blk google_authorize;
        },
        .outlook => blk: {
            try params.appendSlice(arena, &.{ .{ "response_mode", "query" }, .{ "prompt", "select_account" } });
            break :blk microsoft_authorize;
        },
        .icloud => return error.OAuthUnsupported,
    };
    return std.fmt.allocPrint(arena, "{s}?{s}", .{ endpoint, try form(arena, params.items) });
}

fn validSecret(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 128 * 1024) return false;
    for (raw) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

pub fn resolveClient(arena: Allocator, io: Io, req: Request, configured: ?config.OAuthClient, default_redirect: []const u8) !Client {
    if (!supported(req.provider)) return error.OAuthUnsupported;
    const id = req.client_id orelse if (configured) |c| c.client_id else return error.OAuthClientMissing;
    if (!validSecret(id) or id.len > 1024) return error.OAuthClientMissing;
    var secret = req.client_secret;
    if (secret == null) {
        if (configured) |c| {
            if (req.client_id == null or std.mem.eql(u8, id, c.client_id)) {
                if (c.client_secret_keyring) |item| {
                    secret = try credentials.readKeyring(arena, io, item) orelse return error.OAuthClientMissing;
                } else if (c.client_secret_command) |secret_cmd| {
                    const result = try std.process.run(arena, io, .{
                        .argv = &.{ "/bin/sh", "-c", secret_cmd },
                        .stdout_limit = .limited(4096),
                        .stderr_limit = .limited(4096),
                        .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
                    });
                    if (result.term != .exited or result.term.exited != 0) return error.OAuthClientMissing;
                    secret = std.mem.trimEnd(u8, result.stdout, "\r\n");
                }
            }
        }
    }
    if (secret) |s| if (!validSecret(s) or s.len > 4096) return error.OAuthClientMissing;
    const redirect = if (configured) |c| c.redirect_uri orelse default_redirect else default_redirect;
    return .{ .client_id = id, .client_secret = secret, .redirect_uri = redirect };
}

fn requestJson(arena: Allocator, io: Io, url: []const u8, payload: ?[]const u8, bearer: ?[]const u8) ![]const u8 {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const uri = try std.Uri.parse(url);
    const auth = if (bearer) |token| blk: {
        if (!validSecret(token)) return error.OAuthInvalidResponse;
        break :blk try std.fmt.allocPrint(arena, "Bearer {s}", .{token});
    } else null;
    var req = try client.request(if (payload != null) .POST else .GET, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .authorization = if (auth) |value| .{ .override = value } else .omit,
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = if (payload != null) &.{.{ .name = "content-type", .value = "application/x-www-form-urlencoded" }} else &.{},
    });
    defer req.deinit();
    if (payload) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var writer = try req.sendBodyUnflushed(&.{});
        try writer.writer.writeAll(body);
        try writer.end();
        try req.connection.?.flush();
    } else try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    if (response.head.status != .ok) return error.OAuthProviderRejected;
    var buffer: [4096]u8 = undefined;
    return response.reader(&buffer).allocRemaining(arena, .limited(128 * 1024));
}

fn parseToken(arena: Allocator, json: []const u8) !Token {
    const token = std.json.parseFromSliceLeaky(Token, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.OAuthInvalidResponse;
    if (!validSecret(token.access_token) or token.expires_in < 1 or token.expires_in > 366 * 86400) return error.OAuthInvalidResponse;
    if (token.token_type) |kind| if (!std.ascii.eqlIgnoreCase(kind, "Bearer")) return error.OAuthInvalidResponse;
    if (token.refresh_token) |refresh| if (!validSecret(refresh)) return error.OAuthInvalidResponse;
    return token;
}

const Transport = *const fn (Allocator, Io, []const u8, ?[]const u8, ?[]const u8) anyerror![]const u8;

fn exchange(arena: Allocator, io: Io, provider: Provider, client: Client, code: []const u8, verifier: []const u8, scope: []const u8, transport: Transport) !Token {
    var params: std.ArrayList(Param) = .empty;
    try params.appendSlice(arena, &.{
        .{ "grant_type", "authorization_code" },
        .{ "client_id", client.client_id },
        .{ "code", code },
        .{ "code_verifier", verifier },
        .{ "redirect_uri", client.redirect_uri },
    });
    if (client.client_secret) |s| try params.append(arena, .{ "client_secret", s });
    if (provider == .outlook) try params.append(arena, .{ "scope", scope });
    return parseToken(arena, try transport(arena, io, try tokenEndpoint(provider), try form(arena, params.items), null));
}

fn verifyIdentity(arena: Allocator, io: Io, provider: Provider, email: []const u8, token: []const u8) !void {
    switch (provider) {
        .gmail => {
            const json = try requestJson(arena, io, "https://openidconnect.googleapis.com/v1/userinfo", null, token);
            const user = std.json.parseFromSliceLeaky(struct { email: []const u8, email_verified: bool = false }, arena, json, .{ .ignore_unknown_fields = true }) catch return error.OAuthInvalidResponse;
            if (!user.email_verified or !std.ascii.eqlIgnoreCase(user.email, email)) return error.OAuthIdentityMismatch;
        },
        .outlook => {
            const json = try requestJson(arena, io, "https://graph.microsoft.com/v1.0/me?$select=mail,userPrincipalName", null, token);
            const user = std.json.parseFromSliceLeaky(struct { mail: ?[]const u8 = null, userPrincipalName: ?[]const u8 = null }, arena, json, .{ .ignore_unknown_fields = true }) catch return error.OAuthInvalidResponse;
            const mail_matches = if (user.mail) |mail| std.ascii.eqlIgnoreCase(mail, email) else false;
            const upn_matches = if (user.userPrincipalName) |upn| std.ascii.eqlIgnoreCase(upn, email) else false;
            if (!mail_matches and !upn_matches) return error.OAuthIdentityMismatch;
        },
        .icloud => return error.OAuthUnsupported,
    }
}

fn reference(arena: Allocator, provider: Provider, email: []const u8) !config.Keyring {
    const service = switch (provider) {
        .gmail => "com.cairn.oauth.google.key",
        .outlook => "com.cairn.oauth.microsoft.key",
        .icloud => return error.OAuthUnsupported,
    };
    return .{ .service = service, .account = try std.ascii.allocLowerString(arena, email) };
}

const Location = struct {
    ref: config.Keyring,
    file: []const u8,
    lock: []const u8,
    identity: []const u8,
};

fn location(arena: Allocator, io: Io, root: []const u8, provider: Provider, email: []const u8) !Location {
    const ref = try reference(arena, provider, email);
    const dir = try std.fs.path.join(arena, &.{ root, "credentials" });
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir, private_dir);
    const identity = try std.fmt.allocPrint(arena, "{s}/{s}", .{ ref.service, ref.account });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    const key = std.fmt.bytesToHex(digest, .lower);
    return .{
        .ref = ref,
        .identity = identity,
        .file = try std.fmt.allocPrint(arena, "{s}/oauth-{s}.token", .{ dir, key }),
        .lock = try std.fmt.allocPrint(arena, "{s}/oauth-{s}.lock", .{ dir, key }),
    };
}

// The system security CLI accepts only short interactive commands. Keep a
// small stable encryption key in the platform keyring and atomically rotate
// the authenticated, encrypted token record on disk. No refresh token is
// lost if a write fails partway through, and no large secret goes in argv.
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const envelope_magic = "CAIRNOAUTH1";

fn decodeKey(encoded: []const u8) ![Aead.key_length]u8 {
    var key: [Aead.key_length]u8 = undefined;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    if ((decoder.calcSizeForSlice(encoded) catch return error.OAuthAuthorizationRequired) != key.len) return error.OAuthAuthorizationRequired;
    decoder.decode(&key, encoded) catch return error.OAuthAuthorizationRequired;
    return key;
}

fn seal(arena: Allocator, io: Io, key: [Aead.key_length]u8, identity: []const u8, plaintext: []const u8) ![]const u8 {
    var nonce: [Aead.nonce_length]u8 = undefined;
    try io.randomSecure(&nonce);
    const header = envelope_magic.len + nonce.len + Aead.tag_length;
    const output = try arena.alloc(u8, header + plaintext.len);
    @memcpy(output[0..envelope_magic.len], envelope_magic);
    @memcpy(output[envelope_magic.len..][0..nonce.len], &nonce);
    const tag = output[envelope_magic.len + nonce.len ..][0..Aead.tag_length];
    Aead.encrypt(output[header..], tag, plaintext, identity, nonce, key);
    return output;
}

fn unseal(arena: Allocator, key: [Aead.key_length]u8, identity: []const u8, ciphertext: []const u8) ![]const u8 {
    const header = envelope_magic.len + Aead.nonce_length + Aead.tag_length;
    if (ciphertext.len < header or !std.mem.startsWith(u8, ciphertext, envelope_magic)) return error.OAuthAuthorizationRequired;
    const nonce = ciphertext[envelope_magic.len..][0..Aead.nonce_length].*;
    const tag = ciphertext[envelope_magic.len + Aead.nonce_length ..][0..Aead.tag_length].*;
    const plain = try arena.alloc(u8, ciphertext.len - header);
    Aead.decrypt(plain, ciphertext[header..], tag, identity, nonce, key) catch return error.OAuthAuthorizationRequired;
    return plain;
}

fn readRecord(arena: Allocator, io: Io, loc: Location) !Record {
    const bytes = Io.Dir.cwd().readFileAlloc(io, loc.file, arena, .limited(512 * 1024)) catch return error.OAuthAuthorizationRequired;
    const raw = if (std.mem.startsWith(u8, bytes, envelope_magic)) blk: {
        const encoded = try credentials.readKeyring(arena, io, loc.ref) orelse return error.OAuthAuthorizationRequired;
        break :blk try unseal(arena, try decodeKey(encoded), loc.identity, bytes);
    } else if (builtin.os.tag == .linux) bytes else return error.OAuthAuthorizationRequired;
    return std.json.parseFromSliceLeaky(Record, arena, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch error.OAuthAuthorizationRequired;
}

fn writeRecord(arena: Allocator, io: Io, loc: Location, record: Record) !void {
    const raw = try std.json.Stringify.valueAlloc(arena, record, .{});
    const key: ?[Aead.key_length]u8 = if (try credentials.readKeyring(arena, io, loc.ref)) |encoded|
        try decodeKey(encoded)
    else blk: {
        var generated: [Aead.key_length]u8 = undefined;
        try io.randomSecure(&generated);
        const encoder = std.base64.url_safe_no_pad.Encoder;
        var encoded: [encoder.calcSize(Aead.key_length)]u8 = undefined;
        const value = encoder.encode(&encoded, &generated);
        if (try credentials.storeManagedKeyring(arena, io, loc.ref, value)) break :blk generated;
        if (builtin.os.tag != .linux) return error.CredentialStoreUnavailable;
        break :blk null;
    };
    const stored = if (key) |value| try seal(arena, io, value, loc.identity, raw) else raw;
    var file = try Io.Dir.cwd().createFileAtomic(io, loc.file, .{ .permissions = private_file, .replace = true });
    defer file.deinit(io);
    try file.file.setPermissions(io, private_file);
    try file.file.writeStreamingAll(io, stored);
    try file.file.sync(io);
    try file.replace(io);
}

fn lockLocation(io: Io, loc: Location) !Io.File {
    return Io.Dir.createFileAbsolute(io, loc.lock, .{ .truncate = false, .permissions = private_file, .lock = .exclusive });
}

fn graphFolder(arena: Allocator, io: Io, access: []const u8, folder: []const u8) ![]const u8 {
    const url = try std.fmt.allocPrint(arena, "https://graph.microsoft.com/v1.0/me/mailFolders/{s}?$select=displayName", .{folder});
    const json = try requestJson(arena, io, url, null, access);
    const value = std.json.parseFromSliceLeaky(struct { displayName: []const u8 }, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.OAuthInvalidResponse;
    // Neverest uses escaped path segments as Graph collection IDs.
    var name: std.ArrayList(u8) = .empty;
    for (value.displayName) |c| {
        switch (c) {
            '%' => try name.appendSlice(arena, "%25"),
            '/' => try name.appendSlice(arena, "%2F"),
            else => try name.append(arena, c),
        }
    }
    return name.items;
}

fn discoverOutlookFolders(arena: Allocator, io: Io, token: []const u8) !config.OutlookFolders {
    return .{
        .inbox = try graphFolder(arena, io, token, "inbox"),
        .sent = try graphFolder(arena, io, token, "sentitems"),
        .drafts = try graphFolder(arena, io, token, "drafts"),
        .trash = try graphFolder(arena, io, token, "deleteditems"),
        .archive = graphFolder(arena, io, token, "archive") catch "Archive",
    };
}

pub fn authorize(arena: Allocator, io: Io, root: []const u8, req: Request, client: Client, scope: []const u8, code: []const u8, verifier: []const u8) !?config.OutlookFolders {
    if (!validSecret(code) or code.len > 8192) return error.OAuthInvalidResponse;
    const mail_scope = if (req.provider == .outlook) try mailScopes(arena, req.provider, req.sync_contacts, req.sync_calendar) else scope;
    const token = try exchange(arena, io, req.provider, client, code, verifier, mail_scope, requestJson);
    try verifyIdentity(arena, io, req.provider, req.email, token.access_token);
    const folders: ?config.OutlookFolders = if (req.provider == .outlook) try discoverOutlookFolders(arena, io, token.access_token) else null;
    const loc = try location(arena, io, root, req.provider, req.email);
    const lock = try lockLocation(io, loc);
    defer lock.close(io);
    const refresh = token.refresh_token orelse blk: {
        const old = readRecord(arena, io, loc) catch return error.OAuthAuthorizationRequired;
        if (!std.mem.eql(u8, old.client_id, client.client_id) or old.provider != req.provider) return error.OAuthAuthorizationRequired;
        break :blk old.refresh_token;
    };
    try writeRecord(arena, io, loc, .{
        .provider = req.provider,
        .client_id = client.client_id,
        .client_secret = client.client_secret,
        .refresh_token = refresh,
        .access_token = token.access_token,
        .expires_at = Io.Clock.real.now(io).toSeconds() + token.expires_in,
        .scope = token.scope orelse mail_scope,
        .outlook_folders = folders,
    });
    return folders;
}

pub fn storedOutlookFolders(arena: Allocator, io: Io, root: []const u8, email: []const u8) !?config.OutlookFolders {
    const loc = try location(arena, io, root, .outlook, email);
    const lock = try lockLocation(io, loc);
    defer lock.close(io);
    const record = try readRecord(arena, io, loc);
    return record.outlook_folders;
}

pub fn storedClient(arena: Allocator, io: Io, root: []const u8, provider: Provider, email: []const u8, redirect: []const u8) !Client {
    const loc = try location(arena, io, root, provider, email);
    const lock = try lockLocation(io, loc);
    defer lock.close(io);
    const record = try readRecord(arena, io, loc);
    if (record.provider != provider) return error.OAuthAuthorizationRequired;
    return .{ .client_id = record.client_id, .client_secret = record.client_secret, .redirect_uri = redirect };
}

pub fn accessToken(arena: Allocator, io: Io, root: []const u8, provider: Provider, email: []const u8) ![]const u8 {
    return accessTokenFor(arena, io, root, provider, email, .mail);
}

pub fn outlookImapAccessToken(arena: Allocator, io: Io, root: []const u8, email: []const u8) ![]const u8 {
    return accessTokenFor(arena, io, root, .outlook, email, .outlook_imap);
}

fn accessTokenFor(arena: Allocator, io: Io, root: []const u8, provider: Provider, email: []const u8, audience: Audience) ![]const u8 {
    const loc = try location(arena, io, root, provider, email);
    const lock = try lockLocation(io, loc);
    defer lock.close(io);
    const record = try readRecord(arena, io, loc);
    if (record.provider != provider or !validSecret(record.refresh_token)) return error.OAuthAuthorizationRequired;
    const now = Io.Clock.real.now(io).toSeconds();
    if (cachedAccessToken(record, audience, now)) |token| return token;
    const refreshed = try refreshRecord(arena, io, record, now, audience, requestJson);
    try writeRecord(arena, io, loc, refreshed);
    return if (audience == .outlook_imap) refreshed.outlook_imap_access_token.? else refreshed.access_token;
}

fn cachedAccessToken(record: Record, audience: Audience, now: i64) ?[]const u8 {
    const token, const expires = switch (audience) {
        .mail => .{ @as(?[]const u8, record.access_token), record.expires_at },
        .outlook_imap => .{ record.outlook_imap_access_token, record.outlook_imap_expires_at },
    };
    if (expires > now + 90) if (token) |value| {
        if (validSecret(value)) return value;
    };
    return null;
}

fn refreshRecord(arena: Allocator, io: Io, previous: Record, now: i64, audience: Audience, transport: Transport) !Record {
    var record = previous;
    if (audience == .outlook_imap and record.provider != .outlook) return error.OAuthUnsupported;
    var params: std.ArrayList(Param) = .empty;
    try params.appendSlice(arena, &.{
        .{ "grant_type", "refresh_token" },
        .{ "client_id", record.client_id },
        .{ "refresh_token", record.refresh_token },
    });
    if (record.client_secret) |secret| try params.append(arena, .{ "client_secret", secret });
    if (record.provider == .outlook) try params.append(arena, .{ "scope", if (audience == .outlook_imap) outlook_imap_scope else record.scope });
    const token = try parseToken(arena, try transport(arena, io, try tokenEndpoint(record.provider), try form(arena, params.items), null));
    record.refresh_token = token.refresh_token orelse record.refresh_token;
    switch (audience) {
        .mail => {
            record.access_token = token.access_token;
            record.expires_at = now + token.expires_in;
            record.scope = token.scope orelse record.scope;
        },
        .outlook_imap => {
            if (token.scope) |scope| {
                var words = std.mem.tokenizeScalar(u8, scope, ' ');
                while (words.next()) |word| {
                    if (std.mem.eql(u8, word, "IMAP.AccessAsUser.All") or std.mem.endsWith(u8, word, "/IMAP.AccessAsUser.All")) break;
                } else return error.OAuthInvalidResponse;
            }
            record.outlook_imap_access_token = token.access_token;
            record.outlook_imap_expires_at = now + token.expires_in;
        },
    }
    return record;
}

pub fn command(arena: Allocator, io: Io, provider: Provider, email: []const u8) ![]const u8 {
    const executable = try std.process.executablePathAlloc(io, arena);
    return std.fmt.allocPrint(arena, "{s} --oauth-token {s} {s}", .{ try credentials.shellQuote(arena, executable), @tagName(provider), try credentials.shellQuote(arena, email) });
}

pub fn outlookImapCommand(arena: Allocator, io: Io, email: []const u8) ![]const u8 {
    const executable = try std.process.executablePathAlloc(io, arena);
    return std.fmt.allocPrint(arena, "{s} --oauth-token outlook-imap {s}", .{ try credentials.shellQuote(arena, executable), try credentials.shellQuote(arena, email) });
}

pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    request: Request,
    client: Client,
    state: []const u8,
    verifier: []const u8,
    scope: []const u8,
    expires_at: i64,
    phase: enum { pending, processing, success, failed } = .pending,
    account: ?[]const u8 = null,
    ready: bool = false,
    first_account: bool = false,
    message: ?[]const u8 = null,
};

pub const Start = struct { state: []const u8, url: []const u8 };
pub const Status = struct {
    phase: []const u8,
    account: ?[]const u8 = null,
    ready: bool = false,
    first_account: bool = false,
    message: ?[]const u8 = null,
};

pub const Sessions = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    slots: [8]?*Session = @splat(null),

    fn destroy(self: *Sessions, session: *Session) void {
        session.arena.deinit();
        self.gpa.destroy(session);
    }

    pub fn deinit(self: *Sessions) void {
        for (self.slots) |slot| if (slot) |session| self.destroy(session);
    }

    pub fn start(self: *Sessions, arena: Allocator, req: Request, configured: ?config.OAuthClient, redirect: []const u8) !Start {
        const session = try self.gpa.create(Session);
        errdefer self.gpa.destroy(session);
        var owned = std.heap.ArenaAllocator.init(self.gpa);
        errdefer owned.deinit();
        const a = owned.allocator();
        // Own all request strings beyond the initiating HTTP request.
        const encoded = try std.json.Stringify.valueAlloc(a, req, .{});
        const copied = try std.json.parseFromSliceLeaky(Request, a, encoded, .{ .allocate = .alloc_always });
        var client = try resolveClient(a, self.io, copied, configured, redirect);
        client.client_id = try a.dupe(u8, client.client_id);
        client.redirect_uri = try a.dupe(u8, client.redirect_uri);
        if (client.client_secret) |secret| client.client_secret = try a.dupe(u8, secret);
        const now = Io.Clock.real.now(self.io).toSeconds();
        const state = try randomUrlSafe(a, self.io);
        const verifier = try randomUrlSafe(a, self.io);
        const scope = try scopes(a, req.provider, req.sync_contacts, req.sync_calendar);
        const url = try authorizationUrl(arena, req.provider, client, copied.email, scope, state, verifier);
        const state_copy = try arena.dupe(u8, state);
        // Moving an ArenaAllocator is safe after allocation has finished.
        session.* = .{ .arena = owned, .request = copied, .client = client, .state = state, .verifier = verifier, .scope = scope, .expires_at = now + 600 };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.slots) |*slot| {
            if (slot.*) |old| {
                if (old.phase == .processing or old.expires_at > now) continue;
                self.destroy(old);
                slot.* = null;
            }
            slot.* = session;
            return .{ .state = state_copy, .url = url };
        }
        return error.OAuthSessionsBusy;
    }

    pub fn claim(self: *Sessions, state: []const u8) !*Session {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.slots) |slot| if (slot) |session| {
            if (std.mem.eql(u8, session.state, state) and session.phase == .pending and session.expires_at > Io.Clock.real.now(self.io).toSeconds()) {
                session.phase = .processing;
                return session;
            }
        };
        return error.OAuthStateInvalid;
    }

    pub fn finish(self: *Sessions, session: *Session, result: ?Status) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (result) |r| {
            const a = session.arena.allocator();
            session.account = if (r.account) |account| a.dupe(u8, account) catch null else null;
            session.message = if (r.message) |message| a.dupe(u8, message) catch null else null;
            session.ready = r.ready;
            session.first_account = r.first_account;
            session.phase = if (std.mem.eql(u8, r.phase, "success")) .success else .failed;
        } else {
            session.phase = .failed;
        }
        session.expires_at = Io.Clock.real.now(self.io).toSeconds() + 600;
    }

    pub fn status(self: *Sessions, arena: Allocator, state: []const u8) !Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.slots) |slot| if (slot) |session| {
            if (std.mem.eql(u8, session.state, state)) {
                if (session.phase != .processing and session.expires_at <= Io.Clock.real.now(self.io).toSeconds()) return error.OAuthStateInvalid;
                return .{
                    .phase = @tagName(session.phase),
                    .account = if (session.account) |account| try arena.dupe(u8, account) else null,
                    .ready = session.ready,
                    .first_account = session.first_account,
                    .message = if (session.message) |message| try arena.dupe(u8, message) else null,
                };
            }
        };
        return error.OAuthStateInvalid;
    }
};

test "PKCE challenge matches RFC example and scopes separate providers" {
    var owned = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owned.deinit();
    const arena = owned.allocator();
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", try challenge(arena, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"));
    const google = try scopes(arena, .gmail, true, true);
    try std.testing.expect(std.mem.find(u8, google, "https://mail.google.com/") != null);
    try std.testing.expect(std.mem.find(u8, google, "auth/calendar") != null);
    const microsoft = try scopes(arena, .outlook, true, false);
    try std.testing.expect(std.mem.find(u8, microsoft, "Mail.ReadWrite Mail.Send") != null);
    try std.testing.expect(std.mem.find(u8, microsoft, "Contacts.ReadWrite") != null);
    try std.testing.expect(std.mem.find(u8, microsoft, "Calendars.ReadWrite") == null);
    try std.testing.expect(std.mem.find(u8, microsoft, outlook_imap_scope) != null);
    try std.testing.expect(std.mem.find(u8, try mailScopes(arena, .outlook, true, false), outlook_imap_scope) == null);
    const url = try authorizationUrl(arena, .gmail, .{ .client_id = "client id", .redirect_uri = "http://127.0.0.1:3579/oauth/callback" }, "me@example.com", google, "state", "verifier");
    try std.testing.expect(std.mem.find(u8, url, "client_id=client%20id") != null);
    try std.testing.expect(std.mem.find(u8, url, "access_type=offline") != null);
    try std.testing.expect(std.mem.find(u8, url, "code_challenge_method=S256") != null);
}

test "OAuth sessions own PKCE state and only permit one callback" {
    var owned = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owned.deinit();
    const arena = owned.allocator();
    var sessions: Sessions = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer sessions.deinit();
    const start = try sessions.start(arena, .{ .provider = .outlook, .email = "fixture@outlook.com", .client_id = "fixture-client", .sync_calendar = true }, null, "http://127.0.0.1:3579/oauth/callback");
    try std.testing.expect(start.state.len >= 32);
    try std.testing.expect(std.mem.find(u8, start.url, "code_challenge_method=S256") != null);
    try std.testing.expectEqualStrings("pending", (try sessions.status(arena, start.state)).phase);
    try std.testing.expectError(error.OAuthStateInvalid, sessions.claim("wrong-state"));
    const session = try sessions.claim(start.state);
    try std.testing.expectError(error.OAuthStateInvalid, sessions.claim(start.state));
    try std.testing.expectEqualStrings("processing", (try sessions.status(arena, start.state)).phase);
    sessions.finish(session, .{ .phase = "success", .account = "fixture", .ready = true });
    const result = try sessions.status(arena, start.state);
    try std.testing.expectEqualStrings("success", result.phase);
    try std.testing.expectEqualStrings("fixture", result.account.?);
    try std.testing.expect(result.ready);
}

test "OAuth exchange and refresh send encoded form fields and persist rotated credentials" {
    var owned = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owned.deinit();
    const arena = owned.allocator();
    const Mock = struct {
        fn request(_: Allocator, _: Io, url: []const u8, payload: ?[]const u8, bearer: ?[]const u8) ![]const u8 {
            try std.testing.expectEqualStrings(microsoft_token, url);
            try std.testing.expect(bearer == null);
            const body = payload.?;
            if (std.mem.find(u8, body, "grant_type=authorization_code") != null) {
                try std.testing.expect(std.mem.find(u8, body, "code=code%2Fvalue") != null);
                try std.testing.expect(std.mem.find(u8, body, "code_verifier=fixture-verifier") != null);
                try std.testing.expect(std.mem.find(u8, body, "redirect_uri=http%3A%2F%2F127.0.0.1%3A3579%2Foauth%2Fcallback") != null);
                try std.testing.expect(std.mem.find(u8, body, "scope=Mail.ReadWrite") != null);
                try std.testing.expect(std.mem.find(u8, body, "IMAP.AccessAsUser.All") == null);
            } else {
                try std.testing.expect(std.mem.find(u8, body, "grant_type=refresh_token") != null);
                try std.testing.expect(std.mem.find(u8, body, "client_secret=test%26secret") != null);
                if (std.mem.find(u8, body, "scope=https%3A%2F%2Foutlook.office.com%2FIMAP.AccessAsUser.All") != null) {
                    try std.testing.expect(std.mem.find(u8, body, "refresh_token=old%2Btoken") != null);
                    try std.testing.expect(std.mem.find(u8, body, "Mail.ReadWrite") == null);
                    return "{\"access_token\":\"fresh-imap\",\"refresh_token\":\"rotated-imap-refresh\",\"expires_in\":3600,\"token_type\":\"Bearer\",\"scope\":\"IMAP.AccessAsUser.All\"}";
                }
                try std.testing.expect(std.mem.find(u8, body, "scope=Mail.ReadWrite") != null);
                if (std.mem.find(u8, body, "refresh_token=rotated-imap-refresh") != null) {
                    return "{\"access_token\":\"graph-after-imap\",\"refresh_token\":\"rotated-again\",\"expires_in\":3600,\"token_type\":\"Bearer\"}";
                }
                try std.testing.expect(std.mem.find(u8, body, "refresh_token=old%2Btoken") != null);
            }
            return "{\"access_token\":\"fresh-access\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600,\"token_type\":\"Bearer\"}";
        }
    };
    const token = try exchange(arena, std.testing.io, .outlook, .{ .client_id = "client", .redirect_uri = "http://127.0.0.1:3579/oauth/callback" }, "code/value", "fixture-verifier", "Mail.ReadWrite", Mock.request);
    try std.testing.expectEqualStrings("fresh-access", token.access_token);
    const original: Record = .{
        .provider = .outlook,
        .client_id = "client",
        .client_secret = "test&secret",
        .refresh_token = "old+token",
        .access_token = "expired",
        .expires_at = 0,
        .scope = "Mail.ReadWrite",
    };
    const updated = try refreshRecord(arena, std.testing.io, original, 100, .mail, Mock.request);
    try std.testing.expectEqualStrings("rotated-refresh", updated.refresh_token);
    try std.testing.expectEqualStrings("fresh-access", updated.access_token);
    try std.testing.expectEqual(@as(i64, 3700), updated.expires_at);
    try std.testing.expect(cachedAccessToken(updated, .outlook_imap, 100) == null);
    const imap = try refreshRecord(arena, std.testing.io, original, 100, .outlook_imap, Mock.request);
    try std.testing.expectEqualStrings("rotated-imap-refresh", imap.refresh_token);
    try std.testing.expectEqualStrings("fresh-imap", cachedAccessToken(imap, .outlook_imap, 100).?);
    try std.testing.expectEqualStrings(original.access_token, imap.access_token);
    try std.testing.expectEqualStrings(original.scope, imap.scope);
    try std.testing.expect(cachedAccessToken(imap, .mail, 100) == null);
    const both = try refreshRecord(arena, std.testing.io, imap, 150, .mail, Mock.request);
    try std.testing.expectEqualStrings("rotated-again", both.refresh_token);
    try std.testing.expectEqualStrings("graph-after-imap", cachedAccessToken(both, .mail, 150).?);
    try std.testing.expectEqualStrings("fresh-imap", cachedAccessToken(both, .outlook_imap, 150).?);

    const legacy = try std.json.parseFromSliceLeaky(Record, arena,
        \\{"provider":"outlook","client_id":"client","refresh_token":"old-refresh","access_token":"old-graph","expires_at":1000,"scope":"Mail.ReadWrite"}
    , .{});
    try std.testing.expectEqualStrings("old-graph", cachedAccessToken(legacy, .mail, 100).?);
    try std.testing.expect(cachedAccessToken(legacy, .outlook_imap, 100) == null);
}

test "platform-backed OAuth envelope handles long credentials and detects tampering" {
    var owned = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owned.deinit();
    const arena = owned.allocator();
    const key: [Aead.key_length]u8 = @splat(0x42);
    const plain = try arena.alloc(u8, 12 * 1024);
    @memset(plain, 'a');
    const sealed = try seal(arena, std.testing.io, key, "fixture/account", plain);
    try std.testing.expect(std.mem.find(u8, sealed, plain) == null);
    try std.testing.expectEqualStrings(plain, try unseal(arena, key, "fixture/account", sealed));
    try std.testing.expectError(error.OAuthAuthorizationRequired, unseal(arena, key, "another/account", sealed));
    const damaged = try arena.dupe(u8, sealed);
    damaged[damaged.len - 1] ^= 1;
    try std.testing.expectError(error.OAuthAuthorizationRequired, unseal(arena, key, "fixture/account", damaged));
}
