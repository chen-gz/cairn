//! Fake CardDAV and CalDAV servers, including iCloud-shaped shard discovery,
//! truncated reports, multiget, stale tokens and a direct HTTP DAV server.
const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Reply = @import("fake_graph_native.zig").Reply;

pub const Target = enum { card_root, card_shard, cal_root, cal_shard, plain };
const ns = "xmlns:D=\"DAV:\" xmlns:A=\"urn:ietf:params:xml:ns:carddav\" xmlns:C=\"urn:ietf:params:xml:ns:caldav\"";
const card_home = "/card-home/";
const card_book = "/card-home/Book%20One/";
const old_book = "/card-home/Old/";
const cal_home = "/cal-home/";
const calendar = "/cal-home/calendar/";
const outside = "/shared/calendar/events/";
const sync_support = "<D:supported-report-set><D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report></D:supported-report-set>";

const Xml = struct {
    arena: Allocator,
    output: std.Io.Writer.Allocating,

    fn init(arena: Allocator) !Xml {
        var result: Xml = .{ .arena = arena, .output = .init(arena) };
        try result.output.writer.writeAll("<?xml version=\"1.0\"?><D:multistatus " ++ ns ++ ">");
        return result;
    }

    fn prop(self: *Xml, href: []const u8, properties: []const u8) !void {
        try self.output.writer.print("<D:response><D:href>{s}</D:href><D:propstat><D:prop>{s}</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>", .{ href, properties });
    }

    fn status(self: *Xml, href: []const u8, code: u16) !void {
        try self.output.writer.print("<D:response><D:href>{s}</D:href><D:status>HTTP/1.1 {d} Fixture</D:status></D:response>", .{ href, code });
    }

    fn member(self: *Xml, href: []const u8, tag: []const u8) !void {
        try self.prop(href, try std.fmt.allocPrint(self.arena, "<D:getetag>&quot;{s}&quot;</D:getetag><D:resourcetype/>", .{tag}));
    }

    fn data(self: *Xml, href: []const u8, tag: []const u8, body: []const u8, kind: []const u8) !void {
        try self.prop(href, try std.fmt.allocPrint(self.arena, "<D:getetag>&quot;{s}&quot;</D:getetag><{s}><![CDATA[{s}]]></{s}>", .{ tag, kind, body, kind }));
    }

    fn finish(self: *Xml, token: ?[]const u8) !Reply {
        if (token) |value| try self.output.writer.print("<D:sync-token>{s}</D:sync-token>", .{value});
        try self.output.writer.writeAll("</D:multistatus>");
        return .{ .status = 207, .content_type = "application/xml", .body = try self.output.toOwnedSlice() };
    }
};

fn cardBody(arena: Allocator, uid: []const u8, title: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "BEGIN:VCARD\r\nVERSION:4.0\r\nUID:{s}\r\nFN:{s}\r\nEMAIL:fixture@example.invalid\r\nEND:VCARD\r\n", .{ uid, title });
}

fn eventBody(arena: Allocator, uid: []const u8, title: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:{s}\r\nSUMMARY:{s}\r\nDTSTART;VALUE=DATE:20261225\r\nDTEND;VALUE=DATE:20261226\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n", .{ uid, title });
}

fn seriesBody(arena: Allocator, phase: u32) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:series@dav\r\nSUMMARY:Weekly\r\nDTSTART:20261201T130000Z\r\n" ++
            "RRULE:FREQ=WEEKLY;COUNT=4\r\nEXDATE:20261208T130000Z\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:series@dav\r\nRECURRENCE-ID:20261215T130000Z\r\nSUMMARY:{s}\r\nDTSTART:20261215T140000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n",
        .{if (phase == 1) "Moved first" else "Moved twice"},
    );
}

fn raw(arena: Allocator, tag: []const u8, data: []const u8, content_type: []const u8) !Reply {
    const headers = try arena.alloc(std.http.Header, 1);
    headers[0] = .{ .name = "ETag", .value = try std.fmt.allocPrint(arena, "\"{s}\"", .{tag}) };
    return .{ .status = 200, .body = data, .content_type = content_type, .headers = headers };
}

fn tokenRejected() Reply {
    return .{ .status = 403, .content_type = "application/xml", .body = "<D:error xmlns:D=\"DAV:\"><D:valid-sync-token/></D:error>" };
}

pub const State = struct {
    card_phase: std.atomic.Value(u32) = .init(1),
    cal_phase: std.atomic.Value(u32) = .init(1),
    card_reports: std.atomic.Value(u32) = .init(0),
    cal_reports: std.atomic.Value(u32) = .init(0),
    card_batches: std.atomic.Value(u32) = .init(0),
    cal_batches: std.atomic.Value(u32) = .init(0),
    singles: std.atomic.Value(u32) = .init(0),
    expire_card: std.atomic.Value(bool) = .init(false),
    expire_cal: std.atomic.Value(bool) = .init(false),
    fail_card_page: std.atomic.Value(bool) = .init(false),
    fail_cal_member: std.atomic.Value(bool) = .init(false),
    hostile_card: std.atomic.Value(bool) = .init(false),
    write_old: std.atomic.Value(u32) = .init(1),
    write_new: std.atomic.Value(u32) = .init(0),
    write_moved: std.atomic.Value(u32) = .init(0),
    write_event: std.atomic.Value(u32) = .init(1),
    write_race: std.atomic.Value(bool) = .init(false),
    lose_create_reply: std.atomic.Value(bool) = .init(false),
    writes: std.atomic.Value(u32) = .init(0),
    deletes: std.atomic.Value(u32) = .init(0),

    const write_home = "/write-home/";
    const write_a = write_home ++ "a/";
    const write_b = write_home ++ "b/";
    const write_cal_home = "/write-cal-home/";
    const write_cal = write_cal_home ++ "calendar/";

    const Resource = struct {
        path: []const u8,
        uid: []const u8,
        state: *std.atomic.Value(u32),
        calendar: bool = false,
        fn tag(arena: Allocator, phase: u32) ![]const u8 {
            return std.fmt.allocPrint(arena, "rev-{d}", .{phase});
        }
        fn body(self: Resource, arena: Allocator, phase: u32) ![]const u8 {
            const title: []const u8 = switch (phase) {
                1 => "Original",
                2 => "Edited",
                3 => "Server edit",
                4 => "New",
                else => return error.InvalidFixturePhase,
            };
            return if (self.calendar) eventBody(arena, self.uid, title) else cardBody(arena, self.uid, title);
        }
    };

    pub fn writeFixture(self: *State, arena: Allocator, method: []const u8, path: []const u8, depth: ?[]const u8, match: ?[]const u8, none_match: ?[]const u8, request: []const u8) !Reply {
        const resources = [_]Resource{
            .{ .path = write_a ++ "old.vcf", .uid = "old", .state = &self.write_old },
            .{ .path = write_a ++ "new.vcf", .uid = "new", .state = &self.write_new },
            .{ .path = write_b ++ "old.vcf", .uid = "old", .state = &self.write_moved },
            .{ .path = write_cal ++ "event.ics", .uid = "event", .state = &self.write_event, .calendar = true },
        };
        if (mem.eql(u8, method, "REPORT")) return .{ .status = 405, .body = "" };
        if (mem.eql(u8, method, "PROPFIND") and mem.eql(u8, depth orelse "", "1")) {
            var doc = try Xml.init(arena);
            if (mem.eql(u8, path, write_home)) {
                for ([_][]const u8{ write_a, write_b }) |book| try doc.prop(book, "<D:resourcetype><D:collection/><A:addressbook/></D:resourcetype><D:supported-report-set/>");
            } else if (mem.eql(u8, path, write_cal_home)) {
                try doc.prop(write_cal, "<D:resourcetype><D:collection/><C:calendar/></D:resourcetype><D:supported-report-set/>");
            } else if (mem.eql(u8, path, write_a) or mem.eql(u8, path, write_b) or mem.eql(u8, path, write_cal)) {
                for (resources) |resource| {
                    const phase = resource.state.load(.acquire);
                    if (phase != 0 and mem.startsWith(u8, resource.path, path)) try doc.member(resource.path, try Resource.tag(arena, phase));
                }
            } else return error.UnexpectedDavWritePath;
            return doc.finish(null);
        }
        for (resources) |resource| {
            if (!mem.eql(u8, resource.path, path)) continue;
            var phase = resource.state.load(.acquire);
            if (mem.eql(u8, method, "GET")) {
                if (phase == 0) return .{ .status = 404, .body = "" };
                return raw(arena, try Resource.tag(arena, phase), try resource.body(arena, phase), if (resource.calendar) "text/calendar" else "text/vcard");
            }
            if (mem.eql(u8, method, "PUT") and phase != 0 and resource.calendar and self.write_race.swap(false, .acq_rel)) {
                phase = 3;
                resource.state.store(phase, .release);
            }
            if (phase != 0) {
                const expected = try std.fmt.allocPrint(arena, "\"{s}\"", .{try Resource.tag(arena, phase)});
                if (match == null and none_match == null) return error.MissingDavPrecondition;
                if (match == null or !mem.eql(u8, match.?, expected)) return .{ .status = 412, .body = "" };
            } else if (mem.eql(u8, method, "PUT")) {
                if (!mem.eql(u8, none_match orelse "", "*")) return error.MissingDavPrecondition;
            } else return .{ .status = 404, .body = "" };
            if (mem.eql(u8, method, "DELETE")) {
                resource.state.store(0, .release);
                _ = self.deletes.fetchAdd(1, .release);
                return .{ .status = 204, .body = "" };
            }
            if (!mem.eql(u8, method, "PUT")) return error.UnexpectedDavWrite;
            const next: u32 = for ([_]u32{ 1, 2, 4 }) |candidate| {
                if (mem.eql(u8, request, try resource.body(arena, candidate))) break candidate;
            } else return error.UnexpectedDavWriteBody;
            resource.state.store(next, .release);
            _ = self.writes.fetchAdd(1, .release);
            if (phase == 0 and self.lose_create_reply.swap(false, .acq_rel)) return error.FixtureGraphReplyLost;
            var response = try raw(arena, try Resource.tag(arena, next), "", "text/plain");
            response.status = if (phase == 0) 201 else 204;
            return response;
        }
        return error.UnexpectedDavWritePath;
    }

    pub fn respond(self: *State, arena: Allocator, target: Target, method: []const u8, path: []const u8, depth: ?[]const u8, request: []const u8) !Reply {
        const propfind = mem.eql(u8, method, "PROPFIND");
        const report = mem.eql(u8, method, "REPORT");
        if (!propfind and !report and !mem.eql(u8, method, "GET")) return error.UnexpectedDavWrite;
        if (report and !mem.eql(u8, depth orelse "", "0")) return error.InvalidDavDepth;
        if (target == .card_root) {
            if (!propfind or !mem.eql(u8, path, "/")) return error.InvalidCardDiscovery;
            if (self.hostile_card.swap(false, .acq_rel)) return .{ .status = 301, .body = "", .headers = &.{.{ .name = "Location", .value = "https://untrusted.invalid/principal/" }} };
            return .{ .status = 301, .body = "", .headers = &.{.{ .name = "Location", .value = "https://p123-contacts.icloud.com/principal-entry/" }} };
        }
        if (target == .cal_root) {
            if (!propfind) return error.InvalidCalDiscovery;
            if (mem.eql(u8, path, "/")) return .{ .status = 404, .body = "" };
            if (!mem.eql(u8, path, "/.well-known/caldav")) return error.InvalidCalDiscovery;
            var doc = try Xml.init(arena);
            try doc.prop(path, "<D:current-user-principal><D:href>https://p123-caldav.icloud.com/principals/fixture/</D:href></D:current-user-principal>");
            return doc.finish(null);
        }
        if (target == .plain) return self.plain(arena, method, path, depth, request);
        if (propfind and mem.eql(u8, path, "/principal-entry/") and target == .card_shard) {
            var doc = try Xml.init(arena);
            try doc.prop(path, "<D:current-user-principal><D:href>/principals/fixture/</D:href></D:current-user-principal>");
            return doc.finish(null);
        }
        if (propfind and mem.eql(u8, path, "/principals/fixture/")) {
            var doc = try Xml.init(arena);
            try doc.prop(path, if (target == .card_shard) "<A:addressbook-home-set><D:href>/card-home/</D:href></A:addressbook-home-set>" else "<C:calendar-home-set><D:href>/cal-home/</D:href></C:calendar-home-set>");
            return doc.finish(null);
        }
        if (target == .card_shard) return self.card(arena, method, path, depth, request);
        return self.cal(arena, method, path, depth, request);
    }

    fn card(self: *State, arena: Allocator, method: []const u8, path: []const u8, depth: ?[]const u8, request: []const u8) !Reply {
        const phase = self.card_phase.load(.acquire);
        const token = if (phase == 1) "card&amp;1" else "card&amp;2";
        if (mem.eql(u8, method, "PROPFIND")) {
            if (!mem.eql(u8, depth orelse "", "1")) return error.InvalidDavDepth;
            var doc = try Xml.init(arena);
            if (mem.eql(u8, path, card_home)) {
                try doc.prop(path, "<D:resourcetype><D:collection/></D:resourcetype>");
                const advertised = if (self.expire_card.load(.acquire)) "expired" else token;
                try doc.prop(card_book, try std.fmt.allocPrint(arena, "<D:displayname>Book &amp; One</D:displayname><D:resourcetype><D:collection/><A:addressbook/></D:resourcetype>{s}<D:sync-token>{s}</D:sync-token>", .{ sync_support, advertised }));
                try doc.prop(old_book, "<D:displayname>Old book</D:displayname><D:resourcetype><D:collection/><A:addressbook/></D:resourcetype><D:supported-report-set/>");
            } else if (mem.eql(u8, path, old_book)) {
                try doc.member(old_book ++ "old.vcf", "old-one");
            } else return error.UnexpectedCardPropfind;
            return doc.finish(null);
        }
        if (mem.eql(u8, method, "REPORT") and mem.find(u8, request, "sync-collection") != null) {
            if (!mem.eql(u8, path, card_book)) return error.UnexpectedCardSync;
            _ = self.card_reports.fetchAdd(1, .release);
            const initial = mem.find(u8, request, "<D:sync-token/>") != null;
            if (!initial and self.expire_card.swap(false, .acq_rel)) return tokenRejected();
            var doc = try Xml.init(arena);
            if (initial) {
                try doc.member(card_book ++ "urn:uuid:a.vcf", if (phase == 1) "a-one" else "a-two");
                if (phase == 1) {
                    try doc.status(card_book, 507);
                    return doc.finish("card-page&amp;1");
                }
                try doc.member(card_book ++ "c.vcf", "c-one");
                return doc.finish(token);
            }
            if (mem.find(u8, request, "card-page&amp;1") != null) {
                try doc.member(card_book ++ "b.vcf", "b-one");
                try doc.status(old_book ++ "urn:uuid:a.vcf", 404);
                return doc.finish(token);
            }
            if (phase == 2 and mem.find(u8, request, "<D:sync-token>card&amp;1</D:sync-token>") != null) {
                try doc.member(card_book ++ "urn%3Auuid%3Aa.vcf", "a-two");
                try doc.status(card_book, 507);
                return doc.finish("card-page&amp;2");
            }
            if (phase == 2 and mem.find(u8, request, "card-page&amp;2") != null) {
                if (self.fail_card_page.swap(false, .acq_rel)) return .{ .status = 503, .body = "" };
                try doc.status(card_book ++ "b.vcf", 404);
                try doc.member(card_book ++ "c.vcf", "c-one");
                return doc.finish(token);
            }
            if (mem.find(u8, request, token) == null) return error.InvalidCardToken;
            return doc.finish(token);
        }
        if (mem.eql(u8, method, "REPORT") and mem.find(u8, request, "addressbook-multiget") != null) {
            _ = self.card_batches.fetchAdd(1, .release);
            if (mem.eql(u8, path, old_book)) return .{ .status = 405, .body = "" };
            var doc = try Xml.init(arena);
            if (mem.find(u8, request, "urn:uuid:a.vcf") != null or mem.find(u8, request, "urn%3Auuid%3Aa.vcf") != null) {
                try doc.data(card_book ++ "urn%3auuid%3aa.vcf", if (phase == 1) "a-one" else "a-two", try cardBody(arena, "uid-a", if (phase == 1) "Ada Original" else "Ada Updated"), "A:address-data");
            }
            if (mem.find(u8, request, "c.vcf") != null) try doc.data(card_book ++ "c.vcf", "c-one", try cardBody(arena, "uid-c", "New contact"), "A:address-data");
            // b.vcf omitted: tests single GET fallback.
            return doc.finish(null);
        }
        if (mem.eql(u8, method, "GET")) {
            _ = self.singles.fetchAdd(1, .release);
            if (mem.eql(u8, path, card_book ++ "b.vcf")) return raw(arena, "b-one", try cardBody(arena, "uid-b", "Removed contact"), "text/vcard");
            if (mem.eql(u8, path, old_book ++ "old.vcf")) return raw(arena, "old-one", try cardBody(arena, "uid-old", "Old book contact"), "text/vcard");
        }
        return error.UnexpectedCardRequest;
    }

    fn cal(self: *State, arena: Allocator, method: []const u8, path: []const u8, depth: ?[]const u8, request: []const u8) !Reply {
        const phase = self.cal_phase.load(.acquire);
        const token = if (phase == 1) "cal&amp;1" else "cal&amp;2";
        if (mem.eql(u8, method, "PROPFIND")) {
            if (!mem.eql(u8, depth orelse "", "1")) return error.InvalidDavDepth;
            var doc = try Xml.init(arena);
            if (mem.eql(u8, path, cal_home)) {
                try doc.prop(path, "<D:resourcetype><D:collection/></D:resourcetype>");
                const advertised = if (self.expire_cal.load(.acquire)) "expired" else token;
                try doc.prop(calendar, try std.fmt.allocPrint(arena, "<D:displayname>Calendar</D:displayname><D:resourcetype><D:collection/><C:calendar/></D:resourcetype>{s}<D:sync-token>{s}</D:sync-token>", .{ sync_support, advertised }));
                try doc.prop(outside, "<D:displayname>Shared</D:displayname><D:resourcetype><D:collection/><C:calendar/></D:resourcetype><D:supported-report-set/>");
            } else if (mem.eql(u8, path, outside)) {
                try doc.member(outside ++ "series.ics", "outside-one");
            } else return error.UnexpectedCalPropfind;
            return doc.finish(null);
        }
        if (mem.eql(u8, method, "REPORT") and mem.find(u8, request, "sync-collection") != null) {
            if (!mem.eql(u8, path, calendar)) return error.UnexpectedCalSync;
            _ = self.cal_reports.fetchAdd(1, .release);
            const initial = mem.find(u8, request, "<D:sync-token/>") != null;
            if (!initial and self.expire_cal.swap(false, .acq_rel)) return tokenRejected();
            var doc = try Xml.init(arena);
            if (initial) {
                try doc.member(calendar ++ "series.ics", if (phase == 1) "s-one" else "s-two");
                if (phase == 1) {
                    try doc.member(calendar ++ "gone.ics", "gone-one");
                } else try doc.member(calendar ++ "new.ics", "new-one");
            } else if (phase == 2 and mem.find(u8, request, "<D:sync-token>cal&amp;1</D:sync-token>") != null) {
                if (self.fail_cal_member.swap(false, .acq_rel)) {
                    try doc.status(calendar ++ "series.ics", 500);
                } else try doc.member(calendar ++ "series.ics", "s-two");
                try doc.status(calendar ++ "gone.ics", 404);
                try doc.status(outside ++ "series.ics", 404);
                try doc.member(calendar ++ "new.ics", "new-one");
            }
            return doc.finish(token);
        }
        if (mem.eql(u8, method, "REPORT") and mem.find(u8, request, "calendar-multiget") != null) {
            _ = self.cal_batches.fetchAdd(1, .release);
            var doc = try Xml.init(arena);
            if (mem.eql(u8, path, outside)) {
                try doc.data(outside ++ "series.ics", "outside-one", try eventBody(arena, "outside@dav", "Shared"), "C:calendar-data");
            } else if (mem.eql(u8, path, calendar)) {
                if (mem.find(u8, request, "series.ics") != null) try doc.data(calendar ++ "series.ics", if (phase == 1) "s-one" else "s-two", try seriesBody(arena, phase), "C:calendar-data");
                if (mem.find(u8, request, "gone.ics") != null) try doc.data(calendar ++ "gone.ics", "gone-one", try eventBody(arena, "gone@dav", "Removed"), "C:calendar-data");
                if (mem.find(u8, request, "new.ics") != null) try doc.data(calendar ++ "new.ics", "new-one", try eventBody(arena, "new@dav", "New"), "C:calendar-data");
            } else return error.UnexpectedCalMultiget;
            return doc.finish(null);
        }
        return error.UnexpectedCalRequest;
    }

    fn plain(self: *State, arena: Allocator, method: []const u8, path: []const u8, depth: ?[]const u8, _: []const u8) !Reply {
        if (mem.eql(u8, method, "PROPFIND") and mem.eql(u8, depth orelse "", "1")) {
            var doc = try Xml.init(arena);
            if (mem.eql(u8, path, "/direct-home/")) {
                try doc.prop("/direct-home/book/", "<D:resourcetype><D:collection/><A:addressbook/></D:resourcetype><D:displayname>Direct</D:displayname><D:supported-report-set/>");
            } else if (mem.eql(u8, path, "/direct-home/book/")) {
                try doc.member("/direct-home/book/plain.vcf", "plain");
            } else return error.UnexpectedPlainDav;
            return doc.finish(null);
        }
        if (mem.eql(u8, method, "REPORT")) return .{ .status = 405, .body = "" };
        if (mem.eql(u8, method, "GET") and mem.eql(u8, path, "/direct-home/book/plain.vcf")) {
            _ = self.singles.fetchAdd(1, .release);
            return raw(arena, "plain", try cardBody(arena, "plain@dav", "Direct DAV"), "text/vcard");
        }
        return error.UnexpectedPlainDav;
    }
};
