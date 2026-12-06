//! A send the Node is still staging holds its place in the recipient's queue
//! (ADR-0058): carriers queued behind it wait, a failed batch releases them in
//! order, and a closing recipient discards the row instead of waiting on it.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;

const Node = engine.Node;

const harness = @import("harness.zig");
const openKeyedSessionWithCounterpart = harness.openKeyedSessionWithCounterpart;

const Fixture = struct {
    node: Node,
    recipient_id: engine.PeerHandle,
    recipient: *engine.Peer,
    counterparts: [2]engine.Peer,
    answer: ?engine.OutboundAnswerTarget,

    fn deinit(self: *Fixture) void {
        for (&self.counterparts) |*counterpart| counterpart.deinit();
        self.node.deinit();
    }
};

/// Queue a deliver carrying an exporter's object (staged until its gift id
/// arrives) and then a plain deliver, both to the recipient's import 2.
fn queueGiftThenPlain(fixture: *Fixture, profile: model.CaptpVersion, provisional: bool) !void {
    const allocator = std.testing.allocator;
    fixture.node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0x91)));
    fixture.recipient_id = try fixture.node.registerPeer(.{ .captp_version = profile });
    const exporter_id = try fixture.node.registerPeer(.{ .captp_version = profile });
    fixture.recipient = fixture.node.peer(fixture.recipient_id).?;
    const exporter = fixture.node.peer(exporter_id).?;
    fixture.counterparts[0] = try openKeyedSessionWithCounterpart(allocator, &fixture.node, fixture.recipient, @as([crypto.seed_bytes]u8, @splat(0x92)));
    fixture.counterparts[1] = try openKeyedSessionWithCounterpart(allocator, &fixture.node, exporter, @as([crypto.seed_bytes]u8, @splat(0x93)));

    try fixture.recipient.session_state.registerImport(.from(2));
    try exporter.session_state.registerImport(.from(4));
    const foreign = try fixture.node.enrollForeign(exporter_id, model.FarRef.object(4));
    fixture.answer = if (provisional) try fixture.recipient.allocateAnswer() else null;
    if (provisional) fixture.recipient.openProvisional();
    try fixture.recipient.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = model.FarRef.object(2) },
        .args = &.{.{ .reference = foreign }},
        .answer = if (fixture.answer) |answer| answer.position else null,
    } });
    try fixture.recipient.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = model.FarRef.object(2) },
        .args = &.{.{ .symbol = "plain" }},
    } });
}

test "a send queued behind a staged gift waits, and its failure releases it" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var fixture: Fixture = undefined;
        try queueGiftThenPlain(&fixture, profile, false);
        defer fixture.deinit();
        const recipient = fixture.recipient;

        try std.testing.expectEqual(engine.StepOutcome.idle, try recipient.step());
        try std.testing.expect(recipient.takeOutbound() == null);

        const ticket = fixture.node.nextAction().?.need_gift_id.ticket;
        _ = fixture.node.giftIdFailed(ticket);
        try std.testing.expectEqual(fixture.recipient_id, fixture.node.nextAction().?.flush);

        try recipient.stepToIdle();
        var frame = recipient.takeOutbound().?;
        defer frame.deinit();
        const deliver = (try codec.dispatch.decodeBodyForProfile(
            recipient.session_state.codec,
            recipient.session_state.captp_version,
            frame.view(),
        )).deliver;
        try std.testing.expectEqualStrings("plain", (try deliver.args.at(0)).symbol);
        try std.testing.expect(recipient.takeOutbound() == null);
    }
}

test "a closing recipient discards a staged row instead of waiting on it" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var fixture: Fixture = undefined;
        try queueGiftThenPlain(&fixture, profile, false);
        defer fixture.deinit();
        const recipient = fixture.recipient;

        recipient.closeSession();
        try recipient.stepToIdle();
        try std.testing.expect(recipient.pending_send.isEmpty());
    }
}

test "a committed turn's staged send filled inside a later window survives its retraction" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var fixture: Fixture = undefined;
        try queueGiftThenPlain(&fixture, profile, true);
        defer fixture.deinit();
        const recipient = fixture.recipient;
        const answer = fixture.answer.?;
        recipient.commitProvisional();

        recipient.openProvisional();
        try recipient.sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(2) },
            .args = &.{.{ .symbol = "late" }},
            .answer = (try recipient.allocateAnswer()).position,
        } });
        const ticket = fixture.node.nextAction().?.need_gift_id.ticket;
        try fixture.node.provideGiftId(ticket, &@as([model.handoff_gift_id_bytes]u8, @splat(0x94)));
        const Retractions = struct {
            count: usize = 0,
            fn record(ctx: *anyopaque, _: engine.OutboundAnswerTarget) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.count += 1;
            }
        };
        var retractions: Retractions = .{};
        recipient.retractProvisional(&retractions, Retractions.record);
        try std.testing.expectEqual(@as(usize, 1), retractions.count);
        while (fixture.node.nextAction()) |action| switch (action) {
            .flush => {},
            else => return error.UnexpectedAction,
        };

        // The filled carrier and the plain deliver behind it leave in order.
        try std.testing.expect(recipient.session_state.outboundAnswer(answer.position) != null);
        try recipient.stepToIdle();
        var delivers: usize = 0;
        while (recipient.takeOutbound()) |frame_value| {
            var frame = frame_value;
            defer frame.deinit();
            const body = try codec.dispatch.decodeBodyForProfile(
                recipient.session_state.codec,
                recipient.session_state.captp_version,
                frame.view(),
            );
            if (body != .deliver) continue;
            const first = try body.deliver.args.at(0);
            switch (delivers) {
                0 => try std.testing.expect(first != .symbol),
                1 => try std.testing.expectEqualStrings("plain", first.symbol),
                else => return error.UnexpectedDeliver,
            }
            delivers += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), delivers);
    }
}

test "retracting a staged gift retires its queued release without sending either" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var fixture: Fixture = undefined;
        try queueGiftThenPlain(&fixture, profile, true);
        defer fixture.deinit();
        const recipient = fixture.recipient;
        const answer = fixture.answer.?;
        try std.testing.expect(recipient.isWireAnswer(answer));
        const release = try recipient.reserveAnswerRelease();
        recipient.publishAnswerRelease(release, answer);
        const Retractions = struct {
            count: usize = 0,
            answer: ?engine.OutboundAnswerTarget = null,
            fn record(ctx: *anyopaque, target: engine.OutboundAnswerTarget) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.count += 1;
                self.answer = target;
            }
        };
        var retractions: Retractions = .{};
        recipient.retractProvisional(&retractions, Retractions.record);
        while (fixture.node.nextAction()) |action| switch (action) {
            .flush, .need_gift_id => {},
            else => return error.UnexpectedAction,
        };
        try std.testing.expectEqual(@as(usize, 1), retractions.count);
        try std.testing.expectEqual(answer, retractions.answer.?);
        try recipient.stepToIdle();
        try std.testing.expect(recipient.takeOutbound() == null);
        try std.testing.expect(!recipient.canObserveAnswer(answer));
        try std.testing.expect(!recipient.isWireAnswer(answer));
        try std.testing.expect(recipient.session_state.outboundAnswer(answer.position) == null);
        try std.testing.expectEqual(@as(usize, 0), recipient.pending_send_bytes);
        try std.testing.expectEqual(@as(usize, 0), recipient.pending_send_reservations);
    }
}
