//! Native pimdir owner and synchronization library for Cairn.
const std = @import("std");
pub const schema = @embedFile("schema/0001_init.sql");
pub const Config = @import("himalaya").config.Config;
pub const store = @import("store.zig");
pub const Store = store.Store;
pub const imap = @import("imap.zig");
pub const queue = @import("queue.zig");
pub const submit = @import("submit.zig");
pub const smtp = @import("smtp.zig");
pub const graph = @import("graph.zig");
pub const gmail = @import("gmail.zig");
pub const pim_format = @import("pim_format.zig");
pub const pim_store = @import("pim_store.zig");
pub const pim_time = @import("pim_time.zig");
pub const pim_calendar = @import("pim_calendar.zig");
pub const graph_contact = @import("graph_contact.zig");
pub const graph_event = @import("graph_event.zig");
pub const graph_calendar = @import("graph_calendar.zig");
pub const graph_pim = @import("graph_pim.zig");
pub const remote_http = @import("remote_http.zig");
pub const google_person = @import("google_person.zig");
pub const google_people = @import("google_people.zig");
pub const google_event = @import("google_event.zig");
pub const google_calendar = @import("google_calendar.zig");
pub const pim_pull = @import("pim_pull.zig");
pub const dav_xml = @import("dav_xml.zig");
pub const dav_url = @import("dav_url.zig");
pub const dav = @import("dav.zig");
pub const source_config = @import("source_config.zig");

fn directMail(arena: std.mem.Allocator, config: Config, name: []const u8) ?source_config.Backend {
    if (graph.enabled(config, arena, name)) return .@"msgraph-mail";
    if (gmail.enabled(config, arena, name)) return .gmail;
    if (config.raw(arena, name, "imap.server") != null) return .imap;
    return null;
}

fn hasDirectSource(arena: std.mem.Allocator, config: Config, name: []const u8) bool {
    return directMail(arena, config, name) != null or pim_pull.enabled(config, arena, name);
}

pub fn mailEnabled(config: Config, arena: std.mem.Allocator, name: []const u8) !bool {
    if (directMail(arena, config, name) != null) return true;
    for ((try source_config.read(arena, config, name)).named) |endpoint| if (endpoint.backend.mail()) return true;
    return false;
}

pub fn contactsEnabled(config: Config, arena: std.mem.Allocator, name: []const u8) !bool {
    if (pim_pull.contactsEnabled(config, arena, name)) return true;
    for ((try source_config.read(arena, config, name)).named) |endpoint| if (pim_pull.contactsEnabled(endpoint.config, arena, name)) return true;
    return false;
}

pub fn calendarEnabled(config: Config, arena: std.mem.Allocator, name: []const u8) !bool {
    if (pim_pull.calendarEnabled(config, arena, name)) return true;
    for ((try source_config.read(arena, config, name)).named) |endpoint| if (pim_pull.calendarEnabled(endpoint.config, arena, name)) return true;
    return false;
}

fn selectSource(owner: store.Owner, endpoint: source_config.Endpoint) store.Owner {
    var selected = owner;
    selected.store.policy.active = endpoint;
    return selected;
}

pub const AccountInfo = struct {
    name: []const u8,
    default: bool,
    backends: []const []const u8,
    notBuilt: []const []const u8 = &.{},
};

fn appendBackend(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), value: []const u8) !void {
    for (list.items) |known| if (std.mem.eql(u8, known, value)) return;
    try list.append(arena, value);
}

pub fn accountList(arena: std.mem.Allocator, config: Config) ![]const AccountInfo {
    const accounts = try config.accountList(arena);
    const results = try arena.alloc(AccountInfo, accounts.len);
    const google = @import("google_http.zig");
    for (accounts, results) |account, *result| {
        const name = account.name;
        var backends: std.ArrayList([]const u8) = .empty;
        if (config.raw(arena, name, "imap.server") != null and !graph.enabled(config, arena, name) and !gmail.enabled(config, arena, name)) try backends.append(arena, "imap");
        if (gmail.enabled(config, arena, name)) try backends.append(arena, "gmail");
        if (config.raw(arena, name, "smtp.server") != null) try backends.append(arena, "smtp");
        if (graph.enabled(config, arena, name) or graph_pim.contactsEnabled(config, arena, name) or graph_pim.calendarEnabled(config, arena, name)) try backends.append(arena, "msgraph");
        if (google.configured(config, arena, name, google_people.credential)) try backends.append(arena, "gpeople");
        if (google.configured(config, arena, name, google_calendar.credential)) try backends.append(arena, "gcal");
        if (dav.configured(config, arena, name, .card)) try backends.append(arena, "carddav");
        if (dav.configured(config, arena, name, .cal)) try backends.append(arena, "caldav");
        const sources = try source_config.read(arena, config, name);
        for (sources.named) |endpoint| {
            try appendBackend(arena, &backends, endpoint.backend.protocol());
            if (endpoint.config.raw(arena, name, "smtp.server") != null) try appendBackend(arena, &backends, "smtp");
        }
        var unavailable: std.ArrayList([]const u8) = .empty;
        if (sources.jmap) {
            try appendBackend(arena, &backends, "jmap");
            try unavailable.append(arena, "jmap");
        }
        if (sources.targets) try unavailable.append(arena, "targets");
        result.* = .{ .name = name, .default = account.default, .backends = try backends.toOwnedSlice(arena), .notBuilt = try unavailable.toOwnedSlice(arena) };
    }
    return results;
}

pub fn checkAccount(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options) !usize {
    _ = try Store.fromConfig(config, arena, io, name);
    return probe(gpa, arena, io, config, name, options, null);
}

pub fn declareAccount(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options) !usize {
    const shared = try Store.fromConfig(config, arena, io, name);
    _ = try shared.initialize(arena);
    const owner = try shared.acquireOwner(arena);
    defer owner.close();
    return probe(gpa, arena, io, config, name, options, owner);
}

fn probe(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options, owner: ?store.Owner) !usize {
    const sources = try source_config.read(arena, config, name);
    try sources.requireLocal();
    const direct = hasDirectSource(arena, config, name);
    if (!direct and sources.named.len == 0) return error.NoSyncSourceConfigured;
    var count: usize = if (direct) try probeSource(gpa, arena, io, config, name, options, owner) else 0;
    for (sources.named) |endpoint| count += try probeSource(gpa, arena, io, endpoint.config, name, options, if (owner) |held| selectSource(held, endpoint) else null);
    return count;
}

fn probeSource(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options, owner: ?store.Owner) !usize {
    const has_pim = pim_pull.enabled(config, arena, name);
    var count: usize = if (graph.enabled(config, arena, name))
        try graph.probe(gpa, arena, io, config, name, options, owner)
    else if (gmail.enabled(config, arena, name))
        try gmail.probe(gpa, arena, io, config, name, options, owner)
    else if (config.raw(arena, name, "imap.server") != null)
        try imap.probe(arena, io, config, name, owner)
    else if (has_pim)
        0
    else
        return error.NoSyncSourceConfigured;
    if (has_pim) count += try pim_pull.probe(gpa, arena, io, config, name, options, owner);
    if (owner == null and !graph.enabled(config, arena, name)) try smtp.check(arena, io, config, name);
    return count;
}

/// A manual full synchronization owns the shared store across all enabled
/// media types. Receive-only entry points continue to avoid queue handling.
pub fn sync(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options) !imap.FullReport {
    const sources = try source_config.read(arena, config, name);
    try sources.requireLocal();
    const direct = hasDirectSource(arena, config, name);
    if (!direct and sources.named.len == 0) return error.NoSyncSourceConfigured;
    const shared = try Store.fromConfig(config, arena, io, name);
    _ = try shared.initialize(arena);
    const owner = try shared.acquireOwner(arena);
    defer owner.close();
    var report: imap.FullReport = if (direct) try syncSource(gpa, arena, owner, config, name, options) else .{};
    for (sources.named) |endpoint| report.merge(try syncSource(gpa, arena, selectSource(owner, endpoint), endpoint.config, name, options));
    return report;
}

fn syncSource(gpa: std.mem.Allocator, arena: std.mem.Allocator, owner: store.Owner, config: Config, name: []const u8, options: graph.Options) !imap.FullReport {
    const has_pim = pim_pull.enabled(config, arena, name);
    var report: imap.FullReport = if (graph.enabled(config, arena, name))
        try graph.syncOwned(gpa, arena, owner, config, name, options)
    else if (gmail.enabled(config, arena, name))
        try gmail.syncOwned(gpa, arena, owner, config, name, options)
    else if (config.raw(arena, name, "imap.server") != null)
        try imap.syncOwned(gpa, arena, owner, config, name)
    else if (has_pim)
        .{ .queue = try queue.drain(gpa, arena, owner) }
    else
        return error.NoSyncSourceConfigured;
    if (has_pim) report.pim = try pim_pull.syncOwned(gpa, arena, owner, config, name, options);
    return report;
}

pub fn pullMail(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options, inbox_only: bool) !imap.Report {
    const sources = try source_config.read(arena, config, name);
    try sources.requireLocal();
    if (!try mailEnabled(config, arena, name)) return error.NoSyncSourceConfigured;
    const shared = try Store.fromConfig(config, arena, io, name);
    _ = try shared.initialize(arena);
    const owner = try shared.acquireOwner(arena);
    defer owner.close();
    var report: imap.Report = .{};
    var failure: ?anyerror = null;
    if (directMail(arena, config, name)) |backend| {
        const pulled = pullMailSource(gpa, arena, owner, config, name, options, backend, inbox_only) catch |err| blk: {
            if (err == error.Canceled) return err;
            failure = err;
            break :blk imap.Report{};
        };
        report.merge(pulled);
    }
    for (sources.named) |endpoint| {
        if (!endpoint.backend.mail()) continue;
        const pulled = pullMailSource(gpa, arena, selectSource(owner, endpoint), endpoint.config, name, options, endpoint.backend, inbox_only) catch |err| {
            if (err == error.Canceled) return err;
            std.log.warn("inbox pull failed for '{s}/{s}': {s}", .{ name, endpoint.name, @errorName(err) });
            if (failure == null) failure = err;
            continue;
        };
        report.merge(pulled);
    }
    if (failure) |err| return err;
    return report;
}

fn pullMailSource(gpa: std.mem.Allocator, arena: std.mem.Allocator, owner: store.Owner, config: Config, name: []const u8, options: graph.Options, backend: source_config.Backend, inbox_only: bool) !imap.Report {
    return switch (backend) {
        .imap => imap.pullOwned(gpa, arena, owner, config, name, inbox_only),
        .gmail => gmail.pullOwned(gpa, arena, owner, config, name, options, inbox_only),
        .@"msgraph-mail" => graph.pullOwned(gpa, arena, owner, config, name, options, inbox_only),
        else => error.NoSyncSourceConfigured,
    };
}

pub fn pullPim(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options) !pim_pull.Report {
    const sources = try source_config.read(arena, config, name);
    try sources.requireLocal();
    if (!try contactsEnabled(config, arena, name) and !try calendarEnabled(config, arena, name)) return error.PimNotConfigured;
    const shared = try Store.fromConfig(config, arena, io, name);
    _ = try shared.initialize(arena);
    const owner = try shared.acquireOwner(arena);
    defer owner.close();
    var report: pim_pull.Report = .{};
    if (pim_pull.enabled(config, arena, name)) report.merge(try pim_pull.pullOwned(gpa, arena, owner, config, name, options));
    for (sources.named) |endpoint| {
        if (!endpoint.backend.mail()) report.merge(try pim_pull.pullOwned(gpa, arena, selectSource(owner, endpoint), endpoint.config, name, options));
    }
    return report;
}

pub fn drainIntents(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, config: Config, name: []const u8, options: graph.Options) !submit.Report {
    const sources = try source_config.read(arena, config, name);
    try sources.requireLocal();
    const shared = try Store.fromConfig(config, arena, io, name);
    _ = try shared.initialize(arena);
    const owner = try shared.acquireOwner(arena);
    defer owner.close();
    var report: submit.Report = .{};
    if (directMail(arena, config, name)) |backend| report.merge(try drainSourceIntents(gpa, arena, owner, config, name, options, backend)) else if (config.raw(arena, name, "smtp.server") != null) report.merge(try smtp.drain(gpa, arena, owner, config, name));
    for (sources.named) |endpoint| if (endpoint.backend.mail()) {
        report.merge(try drainSourceIntents(gpa, arena, selectSource(owner, endpoint), endpoint.config, name, options, endpoint.backend));
    };
    return report;
}

fn drainSourceIntents(gpa: std.mem.Allocator, arena: std.mem.Allocator, owner: store.Owner, config: Config, name: []const u8, options: graph.Options, backend: source_config.Backend) !submit.Report {
    return switch (backend) {
        .imap => smtp.drain(gpa, arena, owner, config, name),
        .gmail => gmail.drainIntentsOwned(gpa, arena, owner, config, name, options),
        .@"msgraph-mail" => graph.drainIntentsOwned(gpa, arena, owner, config, name, options),
        else => error.NoSyncSourceConfigured,
    };
}

test {
    _ = store;
    _ = source_config;
    _ = @import("mail_scope.zig");
    _ = imap;
    _ = queue;
    _ = smtp;
    _ = graph;
    _ = gmail;
    _ = @import("gmail_http.zig");
    _ = @import("graph_http.zig");
    _ = pim_format;
    _ = pim_store;
    _ = pim_time;
    _ = pim_calendar;
    _ = graph_contact;
    _ = graph_event;
    _ = graph_pim;
    _ = remote_http;
    _ = google_person;
    _ = google_people;
    _ = google_event;
    _ = @import("ical_write.zig");
    _ = @import("vcard_write.zig");
    _ = @import("google_http.zig");
    _ = dav_xml;
    _ = dav_url;
    _ = @import("unicode_lower.zig");
}
