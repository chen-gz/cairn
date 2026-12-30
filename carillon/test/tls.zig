//! Test-only TLS peer. OpenSSL/LibreSSL provides the server-side handshake;
//! all protocol scripts and assertions are written in Zig. No system trust
//! store is modified, and certificates and keys are generated per fixture.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const Opaque = *anyopaque;

const Api = struct {
    TLS_server_method: *const fn () callconv(.c) ?Opaque,
    SSL_CTX_new: *const fn (Opaque) callconv(.c) ?Opaque,
    SSL_CTX_free: *const fn (Opaque) callconv(.c) void,
    SSL_CTX_use_certificate_file: *const fn (Opaque, [*:0]const u8, c_int) callconv(.c) c_int,
    SSL_CTX_use_PrivateKey_file: *const fn (Opaque, [*:0]const u8, c_int) callconv(.c) c_int,
    SSL_new: *const fn (Opaque) callconv(.c) ?Opaque,
    SSL_free: *const fn (Opaque) callconv(.c) void,
    SSL_set_fd: *const fn (Opaque, c_int) callconv(.c) c_int,
    SSL_accept: *const fn (Opaque) callconv(.c) c_int,
    SSL_read: *const fn (Opaque, [*]u8, c_int) callconv(.c) c_int,
    SSL_write: *const fn (Opaque, [*]const u8, c_int) callconv(.c) c_int,
    SSL_get_error: *const fn (Opaque, c_int) callconv(.c) c_int,
};

fn load() !std.DynLib {
    const names: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "/usr/lib/libssl.48.dylib", "/usr/lib/libssl.46.dylib", "/usr/lib/libssl.44.dylib", "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib", "/usr/local/opt/openssl@3/lib/libssl.3.dylib" }
    else
        &.{ "libssl.so.3", "libssl.so.1.1", "libssl.so" };
    for (names) |name| {
        if (std.DynLib.open(name)) |library| return library else |_| {}
    }
    return error.FixtureTlsLibraryNotFound;
}

fn run(arena: Allocator, io: Io, dir: Io.Dir, argv: []const []const u8) !void {
    const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .dir = dir }, .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } } });
    if (!result.term.success()) {
        std.log.err("TLS fixture certificate generation failed: {s}", .{result.stderr});
        return error.FixtureCertificateGenerationFailed;
    }
}

pub const Context = struct {
    lib: std.DynLib,
    api: Api,
    ctx: Opaque,
    ca_path: []const u8,

    pub fn init(arena: Allocator, io: Io, dir: Io.Dir) !Context {
        try dir.writeFile(io, .{ .sub_path = "fixture.cnf", .data =
            \\[req]
            \\distinguished_name = dn
            \\[dn]
            \\[ca_ext]
            \\basicConstraints = critical,CA:TRUE
            \\keyUsage = critical,keyCertSign,cRLSign
            \\subjectKeyIdentifier = hash
            \\[server_ext]
            \\basicConstraints = critical,CA:FALSE
            \\keyUsage = critical,digitalSignature,keyEncipherment
            \\extendedKeyUsage = serverAuth
            \\subjectAltName = DNS:localhost,DNS:graph.microsoft.com,DNS:people.googleapis.com,DNS:www.googleapis.com,DNS:gmail.googleapis.com,DNS:contacts.icloud.com,DNS:p123-contacts.icloud.com,DNS:caldav.icloud.com,DNS:p123-caldav.icloud.com
            \\
        });
        try run(arena, io, dir, &.{ "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "2", "-subj", "/CN=Cairn Fixture CA", "-config", "fixture.cnf", "-extensions", "ca_ext", "-keyout", "ca.key", "-out", "ca.pem" });
        try run(arena, io, dir, &.{ "openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost", "-config", "fixture.cnf", "-keyout", "server.key", "-out", "server.csr" });
        try run(arena, io, dir, &.{ "openssl", "x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-set_serial", "1", "-days", "2", "-sha256", "-extfile", "fixture.cnf", "-extensions", "server_ext", "-out", "server.pem" });
        const ca_path = try dir.realPathFileAlloc(io, "ca.pem", arena);
        const cert_path = try arena.dupeSentinel(u8, try dir.realPathFileAlloc(io, "server.pem", arena), 0);
        const key_path = try arena.dupeSentinel(u8, try dir.realPathFileAlloc(io, "server.key", arena), 0);
        var lib = try load();
        errdefer lib.close();
        var api: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |field| {
            @field(api, field) = lib.lookup(@FieldType(Api, field), field) orelse return error.FixtureTlsSymbolNotFound;
        }
        const ctx = api.SSL_CTX_new(api.TLS_server_method() orelse return error.FixtureTlsContext) orelse return error.FixtureTlsContext;
        errdefer api.SSL_CTX_free(ctx);
        if (api.SSL_CTX_use_certificate_file(ctx, cert_path, 1) != 1 or api.SSL_CTX_use_PrivateKey_file(ctx, key_path, 1) != 1) return error.FixtureTlsContext;
        return .{ .lib = lib, .api = api, .ctx = ctx, .ca_path = ca_path };
    }

    pub fn deinit(self: *Context) void {
        self.api.SSL_CTX_free(self.ctx);
        self.lib.close();
    }

    pub fn accept(self: *const Context, io: Io, stream: Io.net.Stream) !Session {
        const fd = stream.socket.handle;
        const flags = std.c.fcntl(fd, std.posix.F.GETFL);
        if (flags == -1) return error.FixtureSocketMode;
        const nonblocking: std.posix.O = .{ .NONBLOCK = true };
        const mask: u32 = @bitCast(nonblocking);
        if (std.c.fcntl(fd, std.posix.F.SETFL, flags | @as(c_int, @bitCast(mask))) == -1) return error.FixtureSocketMode;
        const ssl = self.api.SSL_new(self.ctx) orelse return error.FixtureTlsContext;
        errdefer self.api.SSL_free(ssl);
        if (self.api.SSL_set_fd(ssl, fd) != 1) return error.FixtureTlsContext;
        var result: Session = .{ .io = io, .fd = fd, .api = &self.api, .ssl = ssl };
        const deadline = Io.Clock.awake.now(io).toSeconds() + 15;
        while (true) {
            const status = self.api.SSL_accept(ssl);
            if (status == 1) return result;
            try result.wait(status, deadline);
        }
    }
};

pub const Session = struct {
    io: Io,
    fd: std.posix.fd_t,
    api: *const Api,
    ssl: Opaque,

    pub fn deinit(self: *Session) void {
        self.api.SSL_free(self.ssl);
    }

    fn wait(self: *Session, status: c_int, deadline: i64) !void {
        const events: i16 = switch (self.api.SSL_get_error(self.ssl, status)) {
            2 => std.posix.POLL.IN,
            3 => std.posix.POLL.OUT,
            6 => return error.EndOfStream,
            else => return error.FixtureTlsPeerClosed,
        };
        while (Io.Clock.awake.now(self.io).toSeconds() < deadline) {
            try Io.checkCancel(self.io);
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = events, .revents = 0 }};
            if (try std.posix.poll(&fds, 100) != 0) return;
        }
        return error.FixtureTlsTimeout;
    }

    pub fn read(self: *Session, bytes: []u8) !usize {
        const deadline = Io.Clock.awake.now(self.io).toSeconds() + 15;
        while (true) {
            const status = self.api.SSL_read(self.ssl, bytes.ptr, @intCast(bytes.len));
            if (status > 0) return @intCast(status);
            try self.wait(status, deadline);
        }
    }

    pub fn writeAll(self: *Session, bytes: []const u8) !void {
        const deadline = Io.Clock.awake.now(self.io).toSeconds() + 15;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const status = self.api.SSL_write(self.ssl, bytes[offset..].ptr, @intCast(bytes.len - offset));
            if (status > 0) offset += @intCast(status) else try self.wait(status, deadline);
        }
    }

    pub fn line(self: *Session, buffer: []u8) ![]const u8 {
        var offset: usize = 0;
        while (offset < buffer.len) {
            _ = try self.read(buffer[offset..][0..1]);
            if (buffer[offset] == '\n') return std.mem.trimEnd(u8, buffer[0..offset], "\r");
            offset += 1;
        }
        return error.FixtureLineTooLong;
    }

    pub fn readExact(self: *Session, bytes: []u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) offset += try self.read(bytes[offset..]);
    }
};
