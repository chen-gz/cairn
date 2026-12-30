//! PIM connectors share the Himalaya account and pimdir owner lock. A
//! receive-only operation never applies the producer queue.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const graph = @import("graph_pim.zig");
const google = @import("google_http.zig");
const people = @import("google_people.zig");
const calendar = @import("google_calendar.zig");
const dav = @import("dav.zig");
const pim = @import("pim_store.zig");
const writes = @import("pim_write.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Report = graph.Report;

pub const FullReport = struct {
    pull: Report = .{},
    carddav: ?dav.PushReport = null,
    caldav: ?dav.PushReport = null,
    graph_contacts: ?writes.Report = null,
    graph_calendar: ?writes.Report = null,
    google_contacts: ?writes.Report = null,
    google_calendar: ?writes.Report = null,

    pub fn merge(self: *FullReport, other: FullReport) void {
        self.pull.merge(other.pull);
        inline for (.{ "carddav", "caldav", "graph_contacts", "graph_calendar", "google_contacts", "google_calendar" }) |field| {
            if (@field(other, field)) |report| {
                if (@field(self, field)) |*current| {
                    current.created += report.created;
                    current.updated += report.updated;
                    current.removed += report.removed;
                    current.held += report.held;
                } else @field(self, field) = report;
            }
        }
    }
};

pub fn enabled(config: himalaya.config.Config, arena: Allocator, name: []const u8) bool {
    return contactsEnabled(config, arena, name) or calendarEnabled(config, arena, name);
}

pub fn contactsEnabled(config: himalaya.config.Config, arena: Allocator, name: []const u8) bool {
    return graph.contactsEnabled(config, arena, name) or google.configured(config, arena, name, people.credential) or dav.configured(config, arena, name, .card);
}

pub fn calendarEnabled(config: himalaya.config.Config, arena: Allocator, name: []const u8) bool {
    return graph.calendarEnabled(config, arena, name) or google.configured(config, arena, name, calendar.credential) or dav.configured(config, arena, name, .cal);
}

pub fn probe(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: google.Options, owner: ?local.Owner) !usize {
    var count = try graph.probe(gpa, arena, io, config, name, options, owner);
    const policy = try local.source_policy.Policy.parse(config, arena, name);
    if (google.configured(config, arena, name, people.credential)) {
        var client = try google.init(gpa, arena, io, config, name, people.credential, people.base, options);
        defer client.deinit();
        const collections = try policy.filter(arena, try people.probe(arena, &client));
        if (owner) |held| try held.declare(arena, collections);
        count += collections.len;
    }
    if (google.configured(config, arena, name, calendar.credential)) {
        var client = try google.init(gpa, arena, io, config, name, calendar.credential, calendar.base, options);
        defer client.deinit();
        const collections = try policy.filter(arena, try calendar.listCalendars(gpa, arena, &client));
        if (owner) |held| try held.declare(arena, collections);
        count += collections.len;
    }
    inline for ([_]dav.Kind{ .card, .cal }) |kind| {
        if (dav.configured(config, arena, name, kind)) {
            var client = try dav.Client.init(gpa, arena, io, config, name, kind, options);
            defer client.deinit();
            const listed = try policy.filter(arena, try dav.listCollections(arena, &client));
            if (owner) |held| {
                const collections = try arena.alloc(local.Collection, listed.len);
                for (listed, collections) |entry, *collection| collection.* = entry.collection;
                try held.declare(arena, collections);
            }
            count += listed.len;
        }
    }
    return count;
}

fn merge(target: *?pim.Report, report: pim.Report) void {
    if (target.*) |*current| current.merge(report) else target.* = report;
}

pub fn pull(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: google.Options) !Report {
    if (!enabled(config, arena, name)) return error.PimNotConfigured;
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return pullOwned(gpa, arena, owner, config, name, options);
}

pub fn pullOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: google.Options) !Report {
    return (try runOwned(gpa, arena, owner, config, name, options, false)).pull;
}

pub fn syncOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: google.Options) !FullReport {
    return runOwned(gpa, arena, owner, config, name, options, true);
}

fn runOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: google.Options, push: bool) !FullReport {
    var result: FullReport = .{};
    const report = &result.pull;
    const io = owner.store.io;
    if (graph.contactsEnabled(config, arena, name) or graph.calendarEnabled(config, arena, name)) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        if (push) {
            const synced = try graph.syncOwned(gpa, scratch.allocator(), owner, config, name, options);
            report.* = synced.pull;
            result.graph_contacts = synced.contacts;
            result.graph_calendar = synced.calendar;
        } else report.* = try graph.pullOwned(gpa, scratch.allocator(), owner, config, name, options);
    }
    if (google.configured(config, arena, name, people.credential)) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var client = try google.init(gpa, a, io, config, name, people.credential, people.base, options);
        defer client.deinit();
        if (push) {
            const synced = try people.sync(gpa, a, owner, &client);
            merge(&report.contacts, synced.pull);
            result.google_contacts = synced.push;
        } else merge(&report.contacts, try people.pull(gpa, a, owner, &client));
    }
    if (google.configured(config, arena, name, calendar.credential)) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var client = try google.init(gpa, a, io, config, name, calendar.credential, calendar.base, options);
        defer client.deinit();
        if (push) {
            const synced = try calendar.sync(gpa, a, owner, &client, config.string(a, name, "email") orelse "");
            merge(&report.calendar, synced.pull);
            result.google_calendar = synced.push;
        } else merge(&report.calendar, try calendar.pull(gpa, a, owner, &client));
    }
    inline for ([_]dav.Kind{ .card, .cal }) |kind| {
        if (dav.configured(config, arena, name, kind)) {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            var client = try dav.Client.init(gpa, a, io, config, name, kind, options);
            defer client.deinit();
            const target = if (kind == .card) &report.contacts else &report.calendar;
            if (push) {
                const synced = try dav.sync(gpa, a, owner, &client);
                merge(target, synced.pull);
                if (kind == .card) result.carddav = synced.push else result.caldav = synced.push;
            } else {
                merge(target, try dav.pull(gpa, a, owner, &client));
            }
        }
    }
    return result;
}
