//! Graph MIME submission shares the durable producer intent lifecycle with
//! SMTP. Graph files accepted mail in the provider's Sent Items folder.
const std = @import("std");
const himalaya = @import("himalaya");
const local = @import("store.zig");
const submit = @import("submit.zig");
const transport = @import("graph_http.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Db = himalaya.db.Db;

pub const source = "msgraph-mail";

pub fn declareCapabilities(owner: local.Owner, arena: Allocator) !void {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    const source_id = try store.sourceId(arena, source);
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.rollback();
    const capabilities = [_]struct { name: []const u8, support: []const u8 }{
        .{ .name = "mail.message.add", .support = "partial" },
        .{ .name = "mail.message.copy", .support = "full" },
        .{ .name = "mail.message.move", .support = "full" },
        .{ .name = "mail.message.remove", .support = "partial" },
        .{ .name = "mail.message.update", .support = "none" },
        .{ .name = "mail.flags.seen", .support = "full" },
        .{ .name = "mail.flags.flagged", .support = "full" },
        .{ .name = "mail.flags.answered", .support = "none" },
        .{ .name = "mail.flags.draft", .support = "partial" },
        .{ .name = "mail.flags.keywords", .support = "none" },
        .{ .name = "mail.submit", .support = "full" },
        .{ .name = "mail.submit.copy", .support = "partial" },
        .{ .name = "collection.create", .support = "none" },
        .{ .name = "collection.rename", .support = "none" },
        .{ .name = "collection.delete", .support = "none" },
    };
    for (capabilities) |capability| {
        // Preserve restrictions previously written for this account.
        try db.run(
            "INSERT INTO capabilities(account,source,collection,capability,support) VALUES(?1,?2,NULL,?3,?4) " ++
                "ON CONFLICT DO UPDATE SET support=excluded.support,detail=NULL " ++
                "WHERE capabilities.support<>'none' AND (excluded.support='none' OR (capabilities.support='full' AND excluded.support='partial'))",
            &.{ .{ .text = store.account }, .{ .text = source_id }, .{ .text = capability.name }, .{ .text = capability.support } },
        );
    }
    const restrictions = [_]struct { capability: []const u8, role: []const u8 }{
        .{ .capability = "mail.message.add", .role = "drafts" },
        .{ .capability = "mail.submit.copy", .role = "sent" },
    };
    for (restrictions) |restriction| {
        try db.run(
            "INSERT INTO capabilities(account,source,collection,capability,support) " ++
                "SELECT c.account,s.source,c.id,?3,CASE WHEN c.role=?4 THEN 'full' ELSE 'none' END " ++
                "FROM collections c JOIN sources s ON s.collection=c.id WHERE c.account=?1 AND s.source=?2 AND c.kind='message/rfc822' " ++
                "ON CONFLICT DO UPDATE SET support=excluded.support,detail=NULL " ++
                "WHERE capabilities.support<>'none' AND excluded.support='none'",
            &.{ .{ .text = store.account }, .{ .text = source_id }, .{ .text = restriction.capability }, .{ .text = restriction.role } },
        );
    }
    try db.exec("COMMIT;");
}

pub fn drain(gpa: Allocator, arena: Allocator, owner: local.Owner, client: *transport.Client) !submit.Report {
    const store = owner.store;
    const db = try store.open(arena, true);
    defer db.close();
    const ids = try submit.pending(db, arena, store);
    var report: submit.Report = .{};
    for (ids) |id| {
        try Io.checkCancel(store.io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const intent = (try submit.load(db, a, store, id)) orelse continue;
        const result = try deliver(db, a, store, client, intent);
        report.note(result);
    }
    return report;
}

const Mark = struct {
    db: Db,
    id: i64,

    fn begin(context: *anyopaque) !void {
        const self: *Mark = @ptrCast(@alignCast(context));
        try submit.beginHandover(self.db, self.id);
    }
};

fn preHandover(db: Db, id: i64, reason: ?[]const u8) !submit.Outcome {
    try submit.failBeforeHandover(db, id, reason);
    return if (reason != null) .parked else .retryable;
}

fn deliver(db: Db, arena: Allocator, store: local.Store, client: *transport.Client, intent: submit.Intent) !submit.Outcome {
    const envelope = (intent.decode(arena) catch |err| switch (err) {
        error.InvalidSubmitPayload => return preHandover(db, intent.id, "Malformed submit payload"),
        else => return err,
    }) orelse return .skipped;
    if (!mem.eql(u8, envelope.source, try store.sourceId(arena, source))) return .skipped;
    const copy = submit.copyTarget(db, store, envelope.copy, true) catch |err| switch (err) {
        error.InvalidCopyCollection => return preHandover(db, intent.id, "Requested sent copy collection is unavailable"),
        else => return err,
    };
    if (copy != null) return preHandover(db, intent.id, "Graph MIME submission files mail in Sent Items only");
    const hash = intent.hash orelse return preHandover(db, intent.id, "Submit body is missing");
    const producer: himalaya.Client = .{ .io = store.io, .root = store.root, .account = store.account };
    const raw = producer.readObject(arena, hash) catch |err| switch (err) {
        error.FileNotFound, error.CorruptObject, error.InvalidObjectHash => return preHandover(db, intent.id, "Submit body is missing or corrupt"),
        else => return err,
    };
    // Graph MIME sends to the addresses in the message, whereas an SMTP
    // submission uses its envelope. Never transmit different recipients
    // from the ones the producer requested.
    if (!try submit.matchesEnvelope(arena, raw, envelope)) return preHandover(db, intent.id, "Graph MIME envelope disagrees with the queued sender or recipients");
    const payload = try transport.mimePayload(arena, raw);
    const url = try client.url(arena, "/sendMail", .{});
    var mark: Mark = .{ .db = db, .id = intent.id };
    var handover: transport.Handover = .{ .context = &mark, .mark = Mark.begin };
    const response = client.requestMarked(arena, .POST, url, payload, transport.max_json_bytes, &handover) catch |err| {
        if (handover.mark_error) |failure| return failure;
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        if (handover.started) return .unconfirmed;
        return preHandover(db, intent.id, null);
    };
    switch (response.status) {
        202 => {
            try submit.acknowledge(db, arena, intent, null);
            return .sent;
        },
        401, 408, 429 => {
            try submit.rejected(db, intent.id, null);
            return .retryable;
        },
        // A gateway or server error may be answering after it accepted the
        // request, so keep the hold. It will never be automatically resent.
        else => {
            if (response.status >= 400 and response.status < 500) {
                const reason = try std.fmt.allocPrint(arena, "Graph submit rejected ({d})", .{response.status});
                try submit.rejected(db, intent.id, reason);
                return .parked;
            }
            return .unconfirmed;
        },
    }
}
