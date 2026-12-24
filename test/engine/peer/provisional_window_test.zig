//! A Vat turn's provisional window (ADR-0058) retracts only the delivers the
//! turn queued. Rows older than the window, rows the window queued that are
//! not delivers, and rows a step already emitted stay, each in its place and
//! order, however the window's own rows came and went.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;
const peer_fixture = @import("../../support/peer_fixture.zig");

const profiles = [_]model.CaptpVersion{ .v1_0, .next };

/// The import every deliver targets.
const target_object = 7;

const Retractions = struct {
    count: usize = 0,
    fn record(ctx: *anyopaque, _: engine.OutboundAnswerTarget) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.count += 1;
    }
};

/// A queued row by what tells it apart: a deliver's answer or a listen's
/// listener.
const Row = union(enum) { deliver: u64, listen: u64 };

/// The id of a Node staging batch.
const Batch = @FieldType(@FieldType(@FieldType(engine.PendingOutbound, "item"), "staged"), "batch");

fn batchId(id: u64) Batch {
    return @fromBackingInt(id);
}

/// Hold a queue position for a deliver the Node is still staging.
fn stageRow(peer: *engine.Peer, batch: Batch) !void {
    const reservation = try peer.reserveStagedRow();
    peer.pushPendingAssume(reservation, .{ .staged = .{ .batch = batch, .deliver = true, .answer = null } });
}

fn open(allocator: std.mem.Allocator, profile: model.CaptpVersion) !engine.Peer {
    var peer = peer_fixture.openPeerWith(allocator, .{ .captp_version = profile });
    errdefer peer.deinit();
    try peer.session_state.registerImport(.from(target_object));
    return peer;
}

fn deliver(peer: *engine.Peer, answer: u64) !void {
    try peer.sendBorrowed(.{
        .deliver = .{
            .target = .{ .far = model.FarRef.object(target_object) },
            .args = &.{.{ .symbol = "call" }},
            .answer = .from(answer),
            // Settling stays free for one later listen on this answer.
            .listen_mode = .shortening_only,
        },
    });
}

/// Queue an `op:listen` on an earlier deliver's answer and return its
/// listener.
fn listen(peer: *engine.Peer, answer: u64) !u64 {
    const listener = try peer.exportNextObject();
    try peer.sendBorrowed(listenMessage(answer, listener));
    return listener;
}

fn listenMessage(answer: u64, listener: u64) model.Message {
    return .{ .listen = .{
        .target = .{ .promise = .{ .answer_position = .from(answer) } },
        .listener = .{ .near = .{ .export_position = .from(listener) } },
        .mode = .settling_only,
    } };
}

fn rowOf(row: engine.PendingOutbound) !Row {
    return switch (row.item) {
        .encoded => |sent| .{ .deliver = (sent.answer orelse return error.TestUnexpectedResult).int() },
        .message => |message| switch (message) {
            .listen => |listen_message| switch (listen_message.listener) {
                .near => |near| .{ .listen = near.export_position.int() },
                else => error.TestUnexpectedResult,
            },
            else => error.TestUnexpectedResult,
        },
        else => error.TestUnexpectedResult,
    };
}

fn expectRows(peer: *engine.Peer, expected: []const Row) !void {
    const rows = peer.pending_send.pending();
    try std.testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |want, row| try std.testing.expectEqual(want, try rowOf(row));
}

fn expectAnswers(peer: *engine.Peer, live: []const u64, gone: []const u64) !void {
    for (live) |answer| try std.testing.expect(peer.session_state.outboundAnswer(.from(answer)) != null);
    for (gone) |answer| try std.testing.expect(peer.session_state.outboundAnswer(.from(answer)) == null);
}

test "a retracted window leaves an earlier committed turn's rows in place" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();

        peer.openProvisional();
        try deliver(&peer, 10);
        const listener = try listen(&peer, 10);
        try deliver(&peer, 11);
        peer.commitProvisional();

        peer.openProvisional();
        try deliver(&peer, 20);
        try deliver(&peer, 21);
        var retractions: Retractions = .{};
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 2), retractions.count);
        try expectRows(&peer, &.{ .{ .deliver = 10 }, .{ .listen = listener }, .{ .deliver = 11 } });
        try expectAnswers(&peer, &.{ 10, 11 }, &.{ 20, 21 });
    }
}

test "a retracted window keeps its own non-deliver rows in order" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();
        try deliver(&peer, 10);
        try deliver(&peer, 11);

        peer.openProvisional();
        try deliver(&peer, 20);
        const first = try listen(&peer, 10);
        try deliver(&peer, 21);
        const second = try listen(&peer, 11);
        try deliver(&peer, 22);
        var retractions: Retractions = .{};
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 3), retractions.count);
        try expectRows(&peer, &.{ .{ .deliver = 10 }, .{ .deliver = 11 }, .{ .listen = first }, .{ .listen = second } });
        try expectAnswers(&peer, &.{ 10, 11 }, &.{ 20, 21, 22 });
    }
}

test "a send rolled back inside a window leaves the window's retraction exact" {
    var peer = try open(std.testing.allocator, .next);
    defer peer.deinit();
    // The row just older than the window is a deliver, so a window that
    // reached one row too far would retract it.
    try deliver(&peer, 10);

    peer.openProvisional();
    try deliver(&peer, 20);
    // The deliver already subscribed to its answer's shortening, so the
    // session refuses this listen after its row is queued, and the send
    // pops that row.
    var refused = listenMessage(10, try peer.exportNextObject());
    refused.listen.mode = .shortening_only;
    try std.testing.expectError(error.UnexpectedMessage, peer.sendBorrowed(refused));
    try expectRows(&peer, &.{ .{ .deliver = 10 }, .{ .deliver = 20 } });
    try deliver(&peer, 21);
    try deliver(&peer, 22);
    var retractions: Retractions = .{};
    peer.retractProvisional(&retractions, Retractions.record);

    try std.testing.expectEqual(@as(usize, 3), retractions.count);
    try expectRows(&peer, &.{.{ .deliver = 10 }});
    try expectAnswers(&peer, &.{10}, &.{ 20, 21, 22 });
}

test "rows a step emitted inside a window stay sent when it retracts" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();
        try deliver(&peer, 10);

        peer.openProvisional();
        try deliver(&peer, 20);
        try deliver(&peer, 21);
        // The older row leaves, then the window's first.
        for (0..2) |_| {
            try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
            var frame = peer.takeOutbound() orelse return error.MissingDeliver;
            frame.deinit();
        }
        try deliver(&peer, 22);
        var retractions: Retractions = .{};
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 2), retractions.count);
        try expectRows(&peer, &.{});
        try expectAnswers(&peer, &.{ 10, 20 }, &.{ 21, 22 });
        try std.testing.expectEqual(engine.StepOutcome.idle, try peer.step());
        try std.testing.expect(peer.takeOutbound() == null);
    }
}

test "each window on a Peer retracts only its own rows" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();
        var retractions: Retractions = .{};

        peer.openProvisional();
        try deliver(&peer, 10);
        try deliver(&peer, 11);
        peer.commitProvisional();

        peer.openProvisional();
        try deliver(&peer, 20);
        peer.retractProvisional(&retractions, Retractions.record);
        try std.testing.expectEqual(@as(usize, 1), retractions.count);

        peer.openProvisional();
        try deliver(&peer, 30);
        peer.commitProvisional();

        peer.openProvisional();
        try deliver(&peer, 40);
        try deliver(&peer, 41);
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 3), retractions.count);
        try expectRows(&peer, &.{ .{ .deliver = 10 }, .{ .deliver = 11 }, .{ .deliver = 30 } });
        try expectAnswers(&peer, &.{ 10, 11, 30 }, &.{ 20, 40, 41 });
    }
}

test "a staged row removed inside a window leaves the window's retraction exact" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();
        try deliver(&peer, 10);

        peer.openProvisional();
        try deliver(&peer, 20);
        try stageRow(&peer, batchId(1));
        try std.testing.expect(peer.removeStagedRow(batchId(1), .abandoned) == .removed);
        try deliver(&peer, 21);
        var retractions: Retractions = .{};
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 2), retractions.count);
        try expectRows(&peer, &.{.{ .deliver = 10 }});
        try expectAnswers(&peer, &.{10}, &.{ 20, 21 });
    }
}

test "a staged row that appends nothing leaves the window's retraction exact" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();
        try deliver(&peer, 10);

        peer.openProvisional();
        try stageRow(&peer, batchId(1));
        peer.fillStagedRow(batchId(1), 0);
        try deliver(&peer, 20);
        var retractions: Retractions = .{};
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 1), retractions.count);
        try expectRows(&peer, &.{.{ .deliver = 10 }});
        try expectAnswers(&peer, &.{10}, &.{20});
    }
}

test "a listen withdrawn from inside a window leaves the window's retraction exact" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();
        try deliver(&peer, 10);

        peer.openProvisional();
        try deliver(&peer, 20);
        const listener = try listen(&peer, 10);
        try deliver(&peer, 21);
        peer.withdrawQueuedListen(.from(listener));
        try expectRows(&peer, &.{ .{ .deliver = 10 }, .{ .deliver = 20 }, .{ .deliver = 21 } });
        var retractions: Retractions = .{};
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 2), retractions.count);
        try expectRows(&peer, &.{.{ .deliver = 10 }});
        try expectAnswers(&peer, &.{10}, &.{ 20, 21 });
    }
}

test "a row popped from before a window leaves the window's count at zero" {
    for (profiles) |profile| {
        var peer = try open(std.testing.allocator, profile);
        defer peer.deinit();
        try deliver(&peer, 10);

        peer.openProvisional();
        const popped = peer.popPendingBack() orelse return error.MissingRow;
        popped.item.deinit(&peer);
        try expectRows(&peer, &.{});
        try deliver(&peer, 20);
        var retractions: Retractions = .{};
        peer.retractProvisional(&retractions, Retractions.record);

        try std.testing.expectEqual(@as(usize, 1), retractions.count);
        try expectRows(&peer, &.{});
    }
}
