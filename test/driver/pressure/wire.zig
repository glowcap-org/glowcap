//! A stepped clock drives the real transport through refusal, end of
//! stream and either relief or expiry. The partner checks every answer.
const std = @import("std");
const glowcap = @import("glowcap");
const driver = glowcap.driver;
const Host = driver.core.Host;
const Rig = @import("../host_runtime_step/pressure_rig.zig").Rig;
const equal = std.testing.expectEqual;

pub fn check(flags: u8, steps: []const u8) !void {
    errdefer std.debug.print("wire flags={d} steps={any}\n", .{ flags, steps });
    const message = flags & 1 != 0;
    const relief = flags & 2 != 0;
    const floor = flags & 16 != 0;
    const frame_cap = (@FieldType(Host.Options, "limits"){}).max_frame_bytes;
    const roomy = try Host.memoryLimitsUnder(1 << 30, frame_cap);
    var memory = try glowcap.foundation.pressure.Allocator.init(std.testing.allocator, roomy);
    const rig = try Rig.build(std.testing.allocator, .{
        .fetches = 1 + (flags >> 2) % 4,
        .message = message,
        .memory = &memory,
        .clock_step_ns = std.time.ns_per_us,
    });
    defer rig.destroy();
    const band = roomy.hard - roomy.soft;
    const held = memory.allocated();
    // Isolate transport closure from the longer patience of the Host.
    try rig.runtime.core.setMemoryPatience(4 * driver.transport_close_ms);
    // At the current allocation a read can itself restore room. Only
    // use that edge for immediate relief. Hold longer traces below the
    // cost of the session so each retry really is under pressure.
    const edge = relief and !floor and steps.len == 0;
    try rig.runtime.core.setMemoryLimits(.{ .soft = if (edge) held else 1, .hard = held + band, .limit = held + 2 * band });
    rig.resident.offer(rig.packets.items);
    for (0..3) |_| _ = try rig.step();
    try std.testing.expect(rig.wire().memory_retry_due_ms != null);
    if (!edge) try std.testing.expect(rig.wire().session.room.wait.isDue());
    rig.endStream();
    // Give the wire a turn to observe EOF. Repeated readiness and retry
    // ticks share one close deadline, even when several land together.
    rig.clock.advanceMs(driver.memory_retry_ms);
    _ = try rig.step();
    if (edge and rig.observed.close_events != 0) {
        // A single answer can fit as soon as its input buffer goes.
        try equal(1, rig.observed.close_events);
        try equal(@as(?anyerror, null), rig.observed.close_failure);
        return rig.expectAnswersInOrder();
    }
    try equal(0, rig.observed.close_events);
    const deadline = rig.wire().carrier_close_deadline_ms;
    try std.testing.expect(deadline != null);
    for (steps) |step| {
        rig.clock.advanceMs(step);
        _ = try rig.step();
        try equal(0, rig.observed.close_events);
        try equal(deadline, rig.wire().carrier_close_deadline_ms);
    }
    if (relief) {
        if (floor) {
            try rig.runtime.core.setMemorySessionFloor(1 << 30);
            try std.testing.expect(memory.refusesNew());
        } else try rig.runtime.core.setMemoryLimits(roomy);
        for (0..8) |_| {
            rig.clock.advanceMs(driver.memory_retry_ms);
            _ = try rig.step();
        }
        try rig.expectAnswersInOrder();
        try equal(@as(?anyerror, null), rig.observed.close_failure);
    } else {
        rig.clock.advanceMs(driver.transport_close_ms);
        for (0..4) |_| _ = try rig.step();
        try equal(@as(?anyerror, error.CloseTimedOut), rig.observed.close_failure);
    }
    try equal(1, rig.observed.close_events);
}
