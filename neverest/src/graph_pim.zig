//! Microsoft Graph personal-information pull, sharing the mail credential
//! and store without applying the producer's pending operations.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const transport = @import("graph_http.zig");
const contacts = @import("graph_contact.zig");
const calendar = @import("graph_calendar.zig");
const pim = @import("pim_store.zig");
const writes = @import("pim_write.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Report = struct {
    contacts: ?pim.Report = null,
    calendar: ?pim.Report = null,

    pub fn merge(self: *Report, other: Report) void {
        if (other.contacts) |report| {
            if (self.contacts) |*current| current.merge(report) else self.contacts = report;
        }
        if (other.calendar) |report| {
            if (self.calendar) |*current| current.merge(report) else self.calendar = report;
        }
    }
};

pub const FullReport = struct { pull: Report = .{}, contacts: ?writes.Report = null, calendar: ?writes.Report = null };

pub fn contactsEnabled(config: himalaya.config.Config, arena: Allocator, name: []const u8) bool {
    return config.tableEnabled(arena, name, "msgraph.contact");
}

pub fn calendarEnabled(config: himalaya.config.Config, arena: Allocator, name: []const u8) bool {
    return config.tableEnabled(arena, name, "msgraph.calendar");
}

pub fn probe(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: transport.Options, owner: ?local.Owner) !usize {
    const contact_enabled = contactsEnabled(config, arena, name);
    const calendar_enabled = calendarEnabled(config, arena, name);
    if (!contact_enabled and !calendar_enabled) return 0;
    var client = try transport.Client.init(gpa, arena, io, config, name, options);
    defer client.deinit();
    var count: usize = 0;
    const policy = try local.source_policy.Policy.parse(config, arena, name);
    if (contact_enabled) {
        const folders = try policy.filter(arena, try contacts.listFolders(gpa, arena, &client));
        if (owner) |held| try held.declare(arena, folders);
        count += folders.len;
    }
    if (calendar_enabled) {
        const calendars = try policy.filter(arena, try calendar.listCalendars(gpa, arena, &client));
        if (owner) |held| try held.declare(arena, calendars);
        count += calendars.len;
    }
    return count;
}

pub fn pull(gpa: Allocator, arena: Allocator, io: Io, config: himalaya.config.Config, name: []const u8, options: transport.Options) !Report {
    const store = try local.Store.fromConfig(config, arena, io, name);
    _ = try store.initialize(arena);
    const owner = try store.acquireOwner(arena);
    defer owner.close();
    return pullOwned(gpa, arena, owner, config, name, options);
}

pub fn pullOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: transport.Options) !Report {
    return (try runOwned(gpa, arena, owner, config, name, options, false)).pull;
}

pub fn syncOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: transport.Options) !FullReport {
    return runOwned(gpa, arena, owner, config, name, options, true);
}

fn runOwned(gpa: Allocator, arena: Allocator, owner: local.Owner, config: himalaya.config.Config, name: []const u8, options: transport.Options, push: bool) !FullReport {
    const contact_enabled = contactsEnabled(config, arena, name);
    const calendar_enabled = calendarEnabled(config, arena, name);
    if (!contact_enabled and !calendar_enabled) return error.GraphPimNotConfigured;
    var client = try transport.Client.init(gpa, arena, owner.store.io, config, name, options);
    defer client.deinit();
    var report: FullReport = .{};
    if (contact_enabled) {
        if (push) {
            const result = try contacts.sync(gpa, arena, owner, &client);
            report.pull.contacts = result.pull;
            report.contacts = result.push;
        } else report.pull.contacts = try contacts.pull(gpa, arena, owner, &client);
    }
    if (calendar_enabled) {
        if (push) {
            const result = try calendar.sync(gpa, arena, owner, &client, config.string(arena, name, "email") orelse "");
            report.pull.calendar = result.pull;
            report.calendar = result.push;
        } else report.pull.calendar = try calendar.pull(gpa, arena, owner, &client);
    }
    return report;
}
