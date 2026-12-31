//! Input refused for memory waits on its own wire. The runtime keeps the one
//! chunk and feeds it again after the retry interval, whether the resident
//! lends its bytes or copies them, whatever the framing, and before the
//! session opens as well as after. Nothing is lost, fed twice or reordered.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;
const Rig = @import("pressure_rig.zig").Rig;
const SteppedClock = @import("../../support/stepped_clock.zig").SteppedClock;
const open_fixture = @import("open_fixture.zig");
const DialingResident = @import("../host_runtime_multiplexed/residents.zig").AcceptOwnershipResident;

const disabled = std.math.maxInt(usize);

const Shape = struct {
    lending: bool,
    message: bool,
    attended: bool,
};

const shapes: [8]Shape = shapes: {
    var all: [8]Shape = undefined;
    for (&all, 0..) |*shape, bits| shape.* = .{ .lending = bits & 1 != 0, .message = bits & 2 != 0, .attended = bits & 4 != 0 };
    break :shapes all;
};

test "a chunk memory refused is fed again once, in order, after the retry interval" {
    const allocator = std.testing.allocator;
    var holds: [shapes.len]usize = @splat(0);
    for (shapes, 0..) |shape, index| for (0..64) |k| {
        errdefer std.debug.print("shape={} k={}\n", .{ shape, k });
        var failing = FailingOnce.init(allocator, disabled);
        failing.lasting = true;
        const rig = try Rig.build(allocator, .{
            .fetches = 2,
            .lending = shape.lending,
            .message = shape.message,
            .attended = shape.attended,
            .runtime_allocator = failing.allocator(),
            .clock_step_ns = std.time.ns_per_us,
        });
        defer rig.destroy();
        const wire = rig.wire();
        rig.resident.offer(rig.packets.items);
        failing.fail_index = failing.alloc_index + k;
        for (0..3) |_| _ = try rig.step();
        const reached = failing.induced;
        const due = wire.memory_retry_due_ms;
        if (due != null) {
            holds[index] += 1;
            try std.testing.expect(!wire.closed);
            // The wait ends at the retry, and a sweep before it moves nothing.
            const wait = rig.runtime.stepWaitMs();
            try std.testing.expect(wait > 0 and wait <= driver.memory_retry_ms);
            _ = try rig.stepQuiet();
            try std.testing.expectEqual(due, wire.memory_retry_due_ms);
            // A shortage that lasts asks once per interval and keeps the wire.
            rig.clock.advanceMs(driver.memory_retry_ms);
            _ = try rig.stepQuiet();
            try std.testing.expect(!wire.closed);
        }
        failing.fail_index = disabled;
        for (0..8) |_| {
            rig.clock.advanceMs(driver.memory_retry_ms);
            _ = try rig.step();
        }
        if (!shape.attended) try rig.runtime.attendSession(rig.session);
        for (0..8) |_| _ = try rig.step();
        if (due != null) {
            try rig.expectAnswersInOrder();
            try std.testing.expectEqual(@as(usize, 0), wire.link.parked.capacity);
        }
        if (!reached) break;
    };
    for (holds) |count| try std.testing.expect(count != 0);
}

test "memory pressure offers a retained call before closing ahead of its wire retry" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    var limits = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(allocator, limits);
    const rig = try Rig.build(allocator, .{ .fetches = 1, .memory = &memory, .clock_step_ns = 0 });
    defer rig.destroy();
    const core = rig.runtime.core;
    // Delay an actual queued FLUSH until the last offer. The retained
    // call fits its floor only after the resident takes this frame.
    _ = try core.fetch(rig.session, "treasure");
    const flush = (try core.takeAction()) orelse return error.MissingWriterFlush;
    try std.testing.expect(flush == .flush);
    rig.resident.write_open = false;
    const patience = driver.memory_retry_ms / 2;
    try core.setMemoryPatience(patience);
    limits.soft = 1;
    try core.setMemoryLimits(limits);
    rig.resident.offer(rig.packets.items);
    for (0..3) |_| _ = try rig.step();
    try std.testing.expect(rig.wire().memory_retry_due_ms != null);
    try std.testing.expectEqual(1, core.memoryStanding().sessions_held);

    const served = &rig.session.served;
    const used = served.port.heldBytes() + served.port.peer.heldBytes();
    try std.testing.expect(rig.session.transport_held_bytes > 0);
    try core.setMemorySessionFloor(@intCast(used));
    rig.resident.write_open = true;
    try core.reserveActions(1);
    core.actions.pushReserved(flush);
    rig.clock.advanceMs(patience);
    for (0..4) |_| _ = try rig.stepQuiet();
    try std.testing.expectEqual(0, core.memoryStanding().counts.sessions_ended);
    try rig.expectAnswersInOrder();
}

test "readiness cannot postpone a refused loan's memory retry" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
    const rig = try Rig.build(allocator, .{
        .fetches = 1,
        .lending = true,
        .memory = &memory,
        .clock_step_ns = 0,
    });
    defer rig.destroy();
    const wire = rig.wire();

    // With no room to copy the refused loan, it stays in the resident.
    const held = memory.allocated();
    try memory.setLimits(.{ .soft = held - 1, .hard = held, .limit = held });
    rig.resident.offer(rig.packets.items);
    for (0..3) |_| _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.resident.inbound.len);
    try std.testing.expectEqual(@as(usize, 0), wire.link.parked.items.len);
    const due = wire.memory_retry_due_ms orelse return error.MissingMemoryRetry;

    // The resident can report that same chunk again, such as on a send
    // completion. It still owns the loan and can wait until its retry.
    rig.clock.advanceMs(1);
    rig.resident.read_armed = true;
    _ = try rig.step();
    try std.testing.expectEqual(@as(?i64, due), wire.memory_retry_due_ms);
    try std.testing.expectEqual(@as(usize, 1), rig.resident.inbound.len);

    try rig.runtime.core.setMemoryLimits(roomy);
    rig.clock.advanceMs(driver.memory_retry_ms - 1);
    for (0..4) |_| _ = try rig.stepQuiet();
    try rig.expectAnswersInOrder();
}

test "part of a handshake frame memory refused opens the session once memory is back" {
    const allocator = std.testing.allocator;
    var held: usize = 0;
    for ([_]bool{ false, true }) |lending| for (0..256) |k| {
        errdefer std.debug.print("lending={} k={}\n", .{ lending, k });
        var failing = FailingOnce.init(allocator, disabled);
        const rig = try Rig.build(allocator, .{
            .fetches = 0,
            .opens_on_read = true,
            .lending = lending,
            .runtime_allocator = failing.allocator(),
            .clock_step_ns = std.time.ns_per_us,
        });
        defer rig.destroy();
        // The core allocates to keep the front of a cut frame.
        const hello = rig.burst[0];
        rig.resident.offer(&.{ hello[0 .. hello.len / 2], hello[hello.len / 2 ..] });
        failing.fail_index = failing.alloc_index + k;
        for (0..3) |_| _ = try rig.step();
        const reached = failing.induced;
        const waits = driver.HostRuntime.testing.held_input.nearestMemoryRetry(&rig.runtime) != null;
        failing.fail_index = disabled;
        for (0..4) |_| {
            rig.clock.advanceMs(driver.memory_retry_ms);
            _ = try rig.stepQuiet();
        }
        if (waits) {
            held += 1;
            try std.testing.expect(rig.observed.did_open);
            try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
        }
        if (!reached) break;
    };
    try std.testing.expect(held != 0);
}

test "a runtime under a memory limit holds calls on their wire at the soft limit and answers them once there is room" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    for ([_]bool{ false, true }) |message| {
        const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
        var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
        // Everything counted is given back when the runtime is gone.
        defer std.testing.expectEqual(@as(u64, 0), memory.allocated()) catch @panic("the runtime's Host kept counted bytes");
        const rig = try Rig.build(allocator, .{
            .fetches = 3,
            .message = message,
            .memory = &memory,
            // The runtime takes its own wires and buffers from the limit
            // too, so the allocator it is handed gives nothing.
            .runtime_allocator = std.testing.failing_allocator,
            .clock_step_ns = std.time.ns_per_us,
        });
        defer rig.destroy();
        const wire = rig.wire();
        try std.testing.expect(memory.allocated() != 0);

        // The Host is at its soft limit, so each call waits on its wire.
        const band = roomy.hard - roomy.soft;
        const held = memory.allocated();
        const session_held = Host.sessionHeldBytes(rig.session);
        try rig.runtime.core.setMemoryLimits(.{ .soft = 1, .hard = held + band, .limit = held + 2 * band });
        rig.resident.offer(rig.packets.items);
        for (0..3) |_| _ = try rig.step();
        try std.testing.expect(wire.memory_retry_due_ms != null);
        try std.testing.expect(!wire.closed);
        // The wire keeps the bytes it holds and gives back the rest of the
        // buffer they were read into. The session is counted with them.
        try std.testing.expect(wire.link.parked.capacity != 0);
        try std.testing.expect(wire.link.parked.capacity <= 2 * wire.link.parked.items.len);
        const holding = memory.allocated();
        try std.testing.expect(holding < held);
        try std.testing.expectEqual(session_held + wire.link.parked.capacity, Host.sessionHeldBytes(rig.session));
        try std.testing.expectEqual(@as(usize, 0), rig.resident.written.items.len);
        // A limit that stays asks once per interval and keeps the wire.
        rig.clock.advanceMs(driver.memory_retry_ms);
        _ = try rig.stepQuiet();
        try std.testing.expect(!wire.closed);
        try std.testing.expectEqual(holding, memory.allocated());

        try rig.runtime.core.setMemoryLimits(roomy);
        for (0..8) |_| {
            rig.clock.advanceMs(driver.memory_retry_ms);
            _ = try rig.step();
        }
        try rig.expectAnswersInOrder();
    }
}

test "input a wire holds for memory leaves the buffer its transport lent" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
    defer std.testing.expectEqual(@as(u64, 0), memory.allocated()) catch @panic("the runtime kept counted bytes");
    const rig = try Rig.build(allocator, .{ .fetches = 3, .lending = true, .memory = &memory, .clock_step_ns = std.time.ns_per_us });
    defer rig.destroy();
    const wire = rig.wire();

    const band = roomy.hard - roomy.soft;
    const held = memory.allocated();
    const session_held = Host.sessionHeldBytes(rig.session);
    try rig.runtime.core.setMemoryLimits(.{ .soft = held, .hard = held + band, .limit = held + 2 * band });
    rig.resident.offer(rig.packets.items);
    const lent = rig.resident.inbound.len;
    try std.testing.expect(lent != 0);
    for (0..3) |_| _ = try rig.step();
    // The first chunk waits in the wire, and the transport has its buffer
    // back for the wires that can still read.
    try std.testing.expect(wire.memory_retry_due_ms != null);
    try std.testing.expect(wire.link.parked.items.len != 0);
    try std.testing.expectEqual(lent - 1, rig.resident.inbound.len);
    // Every byte the wait added to the Host's count is counted for the
    // session that waits, so a Host that must end one finds it.
    try std.testing.expect(memory.allocated() > held);
    try std.testing.expectEqual(memory.allocated() - held, Host.sessionHeldBytes(rig.session) - session_held);

    try rig.runtime.core.setMemoryLimits(roomy);
    for (0..8) |_| {
        rig.clock.advanceMs(driver.memory_retry_ms);
        _ = try rig.step();
    }
    try rig.expectAnswersInOrder();
    try std.testing.expectEqual(@as(u32, 0), rig.session.transport_input_bytes);
}

test "a wire held at the memory limit closes at the end of stream deadline once its partner has gone" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    for ([_]bool{ false, true }) |message| {
        const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
        var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
        const rig = try Rig.build(allocator, .{
            .fetches = 3,
            .message = message,
            .memory = &memory,
            .clock_step_ns = std.time.ns_per_us,
        });
        defer rig.destroy();
        const band = roomy.hard - roomy.soft;
        const held = memory.allocated();
        // The Host waits on refused input longer than on an ended stream.
        try rig.runtime.core.setMemoryPatience(4 * driver.transport_close_ms);
        try rig.runtime.core.setMemoryLimits(.{ .soft = 1, .hard = held + band, .limit = held + 2 * band });
        rig.resident.offer(rig.packets.items);
        for (0..3) |_| _ = try rig.step();
        try std.testing.expect(rig.wire().memory_retry_due_ms != null);
        try std.testing.expect(rig.wire().session.room.wait.isDue());
        // The partner leaves, and the limit stays.
        rig.endStream();
        for (0..4) |_| {
            rig.clock.advanceMs(driver.memory_retry_ms);
            _ = try rig.step();
        }
        // Its last input is still tried, as long as any ended stream waits.
        try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
        rig.clock.advanceMs(driver.transport_close_ms);
        for (0..4) |_| _ = try rig.step();
        try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
        try std.testing.expectEqual(@as(?anyerror, error.CloseTimedOut), rig.observed.close_failure);
    }
}

test "a wire held at the memory limit when its partner goes closes clean once there is room" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
    const rig = try Rig.build(allocator, .{ .fetches = 3, .memory = &memory, .clock_step_ns = std.time.ns_per_us });
    defer rig.destroy();
    const band = roomy.hard - roomy.soft;
    const held = memory.allocated();
    try rig.runtime.core.setMemoryLimits(.{ .soft = held, .hard = held + band, .limit = held + 2 * band });
    rig.resident.offer(rig.packets.items);
    for (0..3) |_| _ = try rig.step();
    try std.testing.expect(rig.wire().memory_retry_due_ms != null);
    rig.endStream();
    rig.clock.advanceMs(driver.memory_retry_ms);
    _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
    // Room comes back inside the time the close has.
    try rig.runtime.core.setMemoryLimits(roomy);
    for (0..8) |_| {
        rig.clock.advanceMs(driver.memory_retry_ms);
        _ = try rig.step();
    }
    try rig.expectAnswersInOrder();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
}

test "a runtime never reports memory work due that its next step cannot run" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
    const rig = try Rig.build(allocator, .{ .fetches = 3, .memory = &memory, .clock_step_ns = std.time.ns_per_us });
    defer rig.destroy();
    const band = roomy.hard - roomy.soft;
    const held = memory.allocated();
    try rig.runtime.core.setMemoryLimits(.{ .soft = held, .hard = held + band, .limit = held + 2 * band });
    rig.resident.offer(rig.packets.items);
    for (0..3) |_| _ = try rig.step();
    // The Host's offer is due while its drain waits for a retry time.
    rig.runtime.core.memory_state.offer = .due;
    rig.runtime.core.memory_retry_due_ms = rig.runtime.nowMs() + driver.memory_retry_ms;
    const gated = rig.runtime.stepWaitMs();
    try std.testing.expect(gated > 0 and gated <= driver.memory_retry_ms);
    // Terminal cleanup runs no action drain, so the offer is not its work.
    rig.runtime.core.memory_retry_due_ms = null;
    try std.testing.expectEqual(@as(i32, 0), rig.runtime.stepWaitMs());
    rig.runtime.noteTerminalFailure(error.Unexpected);
    try std.testing.expect(rig.runtime.stepWaitMs() != 0);
}

test "a runtime ends the session whose input stays refused for as long as its Host is set to wait" {
    try endsAfterPatience(.nothing_queued);
}

test "a dial that waits for the same memory does not keep the runtime from ending a session" {
    try endsAfterPatience(.dial_queued);
}

test "the runtime gives the final writer a full interval after delivering its flush" {
    var memory = glowcap.foundation.pressure.Allocator.counting(std.testing.allocator);
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .memory = &memory, .clock_step_ns = 0 });
    defer rig.destroy();
    try prepareMemoryWriter(rig);
    try expireMemoryWriter(rig, &memory);

    const resident = &rig.runtime.residents.items[rig.wire().link.index].resident;
    const original = resident.vtable;
    var table = original.*;
    table.flush_writes = SlowWriter.flush;
    resident.vtable = &table;
    defer resident.vtable = original;
    SlowWriter.clock = &rig.clock;
    defer SlowWriter.clock = null;

    const attempts = rig.resident.write_attempts;
    _ = try rig.stepQuiet();
    try std.testing.expect(SlowWriter.clock == null);
    try std.testing.expect(rig.resident.write_attempts > attempts);
    try std.testing.expectEqual(@as(u64, 0), rig.runtime.core.memoryStanding().counts.sessions_ended);

    rig.clock.advanceMs(driver.memory_retry_ms - 1);
    _ = try rig.stepQuiet();
    try std.testing.expectEqual(@as(u64, 0), rig.runtime.core.memoryStanding().counts.sessions_ended);
    rig.clock.advanceMs(1);
    _ = try rig.stepQuiet();
    try std.testing.expectEqual(@as(u64, 1), rig.runtime.core.memoryStanding().counts.sessions_ended);
}

test "dials waiting for memory cannot delay the final writer flush by a retry per dial" {
    var memory = glowcap.foundation.pressure.Allocator.counting(std.testing.allocator);
    var dialing = try DialingResident.init();
    defer dialing.deinit();
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .memory = &memory, .clock_step_ns = 0 });
    defer rig.destroy();
    _ = try rig.runtime.addResident(
        .{ .symbol = open_fixture.transport, .designator_scheme = .address },
        dialing.multiplexedResident(),
    );
    try prepareMemoryWriter(rig);
    for ([_][]const u8{ "remote.test:1", "remote.test:2", "remote.test:3" }) |designator| {
        var locator = open_fixture.Fixture.locator();
        locator.designator = designator;
        _ = try rig.runtime.core.enlivenSelectOrDial(.{ .peer = locator, .swissnum = "widget" });
    }
    try std.testing.expectEqual(@as(usize, 3), rig.runtime.core.node.pendingDialCount());
    try std.testing.expect((try rig.runtime.core.peekAction()).? == .dial);
    try expireMemoryWriter(rig, &memory);

    const attempts = rig.resident.write_attempts;
    _ = try rig.stepQuiet();
    try std.testing.expect(rig.resident.write_attempts > attempts);
    try std.testing.expectEqual(@as(usize, 3), rig.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(u64, 0), rig.runtime.core.memoryStanding().counts.sessions_ended);
}

const SlowWriter = struct {
    var clock: ?*const SteppedClock = null;

    fn flush(_: *anyopaque, _: usize) void {
        const active = clock orelse return;
        clock = null;
        active.advanceMs(driver.memory_retry_ms + 1);
    }
};

fn prepareMemoryWriter(rig: *Rig) !void {
    const core = rig.runtime.core;
    _ = try core.fetch(rig.session, "treasure");
    // Remove the original cue while leaving its frame queued. The resident
    // only sees a write once the Host delivers the memory retry's FLUSH.
    const action = (try core.takeAction()) orelse return error.MissingWriterFlush;
    try std.testing.expect(action == .flush);
    try std.testing.expectEqual(rig.session.peer_handle, action.flush);
    try std.testing.expect(rig.queued() != 0);
    rig.resident.write_open = false;
}

fn expireMemoryWriter(rig: *Rig, memory: *glowcap.foundation.pressure.Allocator) !void {
    const patience_ms = 100;
    const core = rig.runtime.core;
    try core.setMemoryPatience(patience_ms);
    try memory.setLimits(.{ .soft = 1, .hard = 1 << 29, .limit = 1 << 30 });
    // Script the sealed writer's allocation refusal while using the rig's
    // plain resident to observe its retry reaching the actual write path.
    rig.session.bufferRefused(.write_buffer);
    try std.testing.expectEqual(patience_ms, core.progressMemory(rig.clock.peekMs()));
    rig.clock.advanceMs(patience_ms);
}

fn endsAfterPatience(queue: enum { nothing_queued, dial_queued }) !void {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
    var dialing = try DialingResident.init();
    defer dialing.deinit();
    const rig = try Rig.build(allocator, .{
        .fetches = 3,
        .memory = &memory,
        .clock_step_ns = std.time.ns_per_us,
    });
    defer rig.destroy();
    _ = try rig.runtime.addResident(
        .{ .symbol = open_fixture.transport, .designator_scheme = .address },
        dialing.multiplexedResident(),
    );
    const band = roomy.hard - roomy.soft;
    const held = memory.allocated();
    const patience_ms = 4 * driver.memory_retry_ms;
    try rig.runtime.core.setMemoryPatience(patience_ms);
    try rig.runtime.core.setMemoryLimits(.{ .soft = 1, .hard = held + band, .limit = held + 2 * band });
    rig.resident.offer(rig.packets.items);
    for (0..3) |_| _ = try rig.step();
    try std.testing.expect(rig.wire().session.room.wait.isDue());
    // A dial opens a session, which a Host that refuses new work refuses,
    // so the runtime offers it again for as long as the limit stays.
    if (queue == .dial_queued) {
        const refused = rig.runtime.core.memoryStanding().counts.sessions_refused;
        _ = try rig.runtime.core.enlivenSelectOrDial(.{ .peer = open_fixture.Fixture.locator(), .swissnum = "widget" });
        _ = try rig.step();
        try std.testing.expect(rig.runtime.core.memoryStanding().counts.sessions_refused > refused);
    }

    // The limit stays. Until the wait has passed the runtime keeps the wire.
    for (0..3) |_| {
        rig.clock.advanceMs(driver.memory_retry_ms);
        _ = try rig.step();
    }
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
    // Once it has, the runtime's own steps end the session with its cause.
    for (0..4) |_| {
        rig.clock.advanceMs(driver.memory_retry_ms);
        _ = try rig.step();
    }
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), rig.observed.close_failure);
}

test "a runtime forgets a refusal no session waits on, so the next step takes new work" {
    const allocator = std.testing.allocator;
    const Host = driver.core.Host;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(allocator, roomy);
    const rig = try Rig.build(allocator, .{
        .fetches = 1,
        .memory = &memory,
        .runtime_allocator = std.testing.failing_allocator,
        .clock_step_ns = std.time.ns_per_us,
    });
    defer rig.destroy();
    // One request larger than the limit is refused, and its caller has gone.
    try std.testing.expectError(error.OutOfMemory, memory.allocator().alloc(u8, 2 << 30));
    try std.testing.expect(rig.runtime.core.memoryStanding().refusing);
    rig.runtime.core.memory_state.recovery = .unrelieved;
    try std.testing.expectEqual(-1, rig.runtime.core.progressMemory(rig.clock.peekMs()));
    try std.testing.expect(rig.runtime.core.memory_state.recovery == .clear_since);
    try std.testing.expectError(error.OutOfMemory, memory.allocator().alloc(u8, 2 << 30));
    _ = try rig.stepQuiet();
    try std.testing.expect(!rig.runtime.core.memoryStanding().refusing);
}
