//! The marks a parked-withdraw group holds on its Peer: the seat each group
//! stores follows the group when another leaves, a detach leaves every group
//! parked and unmarked, a refused retry keeps the groups it did not reach
//! marked, and a closed recipient session leaves the Node no waiter. The
//! parking and settlement half lives in `parked_test.zig`.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;

const fixtures = @import("fixtures.zig");
const repeated = fixtures.repeated;
const recipient_key = fixtures.recipient_key;
const gifter_session = fixtures.gifter_session;
const gifter_side = fixtures.gifter_side;
const GifterSessionFixture = fixtures.GifterSessionFixture;
const peer_fixture = @import("../../support/peer_fixture.zig");

const Dependency = engine.node_services.HandoffDependency;
const unmarked = engine.node_services.HandoffChanges.unmarked;

const gift_ids = [3][32]u8{ @splat(0x41), @splat(0x42), @splat(0x43) };

/// One Peer joined to a Node, with each gift id parked as its own group.
/// Answer `i + 1` belongs to gift `i`.
const Rig = struct {
    exporter: engine.Peer,
    resolver_fixture: GifterSessionFixture,
    node: engine.Node,
    receiver_id: engine.PeerHandle,

    fn start(self: *Rig, allocator: std.mem.Allocator, seed: u8, parked: usize) !void {
        self.exporter = peer_fixture.openPeer(allocator);
        self.resolver_fixture = .{
            .side = gifter_side,
            .session_name = gifter_session,
            .key = recipient_key,
            .gifts = self.exporter.giftRegistry(),
        };
        self.node = engine.Node.init(allocator, repeated(32, seed));
        self.node.setGifterSessionResolver(self.resolver_fixture.resolver());
        self.receiver_id = try self.node.registerPeerOver(&self.exporter);
        self.resolver_fixture.peer_handle = self.receiver_id;
        for (gift_ids[0..parked], 0..) |*gift_id, i| {
            var pending: engine.bootstrap.PendingReceive = .{
                .handoff_count = @intCast(i + 1),
                .recipient_key = recipient_key,
                .gifter_exporter_session = gifter_session,
                .gifter_side = gifter_side,
                .gift_id = try allocator.dupe(u8, gift_id),
            };
            self.exporter.parkPendingWithdraw(pending, .fromWire(.from(@intCast(i + 1))), self.receiver_id) catch |err| {
                pending.deinit(allocator);
                return err;
            };
        }
    }

    fn stop(self: *Rig) void {
        self.node.deinit();
        self.exporter.deinit();
    }

    fn dependency(self: *const Rig, index: usize) Dependency {
        return Dependency.init(self.receiver_id, &gift_ids[index]);
    }

    fn mark(self: *Rig, index: usize) void {
        self.exporter.noteHandoffChange(self.dependency(index));
    }

    /// The answer a settlement of gift `index` resolves.
    fn openAnswer(self: *Rig, index: usize) !void {
        const answer: u64 = @intCast(index + 1);
        try self.exporter.session_state.installInboundAnswer(.from(answer));
        try peer_fixture.receiveListenerForAnswer(&self.exporter, .from(answer));
    }

    fn deposit(self: *Rig, index: usize) !void {
        if (!self.exporter.session_state.hasImport(.from(9))) try self.exporter.session_state.registerImport(.from(9));
        try self.exporter.giftRegistry().depositOwned(
            self.exporter.allocator,
            self.exporter.session_state.limits,
            null,
            &gift_ids[index],
            .{ .far = model.FarRef.object(9) },
        );
    }

    /// Every group in `marked` stores the seat that names it, and every group
    /// in `unmarked_groups` stores none.
    fn expectSeats(self: *Rig, marked: []const usize, unmarked_groups: []const usize) !void {
        try std.testing.expectEqual(marked.len, self.exporter.handoff_changes.count());
        for (marked) |index| {
            const group = self.exporter.pending_withdraws.getPtr(self.dependency(index)).?;
            try std.testing.expect(group.changed_index < self.exporter.handoff_changes.count());
            const seat = self.exporter.handoff_changes.marked.items[group.changed_index];
            try std.testing.expect(std.meta.eql(self.dependency(index), seat));
        }
        for (unmarked_groups) |index| {
            const group = self.exporter.pending_withdraws.getPtr(self.dependency(index)).?;
            try std.testing.expectEqual(unmarked, group.changed_index);
        }
    }

    fn unmarkGroup(self: *Rig, index: usize) void {
        const dependency_value = self.dependency(index);
        self.exporter.unmarkHandoffGroup(self.exporter.pending_withdraws.getPtr(dependency_value).?, dependency_value);
    }
};

test "a group that takes a freed change seat stores the seat that names it" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x71, 3);
    defer rig.stop();

    rig.mark(0);
    rig.mark(1);
    rig.mark(2);
    try rig.expectSeats(&.{ 0, 1, 2 }, &.{});

    // The last group takes the first group's seat, then the second takes it
    // from the last, so each unmark runs the moved-seat store.
    rig.unmarkGroup(0);
    try rig.expectSeats(&.{ 1, 2 }, &.{0});
    rig.unmarkGroup(2);
    try rig.expectSeats(&.{1}, &.{ 0, 2 });
    rig.unmarkGroup(1);
    try rig.expectSeats(&.{}, &.{ 0, 1, 2 });
}

test "detaching a Peer with marked groups leaves them parked for the standalone scan" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x72, 2);
    defer rig.stop();
    try rig.openAnswer(0);
    try rig.openAnswer(1);

    rig.mark(0);
    rig.mark(1);
    try rig.expectSeats(&.{ 0, 1 }, &.{});
    rig.exporter.detachNodeServices();
    try rig.expectSeats(&.{}, &.{ 0, 1 });
    try std.testing.expectEqual(@as(usize, 2), rig.exporter.pendingWithdrawCount());
    try std.testing.expectEqual(@as(usize, 0), rig.node.handoffWaiterCount(rig.receiver_id));

    // With no Node there is no gifter session, so the scan that reads no mark
    // retries both groups and breaks each withdraw.
    while ((try rig.exporter.step()) != .idle) {}
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.pendingWithdrawCount());
    // Each answer carries its settlement and its listener's callback.
    var broken: usize = 0;
    while (rig.exporter.takeOutbound()) |frame_value| {
        var frame = frame_value;
        frame.deinit();
        broken += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), broken);
}

test "a refused retry keeps every marked group marked until pressure clears" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x73, 2);
    defer rig.stop();
    for (0..2) |index| {
        try rig.openAnswer(index);
        try rig.deposit(index);
        rig.mark(index);
    }

    rig.exporter.outbound_budget = 1;
    try std.testing.expectError(error.OutboundBackpressure, rig.exporter.step());
    try std.testing.expectEqual(@as(usize, 2), rig.exporter.pendingWithdrawCount());
    try rig.expectSeats(&.{ 0, 1 }, &.{});
    try std.testing.expect(rig.exporter.takeOutbound() == null);

    rig.exporter.outbound_budget = std.math.maxInt(usize);
    while ((try rig.exporter.step()) != .idle) {}
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.pendingWithdrawCount());
    try rig.expectSeats(&.{}, &.{});
    // Each answer carries its settlement and its listener's callback.
    var settled: usize = 0;
    while (rig.exporter.takeOutbound()) |frame_value| {
        var frame = frame_value;
        frame.deinit();
        settled += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), settled);
}

test "a recipient session removed with marks outstanding leaves the Node no waiter" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x74, 2);
    defer rig.stop();

    // Both the Peer and the Node hold a mark for each gift.
    for (0..2) |index| {
        rig.mark(index);
        rig.exporter.node_services.?.giftDeposited(&gift_ids[index]);
    }
    try std.testing.expect(rig.node.nextHandoffChange() != null);
    try std.testing.expectEqual(@as(usize, 2), rig.node.handoffWaiterCount(rig.receiver_id));

    rig.node.removePeer(rig.receiver_id);
    try std.testing.expectEqual(@as(usize, 0), rig.node.handoffWaiterCount(rig.receiver_id));
    try std.testing.expect(rig.node.nextHandoffChange() == null);
    try rig.expectSeats(&.{}, &.{ 0, 1 });

    // A deposit that lands afterwards finds no waiter to name.
    const services: engine.NodeServices = .{ .node = &rig.node, .peer_handle = rig.receiver_id };
    services.giftDeposited(&gift_ids[0]);
    try std.testing.expect(rig.node.nextHandoffChange() == null);
    var waiters = rig.node.handoffWaiters(rig.dependency(0));
    try std.testing.expect(waiters.next() == null);
}
