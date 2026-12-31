//! A frame that only releases what the partner exported costs the partner
//! nothing when the session ends, because the end drops the same tables. A
//! close that loses one is clean, and the end of the partner's stream does not
//! wait for one that memory holds back.

const std = @import("std");
const glowcap = @import("glowcap");

const Rig = @import("pressure_rig.zig").Rig;
const harness = @import("../core_host/harness.zig");
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;
const driver = glowcap.driver;

/// The capability the runtime holds on its partner's `widget`.
fn holdWidget(rig: *Rig) !driver.Capability {
    const core = rig.runtime.core;
    const partner = rig.partner;
    _ = try partner.session.served.publish(&partner.host.vat, "widget", harness.Widget, .{});
    var fetched: harness.CapturedRef = .{};
    try core.vowOn(try core.fetch(rig.session, "widget"), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
    try rig.deliver();
    const widget = try core.liftCapability(rig.session, try fetched.require());
    try rig.deliver();
    return widget;
}

test "the end of a stream does not wait for a release that memory holds back" {
    var failing: FailingOnce = .init(std.testing.allocator, std.math.maxInt(usize));
    failing.lasting = true;
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .runtime_allocator = failing.allocator(), .clock_step_ns = 0 });
    defer rig.destroy();
    const core = rig.runtime.core;
    const widget = try holdWidget(rig);

    // The release waits for its session's turn, which cannot encode it.
    const quantum = core.opts.host_work_quantum;
    core.opts.host_work_quantum = 0;
    core.releaseCapabilityTerminal(widget);
    core.opts.host_work_quantum = quantum;
    try std.testing.expect(rig.session.control.flush_pending);
    failing.fail_index = failing.alloc_index;
    _ = try rig.step();
    try std.testing.expect(rig.session.control.flush_pending and core.memory_retry_due_ms != null);

    rig.endStream();
    for (0..4) |_| _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
}

test "a finish whose last frames the window refuses loses a tell and no release" {
    for ([_]bool{ false, true }) |tells| {
        const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .clock_step_ns = 0 });
        defer rig.destroy();
        const core = rig.runtime.core;
        const widget = try holdWidget(rig);
        rig.resident.write_open = false;
        if (tells) try core.tellCapability(rig.session, widget, .{ .verb = "note", .args = &.{} });
        core.releaseCapabilityTerminal(widget);
        try rig.runtime.beginSessionClose(rig.session, .{ .finish = .unbounded });
        for (0..4) |_| _ = try rig.stepQuiet();
        try std.testing.expect(rig.session.flow.ended == .finished and rig.wire().link.output == .discarded);
        try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
        try std.testing.expectEqual(@as(?anyerror, if (tells) error.QueuedOutputDiscarded else null), rig.observed.close_failure);
    }
}
