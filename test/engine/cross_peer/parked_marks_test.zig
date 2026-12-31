//! The marks a parked-withdraw group holds on its Peer: a freed change seat
//! names the group moved into it, a detach leaves every group parked and
//! unmarked, a refused retry keeps the groups it did not reach marked while
//! the step encodes the sends that hold the pressure, and a removed or closed
//! recipient session leaves the Node no waiter. The parking and settlement
//! half lives in `parked_test.zig`.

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
const pressure = @import("../../support/pressure.zig");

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
            try self.exporter.session_state.installInboundAnswer(.from(@intCast(i + 1)));
            const answer = self.exporter.session_state.answerTargetNamed(.fromWire(.from(@intCast(i + 1)))).?;
            self.exporter.parkPendingWithdraw(pending, answer, self.receiver_id) catch |err| {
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
};

test "unmarking a change seat names the group moved into it" {
    const Changes = engine.node_services.HandoffChanges;
    var changes: Changes = .empty;
    defer changes.deinit(std.testing.allocator);
    try changes.reserve(std.testing.allocator, 3);

    var dependencies: [3]Dependency = undefined;
    for (&dependencies, &gift_ids) |*dependency, *gift_id| dependency.* = Dependency.init(engine.PeerHandle.from(1), gift_id);
    var seats = [3]usize{ unmarked, unmarked, unmarked };
    for (&seats, dependencies) |*seat, dependency| changes.mark(seat, dependency);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, &seats);

    // The last group takes the first group's seat, and its owner stores it.
    const moved = changes.unmark(&seats[0], dependencies[0]).?;
    try std.testing.expect(std.meta.eql(dependencies[2], moved.dependency));
    try std.testing.expectEqual(@as(usize, 0), moved.seat);
    seats[2] = moved.seat;
    try std.testing.expectEqual(unmarked, seats[0]);
    try std.testing.expectEqual(@as(usize, 2), changes.count());

    // The last seat leaves with nothing to move, and so does the only seat.
    try std.testing.expectEqual(@as(?Changes.Moved, null), changes.unmark(&seats[1], dependencies[1]));
    try std.testing.expectEqual(@as(?Changes.Moved, null), changes.unmark(&seats[2], dependencies[2]));
    try std.testing.expectEqual(@as(usize, 0), changes.count());
    try std.testing.expectEqual(@as(?Changes.Moved, null), changes.unmark(&seats[2], dependencies[2]));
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
    rig.node.removePeer(rig.receiver_id);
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

    const held = try pressure.hold(&rig.exporter);
    try std.testing.expectError(error.OutboundBackpressure, rig.exporter.step());
    try std.testing.expectEqual(@as(usize, 2), rig.exporter.pendingWithdrawCount());
    try rig.expectSeats(&.{ 0, 1 }, &.{});
    try std.testing.expect(rig.exporter.takeOutbound() == null);

    held.release();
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

const drainFrames = pressure.drainFrames;

test "a marked group behind pending sends that fill the budget settles once they encode" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x75, 1);
    defer rig.stop();
    try rig.openAnswer(0);
    try rig.deposit(0);
    rig.mark(0);

    try pressure.fillBudget(&rig.exporter, 9);

    // The transport writes every encoded frame whenever the step reports
    // pressure.
    var sent: usize = 0;
    var refusals: usize = 0;
    while (true) {
        const outcome = rig.exporter.step() catch |err| switch (err) {
            error.OutboundBackpressure => {
                refusals += 1;
                if (refusals > 2) return error.SessionStalled;
                sent += drainFrames(&rig.exporter);
                continue;
            },
            else => return err,
        };
        if (outcome == .idle) break;
    }
    try std.testing.expectEqual(@as(usize, 2), sent);
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.pendingWithdrawCount());
    try rig.expectSeats(&.{}, &.{});
    // The answer carries its settlement and its listener's callback.
    try std.testing.expectEqual(@as(usize, 2), drainFrames(&rig.exporter));
}

test "a marked group held back by encoded frames stays marked without effect until they drain" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x76, 1);
    defer rig.stop();
    try rig.openAnswer(0);
    try rig.deposit(0);

    try rig.exporter.sendBorrowed(pressure.filler(9));
    try std.testing.expectEqual(engine.StepOutcome.progress, try rig.exporter.step());
    rig.exporter.outbound_budget = rig.exporter.queuedOutboundBytes();
    rig.mark(0);

    const queued = rig.exporter.queuedOutboundBytes();
    try std.testing.expectError(error.OutboundBackpressure, rig.exporter.step());
    try std.testing.expectEqual(@as(usize, 1), rig.exporter.pendingWithdrawCount());
    try rig.expectSeats(&.{0}, &.{});
    try std.testing.expectEqual(queued, rig.exporter.queuedOutboundBytes());

    try std.testing.expectEqual(@as(usize, 1), drainFrames(&rig.exporter));
    while ((try rig.exporter.step()) != .idle) {}
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.pendingWithdrawCount());
    try rig.expectSeats(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 2), drainFrames(&rig.exporter));
}

test "a deferral and a withdraw retry that both wait on pressure each go out once after the drain" {
    const allocator = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.start(allocator, 0x77, 1);
    defer rig.stop();
    try rig.openAnswer(0);
    try rig.deposit(0);
    rig.mark(0);

    const projection = try pressure.allocateHeldProjection(&rig.exporter);
    try pressure.installListener(&rig.exporter, projection.answer_name, 11, .settling_only);
    try pressure.fillBudget(&rig.exporter, 9);
    try pressure.settle(&rig.exporter, projection.answer_target, .{ .fulfill = .{ .bytes = try allocator.dupe(u8, "first") } });
    try std.testing.expectEqual(@as(usize, 1), rig.exporter.session_state.local_promises.?.deferred.items.len);

    var sent: usize = 0;
    var refusals: usize = 0;
    while (true) {
        const outcome = rig.exporter.step() catch |err| switch (err) {
            error.OutboundBackpressure => {
                refusals += 1;
                if (refusals > 4) return error.SessionStalled;
                sent += drainFrames(&rig.exporter);
                continue;
            },
            else => return err,
        };
        if (outcome == .idle) break;
    }
    sent += drainFrames(&rig.exporter);
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.session_state.local_promises.?.deferred.items.len);
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.pendingWithdrawCount());
    try rig.expectSeats(&.{}, &.{});
    // The two sends, the deferral's settlement and its listener release, and
    // the withdraw's settlement and its listener's callback.
    try std.testing.expectEqual(@as(usize, 6), sent);
}

test "a recipient session removed with marks outstanding leaves the Node no waiter" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x74, 2);
    defer rig.stop();

    // Both the Peer and the Node hold a mark for each gift.
    for (0..2) |index| {
        rig.mark(index);
        rig.exporter.node_services.get().?.giftDeposited(&gift_ids[index]);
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

test "a recipient session closed with marks outstanding leaves no mark, group or waiter" {
    var rig: Rig = undefined;
    try rig.start(std.testing.allocator, 0x75, 2);
    defer rig.stop();

    for (0..2) |index| {
        rig.mark(index);
        rig.exporter.node_services.get().?.giftDeposited(&gift_ids[index]);
    }
    try std.testing.expectEqual(@as(usize, 2), rig.exporter.handoff_changes.count());
    try std.testing.expectEqual(@as(usize, 2), rig.node.handoffWaiterCount(rig.receiver_id));

    rig.exporter.closeSession();
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.handoff_changes.count());
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.pendingWithdrawCount());
    try std.testing.expectEqual(@as(usize, 0), rig.node.handoffWaiterCount(rig.receiver_id));
    try std.testing.expect(rig.node.nextHandoffChange() == null);

    // A change told to the closed session finds no group to mark.
    rig.mark(0);
    try std.testing.expectEqual(@as(usize, 0), rig.exporter.handoff_changes.count());
}
