//! The runtime lists the wires that may hold input (`HostRuntime.held_wires`),
//! and the sweep and the park bound walk only those. Each way a wire comes to
//! hold input lists it, the sweep that moves the input unlists it, and an
//! idle wire is never listed. The walk itself stays sound when a visit
//! unlists, frees, or lists other wires.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const HeldWires = driver.HostRuntime.HeldWires;
const Wire = driver.HostRuntime.Wire;

const pressure_rig = @import("pressure_rig.zig");
const Rig = pressure_rig.Rig;
const Sibling = @import("sibling.zig").Sibling;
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

test "an idle wire stays off the list while a sibling's held read is the one listed" {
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

    // The rig's read waits behind a refused write at the waterline.
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    const busy = rigWire(rig);
    try std.testing.expect(busy.link.read_deferred);
    for (0..5) |_| {
        _ = try rig.stepQuiet();
        _ = try sibling.step();
        try std.testing.expect(!held.contains(idle));
        try std.testing.expect(held.contains(busy));
        try std.testing.expectEqual(@as(usize, 1), listedCount(held));
    }
}

test "a read that stops at the open lists the wire, and the sweep that finishes it unlists it" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 4, .opens_on_read = true });
    defer rig.destroy();
    // The hello and the front of one frame arrive together. The open pauses
    // the read.
    const cut = rig.hello[0].len + 5;
    rig.burst = .{rig.opening.items[0..cut]};
    rig.resident.offer(&rig.burst);
    _ = try rig.step();
    const session = rig.observed.session orelse return error.NeverOpened;
    const wire = rig.runtime.wires.get(session.peer_handle).?;
    try std.testing.expect(wire.link.read_deferred);
    try std.testing.expect(rig.runtime.held_wires.contains(wire));

    // The sweep finishes the read. The five bytes left in the core's tail
    // are no frame a resume can move, so the wire holds nothing.
    _ = try rig.stepQuiet();
    try std.testing.expect(!wire.link.read_deferred);
    try std.testing.expect(!session.inboundResumable());
    try std.testing.expect(!rig.runtime.held_wires.contains(wire));
}

test "a read held at the waterline lists the wire until the drain lets the read finish" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    const wire = rigWire(rig);
    try std.testing.expect(wire.link.read_deferred);
    try std.testing.expect(rig.runtime.held_wires.contains(wire));

    rig.resident.write_open = true;
    for (0..max_rounds) |_| {
        _ = try rig.step();
        if (!wire.link.read_deferred and rig.resident.inbound.len == 0) break;
    } else return error.NeverDrained;
    _ = try rig.stepQuiet();
    try std.testing.expect(!rig.runtime.held_wires.contains(wire));
}

test "parked input lists an unattended wire until the attended replay moves it all" {
    const rig = try Rig.createWith(std.testing.allocator, 5, false, pressure_rig.waterline);
    defer rig.destroy();
    try rig.park(5);
    const wire = rigWire(rig);
    try std.testing.expect(rig.runtime.held_wires.contains(wire));

    try rig.runtime.attendSession(rig.session);
    for (0..max_rounds) |_| {
        _ = try rig.step();
        if (wire.link.parked.items.len == 0 and !rig.session.inboundResumable() and !wire.link.read_deferred) break;
    } else return error.NeverDrained;
    _ = try rig.stepQuiet();
    try std.testing.expect(!rig.runtime.held_wires.contains(wire));
    try rig.expectAnswersInOrder();
}

test "a wire its own visit closes leaves the list" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    const wire = rigWire(rig);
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
