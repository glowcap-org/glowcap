//! A Peer whose input the Host refused for outbound pressure latches its
//! relief on one Node action seat, so the `.flush` that reports the relief
//! never allocates. Only a saturated Peer latches. The seat comes back once:
//! at the relief, which queues the flush, at a drain that takes the Peer under
//! its budget, which queues nothing, or when the Node forgets the Peer.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;
const openKeyedSessionWithCounterpart = @import("harness.zig").openKeyedSessionWithCounterpart;

/// A Node with one open session and its counterpart.
const Scene = struct {
    node: Node,
    handle: engine.PeerHandle,
    counterpart: engine.Peer,

    fn init(self: *Scene) !void {
        self.node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xc0)));
        errdefer self.node.deinit();
        self.handle = try self.node.registerPeer(.{});
        self.counterpart = try openKeyedSessionWithCounterpart(
            std.testing.allocator,
            &self.node,
            self.peer(),
            @as([crypto.seed_bytes]u8, @splat(0xc1)),
        );
    }

    fn deinit(self: *Scene) void {
        self.counterpart.deinit();
        self.node.deinit();
    }

    fn peer(self: *Scene) *engine.Peer {
        return self.node.peer(self.handle).?;
    }

    /// Queue one encoded frame and set the budget at the queued bytes, so the
    /// Peer is saturated by what a drain would take.
    fn saturateEncoded(self: *Scene) !void {
        const p = self.peer();
        try p.session_state.registerImport(.from(7));
        try p.sendBorrowed(.{ .deliver = .{
            .target = .{ .far = .{ .import_position = .from(7) } },
            .args = &.{},
        } });
        try p.stepToIdle();
        try std.testing.expect(p.hasOutbound());
        p.outbound_budget = p.queuedOutboundBytes();
        try std.testing.expect(p.outboundSaturated());
    }
};

test "the latch takes one seat, and the relief gives it back with the session's flush" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const node = &scene.node;
    const p = scene.peer();
    const seats = node.actions.relief_reservations;
    p.outbound_budget = p.queuedOutboundBytes() + 64;
    const reservation = try p.reservePendingCharged(64, false);
    try std.testing.expect(p.outboundSaturated());

    try p.latchOutboundRelief();
    try std.testing.expect(p.relief_latched);
    try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);
    try p.latchOutboundRelief();
    try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);

    const queued = node.actions.queue.liveLen();
    p.cancelPendingReservation(reservation);
    try std.testing.expect(!p.relief_latched);
    try std.testing.expectEqual(seats, node.actions.relief_reservations);
    try std.testing.expectEqual(queued + 1, node.actions.queue.liveLen());
    const unpopped = node.actions.queue.unpopped();
    switch (unpopped[unpopped.len - 1]) {
        .flush => |handle| try std.testing.expectEqual(scene.handle, handle),
        else => return error.NoReliefFlush,
    }
}

test "a drain that takes a latched Peer under its budget gives the seat back and queues nothing" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const node = &scene.node;
    const p = scene.peer();
    const seats = node.actions.relief_reservations;
    try scene.saturateEncoded();
    try p.latchOutboundRelief();
    try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);

    const queued = node.actions.queue.liveLen();
    while (p.takeOutbound()) |frame_value| {
        var frame = frame_value;
        frame.deinit();
    }
    try std.testing.expect(!p.relief_latched);
    try std.testing.expectEqual(seats, node.actions.relief_reservations);
    try std.testing.expectEqual(queued, node.actions.queue.liveLen());
}

test "a refusal under the budget latches nothing and reserves nothing" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const node = &scene.node;
    const p = scene.peer();
    const seats = node.actions.relief_reservations;
    p.outbound_budget = p.queuedOutboundBytes() + 64;
    try std.testing.expect(!p.outboundSaturated());

    try p.latchOutboundRelief();
    try std.testing.expect(!p.relief_latched);
    try std.testing.expectEqual(seats, node.actions.relief_reservations);
}

test "a latched Peer the Node forgets gives its seat back" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const node = &scene.node;
    const seats = node.actions.relief_reservations;
    try scene.saturateEncoded();
    try scene.peer().latchOutboundRelief();
    try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);

    node.removePeer(scene.handle);
    try std.testing.expectEqual(seats, node.actions.relief_reservations);
}
