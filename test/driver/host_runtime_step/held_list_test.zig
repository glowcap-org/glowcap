//! The runtime lists the wires whose held input the sweep can move now
//! (`HostRuntime.held_wires`), and the sweep and the park bound walk only
//! those. A wire that holds input it cannot move stays off the list, and the
//! event that makes it movable lists it: the open's commit, the attend, the
//! write that drains the waterline, the flush a released charge queues for a
//! pressured session, and the read. The walk itself stays sound
//! when a visit unlists, frees, or lists other wires.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const HeldWires = driver.HostRuntime.HeldWires;
const Wire = driver.HostRuntime.Wire;

const model = glowcap.ocapn.model;
const net = glowcap.net;
const testing_hooks = driver.HostRuntime.testing;

const pressure_rig = @import("pressure_rig.zig");
const Rig = pressure_rig.Rig;
const Sibling = @import("sibling.zig").Sibling;
const RedeemRig = @import("redeem_rig.zig").Rig;
const max_rounds = pressure_rig.max_rounds;
const residents = @import("../host_runtime_multiplexed/residents.zig");
const Accepting = residents.AcceptOwnershipResident;
const RawPartner = @import("raw_partner.zig").RawPartner;
const Provider = @import("accept_scene.zig").Provider;
const Treasure = @import("harness.zig").Treasure;
const PendingReservation = glowcap.ocapn.engine.Peer.PendingReservation;

/// The timeout a test hands the park bound: one that is not a poll.
const park_ms: i32 = 50;

fn listedCount(list: *const HeldWires) usize {
    var count: usize = 0;
    var cursor = list.first;
    while (cursor) |wire| : (cursor = wire.held_next) count += 1;
    return count;
}

test "a read held behind a refused write stays off the list, and so does an idle sibling" {
    const rig = try Rig.create(std.testing.allocator, 60);
    const sibling = try Sibling.attach(rig, true);
    defer {
        rig.destroy();
        sibling.destroy();
    }
    const held = &rig.runtime.held_wires;
    const idle = rig.runtime.wires.get(sibling.session.peer_handle).?;
    // The sibling's open may leave its first read for the sweep, which
    // finishes it and unlists the wire.
    for (0..max_rounds) |_| {
        if (!held.contains(idle)) break;
        _ = try sibling.step();
    } else return error.NeverSettled;

    const busy = try rig.holdBehindRefusedWrite();
    for (0..5) |_| {
        _ = try rig.stepQuiet();
        _ = try sibling.step();
        try std.testing.expect(!held.contains(idle));
        try std.testing.expect(!held.contains(busy));
    }
    try std.testing.expect(busy.link.read_deferred);
    try std.testing.expectEqual(@as(usize, 0), listedCount(held));
    try std.testing.expect(!testing_hooks.sweepWorkRemains(&rig.runtime, null));
    try std.testing.expectEqual(park_ms, testing_hooks.parkBoundMs(&rig.runtime, park_ms, null));
}

test "the write that drains the waterline lists the held read, and the next step reads it" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const held = &rig.runtime.held_wires;
    const wire = try rig.holdBehindRefusedWrite();
    _ = try rig.stepQuiet();
    try std.testing.expect(!held.contains(wire));

    // The writable event sends the refused write and the queue behind it.
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.output == .idle and !rig.session.outboundPressured());
    try std.testing.expectEqual(@as(u32, 0), rig.session.transport_held_bytes);
    try std.testing.expect(wire.link.read_deferred and rig.resident.inbound.len != 0);
    try std.testing.expect(held.contains(wire));
    // The listed wire is the session a wait would step, so only that wait
    // may park on it.
    try std.testing.expect(held.first == wire and wire.held_next == null);
    try std.testing.expect(!testing_hooks.sweepWorkRemains(&rig.runtime, rig.session));
    try std.testing.expect(testing_hooks.sweepWorkRemains(&rig.runtime, null));
    try std.testing.expectEqual(@as(i32, 0), testing_hooks.parkBoundMs(&rig.runtime, park_ms, null));

    _ = try rig.stepQuiet();
    try std.testing.expect(!wire.link.read_deferred);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.inbound.len);
    try std.testing.expect(!held.contains(wire));
}

/// The rig's wire, found before its open commits, when `observed.session`
/// is still unset: the one that is not the sibling's.
fn openingWire(rig: *Rig, sibling: *Sibling) !*Wire {
    var wires = rig.runtime.wires.valueIterator();
    while (wires.next()) |entry| {
        if (entry.*.session != sibling.session) return entry.*;
    }
    return error.NoOpeningWire;
}

test "a read that stops at an open still pending stays off the list until the open commits" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 4, .opens_on_read = true });
    const sibling = try Sibling.attach(rig, true);
    defer {
        rig.destroy();
        sibling.destroy();
    }
    const held = &rig.runtime.held_wires;
    // The hello and every fetch arrive as one read, which stops at the open.
    // `stepSession` advances pending opens before its read and not after,
    // so the open still owns the session when the step returns.
    rig.resident.offer(&rig.burst);
    _ = try rig.resident.wake.nudge();
    _ = try rig.runtime.stepSession(sibling.session, 0);
    const wire = try openingWire(rig, sibling);
    try std.testing.expect(rig.observed.session == null);
    try std.testing.expect(wire.link.read_deferred and wire.session.inboundResumable());
    try std.testing.expect(!held.contains(wire));

    // The next step commits the open, which lists the wire.
    _ = try rig.runtime.stepSession(sibling.session, 0);
    const session = rig.observed.session orelse return error.NeverOpened;
    try std.testing.expectEqual(wire.session, session);
    try std.testing.expect(held.contains(wire));

    rig.session = session;
    _ = try rig.stepQuiet();
    try std.testing.expect(!wire.link.read_deferred and !session.inboundResumable());
    try std.testing.expect(!held.contains(wire));
    try rig.expectAnswersInOrder();
}

test "a redeem whose opening read left a fetch in the tail stays off the list until its report commits the open" {
    var rig: RedeemRig = undefined;
    try rig.init(.{ .ms = 10_000 });
    defer rig.deinit();
    var written: std.ArrayList(u8) = .empty;
    defer written.deinit(std.testing.allocator);
    rig.f.resident.written = &written;
    try rig.connect();
    // The partner opens on the runtime's hello and sends a fetch behind its
    // own, so the read that opens the redeem leaves the fetch in the tail.
    try rig.partner.inbox.appendSlice(std.testing.allocator, written.items);
    try rig.partner.feedInbox();
    try std.testing.expect(rig.partner.session.sessionOpen());
    _ = try rig.partner.host.fetch(rig.partner.session, "treasure");
    try rig.partner.takeWire(&rig.hello);
    rig.holdDeadline();
    try rig.deliverHello();
    try rig.step();
    try std.testing.expect(rig.stage() == .opened_report);
    const session = rig.f.runtime.pending_opens.items[0].stage.opened_report.session;
    const wire = rig.f.runtime.wires.get(session.peer_handle).?;
    const held = &rig.f.runtime.held_wires;
    try std.testing.expect(session.inboundResumable());
    try std.testing.expect(!held.contains(wire));

    // The due report commits the open, which lists the wire.
    rig.becomeDue();
    try rig.step();
    try std.testing.expectEqual(@as(usize, 0), rig.rows());
    try std.testing.expect(held.contains(wire));

    written.clearRetainingCapacity();
    try rig.step();
    try std.testing.expect(!session.inboundResumable());
    try std.testing.expect(!held.contains(wire));
    try rig.partner.inbox.appendSlice(std.testing.allocator, written.items);
    try rig.partner.feedInbox();
}

test "parked input stays off the list until the attend, and the flush that makes room lists what the replay left" {
    const fetches = 60;
    const rig = try Rig.createWith(std.testing.allocator, fetches, false, pressure_rig.waterline);
    defer rig.destroy();
    const held = &rig.runtime.held_wires;
    try rig.park(fetches);
    const wire = rig.wire();
    _ = try rig.stepQuiet();
    try std.testing.expect(wire.link.parked.items.len != 0);
    try std.testing.expect(!held.contains(wire));

    // The replay feeds the parked input until the waterline, and the core
    // keeps the rest in its tail. The pressured wire stays off the list, and
    // the flush the replay queued writes the replies and lists it. The write
    // dispatches nothing itself, so the next step's sweep moves the tail.
    try rig.runtime.attendSession(rig.session);
    try std.testing.expect(rig.session.outboundPressured() and rig.session.inboundResumable());
    try std.testing.expect(!held.contains(wire));
    const tail = rig.session.feed_tail.len;
    _ = try rig.stepQuiet();
    try std.testing.expectEqual(tail, rig.session.feed_tail.len);
    try std.testing.expect(held.contains(wire));
    _ = try rig.stepQuiet();
    try std.testing.expect(rig.session.feed_tail.len < tail);

    for (0..max_rounds) |_| {
        if (!rig.session.inboundResumable()) break;
        _ = try rig.stepQuiet();
    } else return error.NeverDrained;
    try std.testing.expect(!held.contains(wire));
    try rig.expectAnswersInOrder();
}

test "a charge released without a write lists the held read, and the next step reads it with the window still shut" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const held = try rig.holdBehindReservation();
    const peer = rig.session.served.port.peer;
    try std.testing.expectEqual(park_ms, testing_hooks.parkBoundMs(&rig.runtime, park_ms, null));

    // Canceling the reservation takes the session under its waterline, and
    // the latch queues the session's flush on the seat it reserved.
    peer.cancelPendingReservation(held.reservation);
    try std.testing.expect(!rig.session.outboundPressured() and !peer.relief_latched);

    // The window never opens, so no writable event can end the wait. The
    // step runs the relief's flush, whose write lists the wire, and the next
    // step's sweep reads the held fetch.
    _ = try rig.step();
    try std.testing.expect(held.wire.link.output == .pending and !rig.resident.write_open);
    // The frame the shut window keeps is counted for its session.
    try std.testing.expectEqual(held.wire.link.output.pending.frame.bytes().len, rig.session.transport_held_bytes);
    try std.testing.expect(rig.runtime.held_wires.contains(held.wire));
    try std.testing.expectEqual(@as(i32, 0), testing_hooks.parkBoundMs(&rig.runtime, park_ms, null));
    _ = try rig.step();
    try std.testing.expect(held.wire.link.output == .pending);
    try std.testing.expect(!held.wire.link.read_deferred);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.inbound.len);
}

test "a session pressured again before its relief's flush runs latches again, and the next relief moves the read" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const held = try rig.holdBehindReservation();
    const peer = rig.session.served.port.peer;
    peer.cancelPendingReservation(held.reservation);
    try std.testing.expect(!peer.relief_latched);

    // A local charge takes the session back to its waterline before the
    // relief's flush runs. That flush's write finds the wire pressured, so
    // it latches the session instead of listing the wire.
    var again: ?PendingReservation = try peer.reservePendingCharged(pressure_rig.waterline - rig.queued(), .producer);
    defer if (again) |reservation| peer.cancelPendingReservation(reservation);
    _ = try rig.step();
    try std.testing.expect(rig.session.outboundPressured());
    try std.testing.expect(peer.relief_latched);
    try std.testing.expect(!rig.runtime.held_wires.contains(held.wire));

    // The second relief is no write either, and its flush lists the wire.
    peer.cancelPendingReservation(again.?);
    again = null;
    _ = try rig.step();
    try std.testing.expect(rig.runtime.held_wires.contains(held.wire));
    _ = try rig.step();
    try std.testing.expect(!held.wire.link.read_deferred);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.inbound.len);
}

test "a writer that drains a latched session returns its seat and lists the wire, and the next step reads it" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const held = &rig.runtime.held_wires;
    const node = &rig.runtime.core.node;
    const seats = node.actions.relief_reservations;
    const wire = try rig.holdBehindRefusedWrite();
    const peer = rig.session.served.port.peer;
    try std.testing.expect(peer.relief_latched and !held.contains(wire));
    try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);

    // The writable event sends the queue. Its drain ends the latch, and the
    // write lists the wire.
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(!peer.relief_latched);
    try std.testing.expectEqual(seats, node.actions.relief_reservations);
    try std.testing.expect(held.contains(wire) and wire.link.read_deferred);
    _ = try rig.stepQuiet();
    try std.testing.expect(!wire.link.read_deferred and !held.contains(wire));
}

test "attending a pressured session with parked input latches it and leaves its wire off the list" {
    const rig = try Rig.createWith(std.testing.allocator, 20, false, pressure_rig.waterline);
    defer rig.destroy();
    const held = &rig.runtime.held_wires;
    const node = &rig.runtime.core.node;
    const seats = node.actions.relief_reservations;
    try rig.parkAndPressure(20);
    const wire = rig.wire();
    const peer = rig.session.served.port.peer;
    try std.testing.expect(!peer.relief_latched);

    try rig.runtime.attendSession(rig.session);
    try std.testing.expect(peer.relief_latched and wire.link.parked.items.len != 0);
    try std.testing.expect(!held.contains(wire));
    try std.testing.expectEqual(seats + 1, node.actions.relief_reservations);
}

test "a read held behind a staging carrier parks until the transfer releases its charge" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const wire = rig.wire();
    const peer = rig.session.served.port.peer;
    rig.resident.write_open = false;
    rig.offerNext();
    _ = try rig.step();
    // A carrier the Node is still staging holds its whole charge, and the
    // read behind it waits for the pressure.
    const staging = try peer.reserveInlinePassableStaging(pressure_rig.waterline - rig.queued(), .producer);
    rig.offerNext();
    _ = try rig.step();
    try std.testing.expect(wire.link.read_deferred and rig.session.outboundPressured());
    // Nothing the sweep could do would move the read, so a wait parks.
    try std.testing.expect(!testing_hooks.sweepWorkRemains(&rig.runtime, null));
    try std.testing.expectEqual(park_ms, testing_hooks.parkBoundMs(&rig.runtime, park_ms, null));
    _ = try rig.stepQuiet();
    try std.testing.expect(wire.link.read_deferred);

    // The transfer charges the carrier what it measures, far less than the
    // staging held, and the released rest lists the wire.
    const positions = [_]u64{1};
    const pending = try peer.transferInlinePassableStaging(staging, .{ .message = .{ .gc_answer = .{ .positions = &positions } } }, .producer);
    defer peer.cancelPendingReservation(pending);
    try std.testing.expect(!rig.session.outboundPressured());
    _ = try rig.step();
    try std.testing.expect(rig.runtime.held_wires.contains(wire));
    _ = try rig.step();
    try std.testing.expect(!wire.link.read_deferred);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.inbound.len);
}

test "an unattended wire that owes its stream's end is listed at the open's commit and reads the end" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 2, .opens_on_read = true, .unattended_on_open = true });
    defer rig.destroy();
    const held = &rig.runtime.held_wires;
    // The hello, every fetch and the partner's departure arrive as one
    // record. The read stops at the open, which is still pending.
    rig.resident.read_result = 0;
    rig.resident.signal_closed = true;
    rig.resident.offer(&rig.burst);
    _ = try rig.resident.wake.nudge();
    _ = try rig.runtime.stepAny(0);
    var wires = rig.runtime.wires.valueIterator();
    const wire = wires.next().?.*;
    try std.testing.expect(wire.link.read_deferred and wire.link.resident_closed);

    // The commit hands the session to an observer that holds its inbound, so
    // the wire owes only the read of its end.
    for (0..max_rounds) |_| {
        if (rig.observed.session != null) break;
        _ = try rig.runtime.stepAny(0);
    } else return error.NeverOpened;
    try std.testing.expect(!wire.closed and !wire.attended);
    try std.testing.expect(held.contains(wire));
    try std.testing.expect(testing_hooks.sweepWorkRemains(&rig.runtime, null));
    _ = try rig.runtime.stepAny(0);
    try std.testing.expect(wire.closed and !held.contains(wire));
}

test "a listener's arrival whose opening read left a fetch in the tail is listed when its open commits" {
    const allocator = std.testing.allocator;
    var provider: Provider = undefined;
    try provider.create(true);
    defer provider.destroy();
    var written: std.ArrayList(u8) = .empty;
    defer written.deinit(allocator);
    provider.resident.written = &written;
    try provider.runtime.publish("treasure", Treasure, .{});

    // The arrival writes the runtime's hello and reads nothing yet.
    provider.resident.announceAccept();
    _ = try provider.runtime.stepAny(0);
    try std.testing.expect(written.items.len != 0);
    const profile: model.transport.Metadata = .{
        .symbol = Accepting.transport,
        .designator_scheme = .address,
        .wire_framing = .byte_stream,
        .max_packet_bytes = residents.frame_cap + 2048,
    };
    var partner = try RawPartner.init(allocator, provider.threaded.io(), null, .dialer, Accepting.transport, profile, "resident.test:1");
    defer partner.deinit();
    var burst: std.ArrayList(u8) = .empty;
    defer burst.deinit(allocator);
    try partner.takeWire(&burst);
    try partner.inbox.appendSlice(allocator, written.items);
    try partner.feedInbox();
    try std.testing.expect(partner.session.sessionOpen());
    _ = try partner.host.fetch(partner.session, "treasure");
    try partner.takeWire(&burst);

    // The partner's hello and its fetch arrive as one read, which stops at
    // the open.
    provider.resident.read_once = burst.items;
    provider.resident.held_record = .{ .subject = Accepting.conn_id, .events = net.multiplexed_resident.ev_readable };
    _ = try provider.resident.wake.nudge();
    var wires = provider.runtime.wires.valueIterator();
    const wire = wires.next().?.*;
    const held = &provider.runtime.held_wires;
    for (0..max_rounds) |_| {
        if (provider.arrivals.opened_sessions != 0) break;
        _ = try provider.runtime.stepAny(0);
        try std.testing.expect(provider.arrivals.opened_sessions != 0 or !held.contains(wire));
    } else return error.NeverOpened;
    try std.testing.expect(wire.session.inboundResumable());
    try std.testing.expect(held.contains(wire));

    _ = try provider.runtime.stepAny(0);
    try std.testing.expect(!wire.session.inboundResumable());
    try std.testing.expect(!held.contains(wire));
}

test "a wire that closes while listed leaves the list" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const wire = try rig.holdBehindRefusedWrite();
    // The writable event sends the refused write and leaves the deferred
    // read, so the sweep visits the wire and offers its queue to a window
    // that fails. The wire reads on to its partner's stream end.
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.read_deferred and wire.link.output == .idle);
    while (!rig.session.outboundPressured()) _ = try rig.runtime.core.fetch(rig.session, "treasure");
    rig.resident.write_fails = true;
    try std.testing.expect(rig.runtime.held_wires.contains(wire));
    _ = try rig.stepQuiet();
    try std.testing.expect(wire.link.output.failed() and !wire.closed);
    rig.endStream();
    var rounds: usize = 0;
    while (!wire.closed and rounds < max_rounds) : (rounds += 1) _ = try rig.step();
    try std.testing.expect(wire.closed);
    try std.testing.expect(!rig.runtime.held_wires.contains(wire));
}

/// A visitor that, on its first visit, unlists one wire as `dropWire` does
/// before freeing it, lists a wire that was not listed, and keeps every wire
/// but `closed`.
const Scripted = struct {
    list: *HeldWires,
    drop: *Wire,
    late: *Wire,
    closed: *const Wire,
    visited: *std.ArrayList(*const Wire),

    pub fn visit(self: Scripted, wire: *Wire) !bool {
        if (self.visited.items.len == 0) {
            self.list.remove(self.drop);
            // The dropped wire is freed: nothing may read its links again.
            self.drop.held_prev = undefined;
            self.drop.held_next = undefined;
            self.list.add(self.late);
        }
        try self.visited.append(std.testing.allocator, wire);
        return true;
    }

    pub fn keeps(self: Scripted, wire: *const Wire) !bool {
        return wire != self.closed;
    }
};

fn bareWire(conn: usize) Wire {
    return .{ .link = .{ .index = 0, .conn = conn }, .session = undefined };
}

test "the walk skips a wire a visit frees, keeps a wire a visit lists for the next walk, and unlists a wire it closed" {
    var wires = [_]Wire{ bareWire(0), bareWire(1), bareWire(2), bareWire(3), bareWire(4) };
    const first, const drop, const closed, const last, const late = .{ &wires[0], &wires[1], &wires[2], &wires[3], &wires[4] };
    var list: HeldWires = .{};
    // Newest first: the walk meets first, drop, closed, last.
    list.add(last);
    list.add(closed);
    list.add(drop);
    list.add(first);
    var visited: std.ArrayList(*const Wire) = .empty;
    defer visited.deinit(std.testing.allocator);
    const scripted: Scripted = .{ .list = &list, .drop = drop, .late = late, .closed = closed, .visited = &visited };

    try std.testing.expect(try list.walk(scripted));
    try std.testing.expectEqualSlices(*const Wire, &.{ first, closed, last }, visited.items);
    try std.testing.expect(list.contains(late) and list.contains(first) and list.contains(last));
    try std.testing.expect(!list.contains(closed));
    try std.testing.expectEqual(@as(usize, 3), listedCount(&list));

    // The next walk visits the wire the first one listed.
    visited.clearRetainingCapacity();
    _ = try list.walk(Recorder{ .visited = &visited });
    try std.testing.expectEqualSlices(*const Wire, &.{ late, first, last }, visited.items);
}

/// A visitor that records each visit and keeps every wire.
const Recorder = struct {
    visited: *std.ArrayList(*const Wire),

    pub fn visit(self: Recorder, wire: *Wire) !bool {
        try self.visited.append(std.testing.allocator, wire);
        return false;
    }

    pub fn keeps(_: Recorder, _: *const Wire) !bool {
        return true;
    }
};

/// A visitor that records each visit and, when it visits `at`, unlinks each
/// wire in `frees` as `dropWire` does. With `poison`, it then overwrites each
/// unlinked wire as a free would, so a later read of its links is caught.
const Freeing = struct {
    list: *HeldWires,
    at: *const Wire,
    frees: []const *Wire,
    poison: bool,
    visited: *std.ArrayList(*const Wire),

    pub fn visit(self: Freeing, wire: *Wire) !bool {
        try self.visited.append(std.testing.allocator, wire);
        if (wire != self.at) return true;
        for (self.frees) |freed| {
            self.list.remove(freed);
            if (self.poison) freed.* = undefined;
        }
        return true;
    }

    pub fn keeps(_: Freeing, _: *const Wire) !bool {
        return true;
    }
};

/// Walk the list `a, b, c, d` with a visit at `b` that unlinks `frees`, and
/// expect the visits in `order` and `listed` wires left on the list.
fn expectWalkPast(frees: []const usize, poison: bool, order: []const usize, listed: usize) !void {
    var wires = [_]Wire{ bareWire(0), bareWire(1), bareWire(2), bareWire(3) };
    var list: HeldWires = .{};
    var i: usize = wires.len;
    while (i > 0) {
        i -= 1;
        list.add(&wires[i]);
    }
    var freed: [2]*Wire = undefined;
    for (frees, 0..) |index, slot| freed[slot] = &wires[index];
    var visited: std.ArrayList(*const Wire) = .empty;
    defer visited.deinit(std.testing.allocator);
    const freeing: Freeing = .{ .list = &list, .at = &wires[1], .frees = freed[0..frees.len], .poison = poison, .visited = &visited };

    try std.testing.expect(try list.walk(freeing));
    try std.testing.expectEqual(order.len, visited.items.len);
    for (order, visited.items) |index, wire| try std.testing.expectEqual(@as(*const Wire, &wires[index]), wire);
    try std.testing.expectEqual(listed, listedCount(&list));
}

test "a visit that unlinks its own wire lets the walk go on to the rest" {
    try expectWalkPast(&.{1}, false, &.{ 0, 1, 2, 3 }, 3);
}

test "a visit that frees its own wire lets the walk go on to the rest" {
    try expectWalkPast(&.{1}, true, &.{ 0, 1, 2, 3 }, 3);
}

test "a visit that frees the next wire sends the walk past it" {
    try expectWalkPast(&.{2}, true, &.{ 0, 1, 3 }, 3);
}

test "a visit that frees its own wire and the next sends the walk past both" {
    try expectWalkPast(&.{ 1, 2 }, true, &.{ 0, 1, 3 }, 2);
}

test "a visit that frees a wire the walk already visited leaves the walk whole" {
    try expectWalkPast(&.{0}, true, &.{ 0, 1, 2, 3 }, 3);
}
