//! The runtime lists the wires whose held input the sweep can move now
//! (`HostRuntime.held_wires`), and the sweep and the park bound walk only
//! those. A wire that holds input it cannot move stays off the list, and the
//! event that makes it movable lists it: the open's commit, the attend, the
//! write that drains the waterline, and the read. The walk itself stays sound
//! when a visit unlists, frees, or lists other wires.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const HeldWires = driver.HostRuntime.HeldWires;
const Wire = driver.HostRuntime.Wire;

const pressure_rig = @import("pressure_rig.zig");
const Rig = pressure_rig.Rig;
const Sibling = @import("sibling.zig").Sibling;
const RedeemRig = @import("redeem_rig.zig").Rig;
const max_rounds = pressure_rig.max_rounds;

fn listedCount(list: *const HeldWires) usize {
    var count: usize = 0;
    var cursor = list.first;
    while (cursor) |wire| : (cursor = wire.held_next) count += 1;
    return count;
}

fn rigWire(rig: *Rig) *Wire {
    return rig.runtime.wires.get(rig.session.peer_handle).?;
}

/// Fill the rig's waterline behind a closed window and offer one more fetch,
/// which the read holds while the refused write's event is owed.
fn holdBehindRefusedWrite(rig: *Rig) !*Wire {
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    const wire = rigWire(rig);
    try std.testing.expect(wire.link.read_deferred and wire.link.pending != null);
    try std.testing.expect(rig.session.outboundPressured());
    return wire;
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

    const busy = try holdBehindRefusedWrite(rig);
    for (0..5) |_| {
        _ = try rig.stepQuiet();
        _ = try sibling.step();
        try std.testing.expect(!held.contains(idle));
        try std.testing.expect(!held.contains(busy));
    }
    try std.testing.expect(busy.link.read_deferred);
    try std.testing.expectEqual(@as(usize, 0), listedCount(held));
}

test "the write that drains the waterline lists the held read, and the next step reads it" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const held = &rig.runtime.held_wires;
    const wire = try holdBehindRefusedWrite(rig);
    _ = try rig.stepQuiet();
    try std.testing.expect(!held.contains(wire));

    // The writable event sends the refused write and the queue behind it.
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.pending == null and !rig.session.outboundPressured());
    try std.testing.expect(wire.link.read_deferred and rig.resident.inbound.len != 0);
    try std.testing.expect(held.contains(wire));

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

test "parked input stays off the list until the attend, and the next step moves what the replay left" {
    const fetches = 60;
    const rig = try Rig.createWith(std.testing.allocator, fetches, false, pressure_rig.waterline);
    defer rig.destroy();
    const held = &rig.runtime.held_wires;
    try rig.park(fetches);
    const wire = rigWire(rig);
    _ = try rig.stepQuiet();
    try std.testing.expect(wire.link.parked.items.len != 0);
    try std.testing.expect(!held.contains(wire));

    // The replay feeds the parked input until the waterline, and the core
    // keeps the rest in its tail.
    try rig.runtime.attendSession(rig.session);
    try std.testing.expect(rig.session.outboundPressured() and rig.session.inboundResumable());
    try std.testing.expect(held.contains(wire));
    const tail = rig.session.feed_tail.len;
    _ = try rig.stepQuiet();
    try std.testing.expect(rig.session.feed_tail.len < tail);

    for (0..max_rounds) |_| {
        if (!rig.session.inboundResumable()) break;
        _ = try rig.stepQuiet();
    } else return error.NeverDrained;
    try std.testing.expect(!held.contains(wire));
    try rig.expectAnswersInOrder();
}

test "a read held behind a refused write stays off the list, and the closed edge moves every held request" {
    const fetches = 60;
    const rig = try Rig.create(std.testing.allocator, fetches);
    defer rig.destroy();
    const wire = try holdBehindRefusedWrite(rig);
    _ = try rig.stepQuiet();
    try std.testing.expect(!rig.runtime.held_wires.contains(wire));

    // The window reopens with no writable record, and the partner's clean end
    // arrives as readable and closed. After the edge no writable event is
    // owed, so the read offers the window its queue and reads on.
    rig.resident.write_open = true;
    rig.resident.want_write = false;
    rig.resident.read_result = 0;
    rig.resident.signal_closed = true;
    rig.resident.offer(rig.packets.items[rig.next - 1 ..]);
    rig.next = fetches;
    for (0..max_rounds) |_| {
        _ = try rig.step();
        if (rig.observed.close_events != 0) break;
    } else return error.NeverClosed;
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try std.testing.expectEqual(fetches, rig.observed.close_inbound_answers);
}

test "a wire its own visit closes leaves the list" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const wire = try holdBehindRefusedWrite(rig);
    // The writable event sends the refused write and leaves the deferred
    // read, so the sweep visits the wire and offers its queue to a window
    // that fails.
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.read_deferred and wire.link.pending == null);
    while (!rig.session.outboundPressured()) _ = try rig.runtime.core.fetch(rig.session, "treasure");
    rig.resident.write_fails = true;
    try std.testing.expect(rig.runtime.held_wires.contains(wire));
    _ = try rig.stepQuiet();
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

    pub fn keeps(self: Scripted, wire: *const Wire) bool {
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

    pub fn keeps(_: Recorder, _: *const Wire) bool {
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

    pub fn keeps(_: Freeing, _: *const Wire) bool {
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
