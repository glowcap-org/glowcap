//! A session whose held input waits for its outbound pressure holds one Node
//! action seat for the relief that lists its wire again. A seat the Node
//! cannot reserve is asked for again at the wire's memory retry while the sweep
//! goes on, and a latched session's seat comes back when it is released,
//! whether its wire closed first or not.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;

const pressure_rig = @import("pressure_rig.zig");
const Rig = pressure_rig.Rig;
const Sibling = @import("sibling.zig").Sibling;
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;
const PendingReservation = glowcap.ocapn.engine.Peer.PendingReservation;

const max_rounds = pressure_rig.max_rounds;
const disabled = std.math.maxInt(usize);

test "a seat the Node cannot reserve waits for memory, and the same sweep moves another wire's input" {
    const allocator = std.testing.allocator;
    var failing = FailingOnce.init(allocator, disabled);
    const rig = try Rig.build(allocator, .{ .fetches = 60, .runtime_allocator = failing.allocator(), .clock_step_ns = std.time.ns_per_us });
    const sibling = try Sibling.attach(rig, true);
    defer {
        rig.destroy();
        sibling.destroy();
    }
    const held = &rig.runtime.held_wires;
    const node = &rig.runtime.core.node;
    const other = rig.runtime.wires.get(sibling.session.peer_handle).?;
    for (0..max_rounds) |_| {
        if (!held.contains(other)) break;
        _ = try sibling.step();
    } else return error.NeverSettled;

    // The sibling's read waits behind a reservation, and so does the rig's.
    const other_peer = sibling.session.served.port.peer;
    const other_hold = try other_peer.reservePendingCharged(other_peer.outbound_budget - other_peer.queuedOutboundBytes(), .producer);
    try sibling.ask();
    _ = try sibling.step();
    try std.testing.expect(other.link.read_deferred and other_peer.relief_latched);
    const hold = try rig.holdBehindReservation();
    const peer = rig.session.served.port.peer;

    // Both reliefs queue their flushes, the sibling's first, and the step
    // that runs them lists both wires with the rig's at the front.
    other_peer.cancelPendingReservation(other_hold);
    peer.cancelPendingReservation(hold.reservation);
    _ = try rig.stepQuiet();
    try std.testing.expect(held.first == hold.wire and hold.wire.held_next == other);

    // A local charge takes the rig's session back to its waterline while its
    // wire is listed, and the Node's queue has no seat to spare.
    var again: ?PendingReservation = try peer.reservePendingCharged(peer.outbound_budget - rig.queued(), .producer);
    defer if (again) |reservation| peer.cancelPendingReservation(reservation);
    failing.lasting = true;
    failing.fail_index = failing.alloc_index;
    var seats: usize = 0;
    defer for (0..seats) |_| node.releasePromiseSettlement();
    for (0..1024) |_| {
        // tolerant: the refused seat is the one that would have spared the queue.
        node.reservePromiseSettlement() catch break;
        seats += 1;
    } else return error.NeverFull;
    failing.lasting = false;

    // The sweep visits the rig's wire first, and its latch is refused the
    // seat. That wire waits, and the sibling's read still moves.
    failing.fail_index = failing.alloc_index;
    _ = try rig.stepQuiet();
    failing.fail_index = disabled;
    try std.testing.expect(failing.induced);
    try std.testing.expect(!hold.wire.closed and hold.wire.memory_retry_due_ms != null and held.contains(hold.wire));
    try std.testing.expect(!other.link.read_deferred and !other.closed);
    try std.testing.expectEqual(@as(usize, 0), sibling.resident.inbound.len);
    // At the retry the pressure is gone, so the held read moves.
    peer.cancelPendingReservation(again.?);
    again = null;
    rig.clock.advanceMs(driver.memory_retry_ms);
    _ = try rig.stepQuiet();
    try std.testing.expect(hold.wire.memory_retry_due_ms == null and !hold.wire.closed);
    try std.testing.expect(!hold.wire.link.read_deferred);
}

test "a latch refused at the listing lists the wire, and the sweep asks again at the memory retry" {
    const allocator = std.testing.allocator;
    var failing = FailingOnce.init(allocator, disabled);
    const rig = try Rig.build(allocator, .{ .fetches = 20, .attended = false, .runtime_allocator = failing.allocator(), .clock_step_ns = std.time.ns_per_us });
    const sibling = try Sibling.attach(rig, true);
    defer {
        rig.destroy();
        sibling.destroy();
    }
    const held = &rig.runtime.held_wires;
    const node = &rig.runtime.core.node;
    const other = rig.runtime.wires.get(sibling.session.peer_handle).?;
    for (0..max_rounds) |_| {
        if (!held.contains(other)) break;
        _ = try sibling.step();
    } else return error.NeverSettled;

    // The rig's parked input waits behind its session's queue, and the
    // sibling's read waits behind a reservation.
    try rig.parkAndPressure(20);
    const wire = rig.wire();
    const peer = rig.session.served.port.peer;
    const other_peer = sibling.session.served.port.peer;
    const other_hold = try other_peer.reservePendingCharged(other_peer.outbound_budget - other_peer.queuedOutboundBytes(), .producer);
    try sibling.ask();
    _ = try sibling.step();
    try std.testing.expect(other.link.read_deferred and other_peer.relief_latched);

    // The sibling's relief lists its wire, and the Node's queue has no seat
    // to spare.
    other_peer.cancelPendingReservation(other_hold);
    _ = try rig.stepQuiet();
    try std.testing.expect(held.contains(other) and !peer.relief_latched);
    failing.lasting = true;
    failing.fail_index = failing.alloc_index;
    var seats: usize = 0;
    defer for (0..seats) |_| node.releasePromiseSettlement();
    for (0..1024) |_| {
        // tolerant: the refused seat is the one that would have spared the queue.
        node.reservePromiseSettlement() catch break;
        seats += 1;
    } else return error.NeverFull;
    failing.lasting = false;

    // The attend finds the parked input waiting for pressure, and its latch
    // is refused the seat. The wire is listed and open.
    failing.fail_index = failing.alloc_index;
    try rig.runtime.attendSession(rig.session);
    failing.fail_index = disabled;
    try std.testing.expect(failing.induced);
    try std.testing.expect(held.contains(wire) and !wire.closed and !peer.relief_latched);

    // The next sweep's `keeps` meets the refusal and paces the retry, and the
    // sibling's read still moves.
    failing.induced = false;
    failing.fail_index = failing.alloc_index;
    _ = try rig.stepQuiet();
    failing.fail_index = disabled;
    try std.testing.expect(failing.induced);
    try std.testing.expect(!wire.closed and wire.memory_retry_due_ms != null and held.contains(wire));
    try std.testing.expect(!other.link.read_deferred and !other.closed);
    rig.clock.advanceMs(driver.memory_retry_ms);
    _ = try rig.stepQuiet();
    try std.testing.expect(!wire.closed and peer.relief_latched and !held.contains(wire));
}

test "a latched session gives its seat back at its release, whether its wire closed first or not" {
    for ([_]bool{ true, false }) |close_first| {
        const rig = try Rig.create(std.testing.allocator, 60);
        defer rig.destroy();
        const node = &rig.runtime.core.node;
        const seats = node.actions.relief_reservations;
        const wire = try rig.holdBehindRefusedWrite();
        const peer = rig.session.served.port.peer;
        try std.testing.expect(peer.relief_latched);
        try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);

        if (close_first) {
            // The window opens and the write fails, which closes the wire
            // with the queue still at the waterline.
            rig.resident.write_fails = true;
            rig.resident.write_open = true;
            _ = try rig.step();
            try std.testing.expect(wire.closed and peer.relief_latched);
            try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);
        }
        try rig.runtime.releaseWire(rig.session);
        try std.testing.expectEqual(seats, node.actions.relief_reservations);
    }
}
