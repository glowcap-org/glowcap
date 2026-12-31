//! What a closed wire reports, for every state its session can be in and every
//! way its transport can end (`test/support/transport_end_table.zig`, the
//! table the C report answers too). A session the Host ended for its own
//! failure reports that failure whichever path closes its wire.

const std = @import("std");
const glowcap = @import("glowcap");

const Rig = @import("pressure_rig.zig").Rig;
const table = @import("../../support/transport_end_table.zig");
const harness = @import("../core_host/harness.zig");
const driver = glowcap.driver;
const engine = glowcap.ocapn.engine;

const State = table.State;
const TransportEnd = driver.core.TransportEnd;
const testing = driver.HostRuntime.testing;

const failure = error.PreparedSettlementConsumed;

/// The capability the runtime holds on its partner's `widget`.
fn holdWidget(rig: *Rig) !glowcap.ocapn.model.Reference {
    const core = rig.runtime.core;
    const partner = rig.partner;
    _ = try partner.session.served.publish(&partner.host.vat, "widget", harness.Widget, .{});
    var fetched: harness.CapturedRef = .{};
    try core.vowOn(try core.fetch(rig.session, "widget"), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
    try rig.deliver();
    return fetched.require();
}

/// Put the session of a new rig in `state`, with its wire still open. The
/// closes run on the core alone, because a step would close the wire too.
fn reach(state: State, whole_host: bool) !*Rig {
    if (state == .input_held or state == .input_and_output_held) {
        const rig = try Rig.build(std.testing.allocator, .{ .fetches = 1, .opens_on_read = true, .unattended_on_open = true });
        errdefer rig.destroy();
        rig.resident.offer(&rig.burst);
        _ = try rig.step();
        rig.session = rig.observed.session orelse return error.NeverOpened;
        // Attended, and closed before the next step can resume its input.
        rig.wire().attended = true;
        try std.testing.expect(rig.session.owesInput());
        if (state == .input_and_output_held) _ = try rig.runtime.core.fetch(rig.session, "widget");
        return rig;
    }
    const rig = try Rig.create(std.testing.allocator, 0);
    errdefer rig.destroy();
    const core = rig.runtime.core;
    const session = rig.session;
    const widget = try holdWidget(rig);
    for (0..2) |_| _ = try rig.step();
    try std.testing.expect(!session.owesOutput() and rig.wire().link.output == .idle);

    switch (state) {
        .idle, .failed, .partner_aborted, .dropped, .finished, .cut, .cut_failed => {},
        .output_queued, .output_unwritten, .finished_unwritten, .cancelled, .take_failed, .finished_take_failed, .cut_unwritten => try core.tell(session, widget, .{ .verb = "note", .args = &.{} }),
        .finishing, .finishing_unwritten, .expired, .failed_finishing, .failed_expired, .cut_finishing, .cut_finishing_unwritten => _ = try core.fetch(session, "widget"),
        .handshake, .input_held, .input_and_output_held, .cut_handshake => unreachable,
    }
    if (state == .finishing or state == .cut_finishing) _ = try rig.step();
    // The closed window refuses the frame it is offered, which stays pending.
    rig.resident.write_open = false;
    if (state == .output_unwritten or state == .finishing_unwritten or state == .cut_unwritten or state == .cut_finishing_unwritten) {
        _ = try rig.step();
        try std.testing.expect(rig.wire().link.output == .pending);
    }
    switch (state) {
        // A prefix that promises nine bytes, and two of them.
        .cut, .cut_unwritten, .cut_finishing, .cut_finishing_unwritten, .cut_failed => try core.feedBytes(session, "9:ab"),
        else => {},
    }
    switch (state) {
        .finishing, .finishing_unwritten, .finished, .finished_unwritten, .cut_finishing, .cut_finishing_unwritten => try close(rig, .{ .finish = .unbounded }, 100, whole_host),
        .cancelled => try close(rig, .cancel, 100, whole_host),
        .expired => try close(rig, .{ .finish = .{ .ms = 50 } }, 200, whole_host),
        .failed, .cut_failed => driver.core.testing.endSession(core, session, failure),
        .failed_finishing, .failed_expired => {
            try close(rig, .{ .finish = if (state == .failed_expired) .{ .ms = 50 } else .unbounded }, 100, whole_host);
            // One frame of one byte that no codec accepts.
            try std.testing.expectError(error.MalformedFrame, core.feedBytes(session, "1:\xff"));
            // The grace runs out, and nothing about the failure changes.
            if (state == .failed_expired) try progress(rig, 200, whole_host);
        },
        .take_failed, .finished_take_failed => {
            if (state == .finished_take_failed) try close(rig, .{ .finish = .unbounded }, 100, whole_host);
            // This wire seals nothing, so its take fails here by hand.
            var frame = (try session.takeOutbound()).?;
            frame.deinit();
            driver.core.testing.condemnUnsealed(core, session, error.OutOfMemory);
        },
        .dropped => try driver.core.testing.retireRedeemOnlyExporter(core, session),
        .partner_aborted => {
            try rig.partner.host.beginSessionClose(rig.partner.session, .cancel, 100);
            try rig.partner.host.progressSessionCloses(100);
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(std.testing.allocator);
            try rig.takeFrames(&bytes);
            try core.feedBytes(session, bytes.items);
            try std.testing.expect(session.served.partnerAbort() != null);
        },
        else => {},
    }
    return rig;
}

fn close(rig: *Rig, pending: driver.PendingWork, now_ms: i64, whole_host: bool) !void {
    const core = rig.runtime.core;
    if (whole_host) core.beginClose(pending, 100) else try core.beginSessionClose(rig.session, pending, 100);
    try progress(rig, now_ms, whole_host);
}

fn progress(rig: *Rig, now_ms: i64, whole_host: bool) !void {
    const core = rig.runtime.core;
    if (!whole_host) return core.progressSessionCloses(now_ms);
    // An expired grace is this call's result.
    core.progressClose(now_ms) catch |err| if (err != error.CloseTimedOut) return err;
}

fn expectFailure(rig: *Rig, primary: ?anyerror, consequence: ?anyerror) !void {
    const got = rig.wire().close_failure orelse return try std.testing.expectEqual(primary, null);
    try std.testing.expectEqual(primary, @as(?anyerror, got.chain.cause));
    try std.testing.expectEqual(consequence, got.chain.secondary_cause);
}

fn expectCell(state: State, how: TransportEnd, whole_host: bool) !void {
    const rig = try reach(state, whole_host);
    defer rig.destroy();
    const wire = rig.wire();
    const own = rig.session.lastAbort();
    try std.testing.expectEqual(state.hostFailed(), own != null);
    try std.testing.expect(!wire.closed);
    const unwritten = @intFromBool(wire.link.output.unwritten());
    const expected = table.expected(state, how);
    try std.testing.expectEqual(expected, rig.session.transportVerdict(how, unwritten, &.{}).end);

    const transport: ?anyerror = switch (how) {
        .ended, .abandoned => null,
        .read_failed => error.TruncatedFrame,
        .write_failed => error.ConnectionLost,
    };
    switch (how) {
        .ended, .write_failed => testing.carrier.closeWire(&rig.runtime, wire, transport),
        .read_failed => testing.carrier.closeWireForFailedRead(&rig.runtime, wire, transport.?),
        .abandoned => testing.carrier.abandonWire(&rig.runtime, wire),
    }
    try std.testing.expect(wire.link.output != .pending);
    try std.testing.expectEqual(0, rig.session.transport_held_bytes);
    try std.testing.expectEqual(0, rig.session.transport_input_bytes);
    switch (expected) {
        .clean => try expectFailure(rig, null, null),
        .transport => try expectFailure(rig, transport, null),
        .transport_discarded => try expectFailure(rig, transport, state.discard(how)),
        .session => if (own) |recorded| {
            const got = wire.close_failure orelse return error.FailureNotReported;
            try std.testing.expectEqualStrings(recorded.error_name, got.chain.primaryName());
            const consequence = recorded.secondary_error_name.name() orelse if (transport) |err| @errorName(err) else null;
            try std.testing.expectEqualDeep(@as(?[]const u8, consequence), got.chain.secondaryName());
        } else if (state.named(how)) |named|
            try expectFailure(rig, named, state.discard(how))
        else
            try expectFailure(rig, state.discard(how), transport orelse state.alsoDiscarded(how)),
    }
}

test "a closed wire gives back parked input and unfinished output before session release" {
    const rig = try Rig.createWith(std.testing.allocator, 20, false, @import("pressure_rig.zig").waterline);
    defer rig.destroy();
    try rig.parkAndPressure(20);
    const wire = rig.wire();
    try std.testing.expect(rig.session.transport_input_bytes != 0 and rig.session.transport_held_bytes != 0);
    testing.carrier.abandonWire(&rig.runtime, wire);
    try std.testing.expect(wire.closed);
    try std.testing.expectEqual(0, wire.link.parked.capacity);
    try std.testing.expectEqual(0, rig.session.transport_input_bytes);
    try std.testing.expectEqual(0, rig.session.transport_held_bytes);
}

test "a closed wire reports what the table says for every state and every end of its transport" {
    for (std.enums.values(State)) |state| {
        // A session that has not opened belongs to its open, which reports it.
        if (state == .handshake or state == .cut_handshake) continue;
        for (std.enums.values(TransportEnd)) |how| for ([_]bool{ false, true }) |whole_host| {
            if (whole_host and !state.byClose()) continue;
            errdefer std.debug.print("{t} x {t} whole_host={}\n", .{ state, how, whole_host });
            try expectCell(state, how, whole_host);
        };
    }
}

test "a feed refused after its session was cancelled closes the wire with no cause" {
    const rig = try reach(.cancelled, false);
    defer rig.destroy();
    // A drain held for memory leaves the close to the refused feed.
    testing.carrier.closeTailFailed(&rig.runtime, error.OutOfMemory);
    testing.held_input.closeWireForRefusedFeed(&rig.runtime, rig.wire(), error.MalformedFrame) catch |err|
        try std.testing.expectEqual(error.OutOfMemory, err);
    try std.testing.expect(rig.wire().closed);
    try expectFailure(rig, null, null);
}

fn stepUntilClosed(rig: *Rig) !void {
    for (0..@import("pressure_rig.zig").max_rounds) |_| {
        _ = try rig.step();
        if (rig.observed.close_events != 0) return;
    }
    return error.NeverClosed;
}

test "the CLOSE of a session the Host ended for a failure reports that failure" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    // Another session's verb met the failure, so no read or write of this wire did.
    driver.core.testing.endSession(rig.runtime.core, rig.session, failure);
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, failure), rig.observed.close_failure);
}

test "the CLOSE of every session a Host failure ended reports that failure" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    driver.core.testing.condemnRemainingSessions(rig.runtime.core, failure, "cleanup failed");
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, failure), rig.observed.close_failure);
}

fn refuseServe(_: ?*anyopaque, _: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
    return error.OutOfMemory;
}

test "a session whose event could not be served for memory closes with that cause" {
    // The event is served as its read arrives, or from input the core retained
    // until the embedder attended.
    for ([_]bool{ false, true }) |retained| {
        const rig = try Rig.build(std.testing.allocator, .{ .fetches = 1, .opens_on_read = retained, .unattended_on_open = retained });
        defer rig.destroy();
        rig.resident.offer(if (retained) &rig.burst else rig.packets.items);
        if (retained) {
            _ = try rig.step();
            rig.session = rig.observed.session orelse return error.NeverOpened;
        }
        rig.session.served.serve_options = .{ .before_serve = refuseServe };
        if (retained) try rig.runtime.attendSession(rig.session);
        try stepUntilClosed(rig);
        errdefer std.debug.print("retained={}\n", .{retained});
        try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), rig.observed.close_failure);
        try std.testing.expectEqualStrings("EventServeOutOfMemory", rig.observed.close_detail.?.chain.primaryName());
    }
}
