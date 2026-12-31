//! HISTORY.bend and FINAL.bend over a live Host. A row selects the
//! sessions that start waiting, finish at the last offer or join late.
//! The model counts causes in masks, independently of the Host's bitmaps.
//! Transport occupancy stands in for a busy socket. No protocol traffic.
const std = @import("std");
const glowcap = @import("glowcap");
const harness = @import("../core_host/harness.zig");
const fixture = @import("../core_host/memory/fixture.zig");
const Host = glowcap.driver.core.Host;
const Session = glowcap.driver.core.HostSession;
const Wait = Session.Wait;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const retry = glowcap.driver.core.memory_retry_ms;

const Slots = [4]?*Session;
const Mask = u4;
fn bit(i: usize) Mask {
    return @as(Mask, 1) << @intCast(i);
}

// The marked walk must return exactly the waiting sessions in table
// order. This history has neither queued output nor receive buffers.
fn checkWalk(host: *const Host, slots: Slots, waiting: Mask) !void {
    var table = host.sessions.valueIterator();
    var marked = table.marked(host.memory_state.observed());
    for (slots, 0..) |slot, i| {
        if (waiting & bit(i) == 0) continue;
        try equal(slot.?, (marked.next() orelse return error.MissingWaiter).*);
    }
    try expect(marked.next() == null);
    try equal(@popCount(waiting), host.memory_state.observed().count());
}

fn drain(host: *Host) !void {
    for (0..32) |_| if (try host.nextAction() == null) return;
    return error.PressureDrainDidNotFinish;
}

// The first offer rotates in table order, including over gaps left by
// releases. The writer's interval starts only after delivery of the batch.
fn deliver(host: *Host, slots: Slots, writers: Mask, turn: *usize) !void {
    var pending = writers;
    var first = true;
    var at = turn.*;
    for (0..32) |_| {
        const action = try host.nextAction() orelse return equal(0, pending);
        if (action != .flush) continue;
        try expect(pending != 0);
        while (pending & bit(at) == 0) at = (at + 1) % slots.len;
        try equal(slots[at].?.peer_handle, action.flush);
        pending &= ~bit(at);
        at = (at + 1) % slots.len;
        if (first) turn.* = at;
        first = false;
    }
    return error.PressureBatchDidNotFinish;
}

// The active set is every outstanding refusal. A boundary snapshots
// that set, and a restart retires only the surviving snapshot.
fn waits(input: []const u8) !void {
    const causes = [_]Wait.Cause{ .input, .read_buffer, .write_buffer };
    var state = Wait.idle;
    var active: Mask = 0;
    var measured: Mask = 0;
    for (input) |byte| {
        const op = byte % 10;
        const i = op % 3;
        const event: Wait.Event = switch (op) {
            0...2 => .{ .refused = causes[i] },
            3...5 => .{ .ended = causes[i] },
            6 => .frame_read,
            7 => .measured,
            8 => .restarted,
            9 => .stopped,
            else => unreachable,
        };
        switch (event) {
            .refused => active |= bit(i),
            .ended => active &= ~bit(i),
            .frame_read => active &= bit(2),
            .measured => measured = active,
            .restarted => active &= ~measured,
            .stopped => active = 0,
        }
        measured &= active;
        state = state.after(event);
        for (causes, 0..) |cause, n| {
            const mark: Wait.Mark = if (measured & bit(n) != 0) .through else if (active & bit(n) != 0) .since else .none;
            try equal(mark, state.mark(cause));
        }
        try equal(active == 0, state.isIdle());
        try equal(measured != 0, state.isDue());
        try equal(measured & 3 != 0, state.inputDue());
    }
}

pub fn run(_: void, smith: *std.testing.Smith) anyerror!void {
    var storage: [64]u8 = undefined;
    const input = storage[0..smith.slice(&storage)];
    try waits(input);
    if (input.len < 4) return;
    var limit = try glowcap.foundation.pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    try drive(&limit, input);
    try equal(0, limit.allocated());
}

fn drive(limit: *glowcap.foundation.pressure.Allocator, input: []const u8) !void {
    var host = try Host.initLimited(limit, @splat(0x71), @splat(0x72), harness.nextRouteOptions());
    defer host.deinit();
    var slots: Slots = @splat(null);
    slots[0] = try harness.publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7401", &.{});
    for (slots[1..]) |*slot| slot.* = try host.openAcceptedAdvertised("tcp");
    try drain(&host);

    var now: i64 = 0;
    var outstanding: ?usize = null;
    var ended: u64 = 0;
    var turn: usize = 0;
    var rows = std.mem.window(u8, input, 4, 4);
    while (rows.next()) |row| {
        if (row.len < 4) break;
        if (outstanding) |index| {
            if (row[3] & 0x80 != 0) {
                try host.releaseSession(slots[index].?);
                slots[index] = null;
                outstanding = null;
            }
        }
        var live: Mask = 0;
        for (slots, 0..) |slot, i| if (slot) |s| {
            s.transport_input_bytes = 0;
            if (s.sessionClosed()) continue;
            live |= bit(i);
        };
        if (live == 0) break;
        // Each slot can have the same reading. Earlier slots win ties.
        // All four sessions have equal shells and no outstanding calls.
        var leader: usize = @ctz(live);
        for (slots, 0..) |slot, i| if (slot) |s| {
            if (live & bit(i) == 0) continue;
            const weight: u32 = (row[1] >> @intCast(2 * i)) & 3;
            s.transport_input_bytes = weight << 16;
            if (s.transport_input_bytes > slots[leader].?.transport_input_bytes) leader = i;
        };
        const patience: u32 = 1 + @as(u32, (row[3] >> 2) & 15);
        try host.setMemoryPatience(patience);
        try host.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, host.openAcceptedAdvertised("tcp"));
        const reads: Mask = @as(Mask, @truncate(row[0])) & live;
        const writes: Mask = @as(Mask, @truncate(row[0] >> 4)) & live;
        const inputs: Mask = @as(Mask, @truncate(row[2])) & live;
        const waiting = reads | writes | inputs;
        if (waiting == 0) continue;
        for (slots, 0..) |slot, i| if (slot) |s| {
            if (bit(i) & inputs != 0) s.bufferRefused(.input);
            if (bit(i) & reads != 0) s.bufferRefused(.read_buffer);
            if (bit(i) & writes != 0) s.bufferRefused(.write_buffer);
        };
        try equal(@popCount(waiting), host.memoryStanding().sessions_held);
        try equal(patience, host.progressMemory(now));
        const late: Mask = @as(Mask, @truncate(row[2] >> 4)) & live & ~reads;
        for (slots, 0..) |slot, i| if (slot) |s| {
            if (bit(i) & (reads | late) != 0) s.bufferRefused(.read_buffer);
            if (bit(i) & writes != 0) s.bufferRefused(.write_buffer);
        };
        try checkWalk(&host, slots, waiting | late);
        now += patience;
        try equal(1, host.progressMemory(now - 1));
        try equal(0, host.progressMemory(now));
        if (writes != 0) {
            try deliver(&host, slots, writes, &turn);
            try equal(ended, host.memoryStanding().counts.sessions_ended);
            now += row[1];
            try equal(retry, host.progressMemory(now));
        }
        // A transport can make a read buffer before the next action,
        // including when no writer was offered a final flush.
        const made: Mask = if (writes != 0 or row[3] & 2 != 0) @truncate(row[1]) else 0;
        const sent: Mask = @truncate(row[1] >> 4);
        const due = inputs | (reads & ~made) | (writes & ~sent);
        for (slots, 0..) |slot, i| if (slot) |s| {
            if (bit(i) & reads & made != 0) s.bufferMade(.read_buffer);
            if (bit(i) & writes & sent != 0) s.bufferMade(.write_buffer);
        };
        try checkWalk(&host, slots, due | late);
        if (writes != 0) {
            try drain(&host);
            try equal(ended, host.memoryStanding().counts.sessions_ended);
            now += retry;
            try equal(1, host.progressMemory(now - 1));
            try equal(0, host.progressMemory(now));
        }
        const relief = row[3] & 0x40 != 0;
        if (relief) try host.setMemoryLimits(fixture.roomy);
        try drain(&host);
        if (!relief and due != 0 and outstanding == null) {
            outstanding = leader;
            ended += 1;
        }
        try equal(ended, host.memoryStanding().counts.sessions_ended);
        for (slots, 0..) |slot, i| if (slot) |s| {
            try equal(outstanding == i, s.sessionClosed());
            if (!s.sessionClosed()) {
                const mark: Wait.Mark = if (!relief and late & bit(i) != 0) .since else .none;
                try equal(Wait{ .read_buffer = mark }, s.room.wait);
            }
        };
        try host.setMemoryLimits(fixture.roomy);
        _ = host.progressMemory(now);
        try drain(&host);
        try equal(0, host.memoryStanding().sessions_held);
        try checkWalk(&host, slots, 0);
        // Reopening after relief and releasing an unrelated session must
        // leave the original outstanding close alone.
        if (row[3] & 1 != 0) {
            const extra = try host.openAcceptedAdvertised("tcp");
            try host.releaseSession(extra);
            try drain(&host);
            try equal(ended, host.memoryStanding().counts.sessions_ended);
        }
    }
}
