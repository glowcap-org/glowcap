//! Retained redeem reports at the runtime's wait owners, on both faces: the
//! park inside `waitAnySource`, the tail after a wait that timed out, and the
//! terminal cleanup wait. Time passes through the resident's before-park hook
//! and the carrier close deadline, so no descriptor reports anything.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const HostRuntime = driver.HostRuntime;
const Rig = @import("redeem_rig.zig").Rig;
const fx = @import("open_fixture.zig");

const faces = [_]bool{ false, true };

fn advanceDuringPark(ctx: *anyopaque) void {
    const rig: *Rig = @ptrCast(@alignCast(ctx));
    rig.f.clock.advanceMs(60);
}

test "blocking probe publishes the listener timeout crossed by a dial retry" {
    const Listener = struct {
        failure: ?anyerror = null,

        fn ready(_: *anyopaque, _: u64, _: HostRuntime.TransportListener) void {
            @panic("the expired listener unexpectedly opened");
        }

        fn failed(ctx: *anyopaque, _: u64, failure: driver.OperationFailure) void {
            const listener: *@This() = @ptrCast(@alignCast(ctx));
            listener.failure = failure.chain.cause;
        }
    };
    var rig: Rig = undefined;
    try rig.initRetrying(.{ .blocking = true }, .unbounded, .{ .max_attempts = 2, .retry_interval_ms = 1_000 });
    defer rig.deinit();
    try rig.connect();
    const runtime = &rig.f.runtime;
    const session = runtime.pending_opens.items[0].stage.handshake.session;
    rig.f.resident.connect_succeeds = false;
    try rig.f.enlivenOther();
    try rig.step();
    try std.testing.expectEqual(@as(usize, 2), rig.rows());
    const due = runtime.pending_opens.items[1].stage.retry_wait.due_ms;
    rig.f.clock.advanceMs(due - runtime.nowMs());

    var listener: Listener = .{};
    runtime.opts.listener_setup = .{ .ms = 2 };
    rig.f.resident.fail_listener_finish = true;
    try runtime.startListener(@import("open_fixture.zig").transport, "", .inherit, 1, .{
        .ctx = &listener,
        .ready = Listener.ready,
        .failed = Listener.failed,
    });
    rig.f.resident.dial_start_hook = advanceDuringPark;
    rig.f.resident.dial_start_ctx = &rig;
    rig.f.resident.owes_debt = true;
    rig.f.resident.retry_pays = true;
    runtime.resident_retry_due_ms = due + 2;

    const done = false;
    try std.testing.expectError(driver.Error.WaitTimedOut, runtime.pumpUntilFlag(session, &done, .{ .ms = 5 }));
    try std.testing.expectEqual(@as(?anyerror, error.ListenerSetupTimedOut), listener.failure);
    try std.testing.expectEqual(@as(usize, 0), runtime.pending_listeners.items.len);
    try std.testing.expectEqual(@as(usize, 1), rig.f.resident.retry_calls);
    try std.testing.expectEqual(@as(?i64, null), runtime.resident_retry_due_ms);
}

test "blocking probe counts time spent preparing the resident to wait" {
    var rig: Rig = undefined;
    try rig.initRetrying(.{ .blocking = true, .parking = true }, .unbounded, .{ .max_attempts = 1 });
    defer rig.deinit();
    try rig.connect();
    const runtime = &rig.f.runtime;
    const session = runtime.pending_opens.items[0].stage.handshake.session;
    rig.f.resident.before_wait_hook = advanceDuringPark;
    rig.f.resident.before_wait_ctx = &rig;
    const preparations = rig.f.resident.before_wait_calls;

    const done = false;
    try std.testing.expectError(driver.Error.WaitTimedOut, runtime.pumpUntilFlag(session, &done, .{ .ms = 5 }));
    try std.testing.expect(rig.f.resident.before_wait_calls > preparations);
    try std.testing.expectEqual(@as(usize, 0), rig.f.resident.park_calls);
}

test "blocking probe advances due session finish before returning" {
    const PressureRig = @import("pressure_rig.zig").Rig;
    const rig = try PressureRig.build(std.testing.allocator, .{
        .fetches = 0,
        .blocking = true,
        .clock_step_ns = std.time.ns_per_us,
    });
    defer rig.destroy();
    _ = try rig.runtime.core.fetch(rig.session, "unanswered");
    try rig.runtime.beginSessionClose(rig.session, .{ .finish = .{ .ms = 2 } });
    try std.testing.expectEqual(driver.HostRuntime.CloseOutcome.pending, rig.runtime.sessionCloseOutcome(rig.session));
    rig.clock.advanceMs(3);

    const done = false;
    try std.testing.expectError(driver.Error.ConnectionClosed, rig.runtime.pumpUntilFlag(rig.session, &done, .{ .ms = 0 }));
    try std.testing.expectEqual(driver.HostRuntime.CloseOutcome.timed_out, rig.runtime.sessionCloseOutcome(rig.session));
    try std.testing.expectEqual(driver.core.Host.LifecyclePhase.active, rig.runtime.lifecyclePhase());
}

test "a handshake budget that expires during the park is reported in that wait's own tail" {
    for (faces) |blocking| {
        var rig: Rig = undefined;
        try rig.initOn(blocking, .{ .ms = 20 });
        defer rig.deinit();
        try rig.connect();
        rig.f.resident.before_wait_hook = advanceDuringPark;
        rig.f.resident.before_wait_ctx = &rig;
        const parks = rig.f.resident.before_wait_calls;
        const reads = rig.f.resident.read_calls;
        // One call: the park clamps to the row's deadline and times out, the
        // clock has moved by then, and the tail decides the row and runs the
        // report pass without another step.
        _ = try rig.f.runtime.stepAny(500);
        try std.testing.expect(rig.f.resident.before_wait_calls > parks);
        try std.testing.expectEqual(reads, rig.f.resident.read_calls);
        try std.testing.expectEqual(@as(usize, 0), rig.rows());
        try std.testing.expectEqual(@as(usize, 0), rig.f.runtime.core.node.pendingDialCount());
    }
}

test "a carrier the resident aborts at its deadline completes inside the park and its report runs there" {
    for (faces) |blocking| {
        var rig: Rig = undefined;
        try rig.initAbortable(blocking, .{ .ms = 10_000 });
        defer rig.deinit();
        try rig.readyOpened();
        rig.f.resident.close_pending = true;
        try rig.endOfStream();
        try rig.step();
        rig.becomeDue();
        try rig.step();
        try std.testing.expect(rig.stage() == .opened_report);
        try std.testing.expect(rig.f.runtime.pending_opens.items[0].stage.opened_report.wait == .carrier_closing);
        try std.testing.expectEqual(@as(usize, 0), rig.f.resident.abort_calls);

        // The partner never reads the close. Past the carrier deadline, the
        // park's own prelude aborts it with no descriptor I/O, and the park
        // attempt that follows reports the row.
        rig.f.clock.advanceMs(5_001);
        const reads = rig.f.resident.read_calls;
        _ = try rig.f.runtime.stepAny(20);
        try std.testing.expectEqual(@as(usize, 1), rig.f.resident.abort_calls);
        try std.testing.expectEqual(reads, rig.f.resident.read_calls);
        try std.testing.expectEqual(@as(usize, 0), rig.rows());
        try std.testing.expectEqual(@as(usize, 0), rig.f.runtime.core.node.pendingDialCount());
        try std.testing.expectEqual(@as(usize, 0), rig.f.observed.close_events);
        try std.testing.expectEqual(@as(usize, 0), rig.f.observed.reservations);
    }
}

test "terminal cleanup forces a closing carrier without running its report" {
    for (faces) |blocking| {
        var rig: Rig = undefined;
        try rig.initOn(blocking, .{ .ms = 10_000 });
        defer rig.deinit();
        try rig.readyOpened();
        rig.f.resident.close_pending = true;
        try rig.endOfStream();
        try rig.step();
        rig.becomeDue();
        try rig.step();
        try std.testing.expect(rig.f.runtime.pending_opens.items[0].stage.opened_report.wait == .carrier_closing);

        rig.f.runtime.noteTerminalFailure(error.ProviderContract);
        // The cleanup wait forces the carrier closed instead of parking on a
        // close nothing will complete, and the terminal runtime runs no report.
        try std.testing.expectError(error.LoopTerminal, rig.f.runtime.stepAny(20));
        try std.testing.expectEqual(@as(usize, 1), rig.rows());
        try std.testing.expect(rig.stage() == .opened_report);
        try std.testing.expect(rig.f.runtime.pending_opens.items[0].stage.opened_report.wait == .ready);
        try std.testing.expectEqual(@as(usize, 0), rig.f.sink.takes);
        try std.testing.expectEqual(@as(usize, 1), rig.f.runtime.core.node.pendingDialCount());
        // The row's resources retire once under the runtime's own teardown.
        rig.f.resident.close_pending = false;
        rig.f.runtime.beginClose(.cancel);
        var rounds: usize = 0;
        while (rig.f.runtime.closeOutcome() == .pending and rounds < 64) : (rounds += 1) {
            rig.f.clock.advanceMs(100);
            try std.testing.expectError(error.LoopTerminal, rig.step());
        }
        try std.testing.expectEqual(@as(usize, 0), rig.rows());
        try std.testing.expectEqual(@as(usize, 0), rig.f.runtime.wires.count());
    }
}

test "blocking enliven reports a closed exporter without a wait budget" {
    var rig: Rig = undefined;
    try rig.initAbortable(true, .{ .ms = 10_000 });
    defer rig.deinit();
    try rig.readyOpened();
    rig.f.resident.close_pending = true;
    try rig.endOfStream();
    try rig.step();
    rig.becomeDue();
    try rig.step();
    try std.testing.expect(rig.stage() == .opened_report);
    try std.testing.expect(rig.f.runtime.pending_opens.items[0].stage.opened_report.wait == .carrier_closing);
    rig.f.clock.advanceMs(5_001);
    rig.f.runtime.opts.settle = .{ .ms = 0 };

    try std.testing.expectError(driver.Error.CloseTimedOut, rig.f.runtime.enliven(.{
        .peer = @import("open_fixture.zig").Fixture.locator(),
        .swissnum = "another-publication",
    }));
    try std.testing.expectEqual(@as(usize, 1), rig.f.resident.abort_calls);
    try std.testing.expectEqual(@as(usize, 0), rig.rows());
}

test "blocking enliven counts time spent preparing the resident to wait" {
    var rig: Rig = undefined;
    try rig.initRetrying(.{ .blocking = true, .parking = true }, .unbounded, .{ .max_attempts = 1 });
    defer rig.deinit();
    rig.f.resident.hold_connect = true;
    try rig.f.enliven();
    rig.f.resident.before_wait_hook = advanceDuringPark;
    rig.f.resident.before_wait_ctx = &rig;
    rig.f.runtime.opts.settle = .{ .ms = 5 };

    try std.testing.expectError(driver.Error.WaitTimedOut, rig.f.runtime.enliven(.{
        .peer = @import("open_fixture.zig").Fixture.locator(),
        .swissnum = "another-publication",
    }));
    try std.testing.expectEqual(@as(usize, 0), rig.f.resident.park_calls);
}

/// Moves the clock past a sibling's close grace on the first wait. On the
/// second it records that close's outcome and ends the connect.
const GraceProbe = struct {
    rig: *Rig,
    session: *driver.core.HostSession,
    waits: usize = 0,
    outcome_after_grace: ?HostRuntime.CloseOutcome = null,

    const grace_ms = 100;
    const handshake_ms = 10_000;

    fn beforeWait(ctx: *anyopaque) void {
        const probe: *GraceProbe = @ptrCast(@alignCast(ctx));
        probe.waits += 1;
        switch (probe.waits) {
            1 => probe.rig.f.clock.advanceMs(grace_ms + 1),
            2 => {
                probe.outcome_after_grace = probe.rig.f.runtime.sessionCloseOutcome(probe.session);
                probe.rig.f.clock.advanceMs(handshake_ms);
            },
            else => {},
        }
    }
};

test "a blocking connect ends a sibling session's close grace when it falls due" {
    var rig: Rig = undefined;
    try rig.initRetrying(.{ .blocking = true }, .{ .ms = GraceProbe.handshake_ms }, .{ .max_attempts = 1 });
    defer rig.deinit();
    // The open session's redeem is never answered, so finishing it waits.
    try rig.connect();
    try rig.deliverHello();
    try rig.step();
    const runtime = &rig.f.runtime;
    const peer = fx.Fixture.locator();
    const session = runtime.core.dialedSessionFor(peer.transport, peer.designator) orelse return error.MissingSession;
    try runtime.beginSessionClose(session, .{ .finish = .{ .ms = GraceProbe.grace_ms } });
    try std.testing.expectEqual(HostRuntime.CloseOutcome.pending, runtime.sessionCloseOutcome(session));

    var probe: GraceProbe = .{ .rig = &rig, .session = session };
    rig.f.resident.connect_ready_at_start = false;
    rig.f.resident.before_wait_hook = GraceProbe.beforeWait;
    rig.f.resident.before_wait_ctx = &probe;
    defer rig.f.resident.before_wait_hook = null;
    var other = peer;
    other.designator = "other.test:1";
    try std.testing.expectError(driver.Error.HandshakeTimedOut, runtime.connectLocator(other, .inherit));
    try std.testing.expectEqual(@as(?HostRuntime.CloseOutcome, .timed_out), probe.outcome_after_grace);
}
