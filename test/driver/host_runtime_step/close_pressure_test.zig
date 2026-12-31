//! A resident reports a clean end of stream as readable and closed in one
//! record, and the buffered bytes stay readable until the read reaches the
//! end. A stepped Host that leaves the read for later therefore leaves the
//! close with it: the requests the partner sent before closing are still
//! dispatched, and the close is clean. A closed bit with no readable bit is
//! the resident's fault signal and closes at once. The replies and tells those
//! requests queued are offered to the wire before a clean end closes it. Output
//! the wire refuses makes the close a lost connection.

const std = @import("std");
const glowcap = @import("glowcap");

const pressure_rig = @import("pressure_rig.zig");
const Rig = pressure_rig.Rig;
const max_rounds = pressure_rig.max_rounds;
const net_would_block = glowcap.net.multiplexed_resident.would_block;
const CapturedInt = @import("../../support/capture.zig").CapturedInt;
const driver = glowcap.driver;

/// Counts its calls and answers each with a reply that is a large share of
/// the rig's waterline.
const Bulky = struct {
    hits: *usize,

    const reply: [pressure_rig.waterline / 2]u8 = @splat('r');

    pub fn handle(self: *Bulky, _: *driver.HostTurn, verb: ?[]const u8, _: driver.Args) !driver.Value {
        if (!std.mem.eql(u8, verb orelse return error.NoSuchMethod, "bulk")) return error.NoSuchMethod;
        self.hits.* += 1;
        return .{ .string = &reply };
    }
};

const bulk_calls = 8;

/// Tells the capability it is handed, then answers the call.
const Teller = struct {
    pub fn handle(_: *Teller, turn: *driver.HostTurn, verb: ?[]const u8, args: driver.Args) !driver.Value {
        defer turn.releaseArguments(args);
        if (!std.mem.eql(u8, verb orelse return error.NoSuchMethod, "relay")) return error.NoSuchMethod;
        try turn.tell(try args.capability(0), "note", &.{});
        return .{ .integer = 7 };
    }
};

/// The partner's own object, which counts the notes it is told.
const Notes = struct {
    count: *usize,

    pub fn handle(self: *Notes, _: *glowcap.actors.Turn, msg: glowcap.actors.Delivery) !glowcap.ocapn.model.Argument {
        if (!msg.is("note")) return error.NoSuchMethod;
        self.count.* += 1;
        return .{ .void = {} };
    }
};

/// One call to a `Teller`, with the partner's side of both its effects.
const RelayCall = struct {
    request: std.ArrayList(u8) = .empty,
    /// The one read `offer` hands the resident, which keeps the list.
    packet: [1][]const u8 = undefined,
    notes: usize = 0,
    reply: CapturedInt = .{},

    /// Queue the call as one read of the resident. `self` stays in place
    /// until the rig is gone, because the partner's object and vow point here.
    fn offer(self: *RelayCall, rig: *Rig) !void {
        try rig.runtime.publish("teller", Teller, .{});
        const teller = try rig.fetchPublished("teller");
        const host = rig.partner.host;
        const session = rig.partner.session;
        const notes = try session.served.publish(&host.vat, "notes", Notes, .{ .count = &self.notes });
        const vow = try host.send(session, teller, .{ .verb = "relay", .args = &.{.{ .reference = notes.nearRef() }} });
        try host.vowOn(vow, .{ .ctx = &self.reply, .func = CapturedInt.record });
        try rig.takeFrames(&self.request);
        self.packet = .{self.request.items};
        rig.resident.offer(&self.packet);
    }

    fn deinit(self: *RelayCall, allocator: std.mem.Allocator) void {
        self.request.deinit(allocator);
    }
};

/// Leave the session at its waterline behind a closed window with calls it
/// accepted and has not run, and no held bytes. The calls are queued on the
/// Peer at once, the state a settled answer leaves when it releases the calls
/// pipelined onto it.
fn holdAcceptedCalls(rig: *Rig, hits: *usize) !void {
    try rig.runtime.publish("bulky", Bulky, .{ .hits = hits });
    const partner = rig.partner.host;
    const bulky = try rig.fetchPublished("bulky");

    rig.resident.write_open = false;
    const peer = rig.session.served.port.peer;
    for (0..bulk_calls) |_| _ = try partner.send(rig.partner.session, bulky, .{ .verb = "bulk", .args = &.{} });
    while (try rig.partner.session.takeOutbound()) |frame| try peer.feedOwned(frame);
    try peer.stepToIdle();
    try rig.runtime.core.flushSession(rig.session);
    for (0..4) |_| _ = try rig.step();
    try std.testing.expect(rig.session.outboundPressured() and peer.hasEvent());
    try std.testing.expect(!rig.session.inboundResumable());
    try std.testing.expect(hits.* != 0 and hits.* < bulk_calls);
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
}

fn stepUntilClosed(rig: *Rig) !void {
    for (0..max_rounds) |_| {
        _ = try rig.step();
        if (rig.observed.close_events != 0) return;
    }
    return error.NeverClosed;
}

test "a hello, its requests, and a clean close in one record dispatch every request and close cleanly" {
    const fetches = 40;
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = fetches, .opens_on_read = true });
    defer rig.destroy();
    rig.resident.read_result = 0;
    rig.resident.signal_closed = true;
    rig.resident.offer(&rig.burst);
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_tail);
    try rig.expectAnswersInOrder();
}

test "a close that arrives with the window reopening dispatches every held request and closes cleanly" {
    const fetches = 60;
    const rig = try Rig.create(std.testing.allocator, fetches);
    defer rig.destroy();
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    for (0..5) |_| {
        _ = try rig.step();
        try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
        try std.testing.expect(rig.session.sessionOpen());
    }
    try std.testing.expect(rig.resident.inbound.len != 0);

    // The record that reports the window also reports the end of the stream,
    // so the owed writable event releases the hold before the read finishes.
    rig.resident.write_open = true;
    rig.resident.read_result = 0;
    rig.resident.offer(rig.packets.items[rig.next - 1 ..]);
    rig.next = fetches;
    rig.resident.signal_closed = true;
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_tail);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.inbound.len);
    // The session accepted one answer per request, and the partner never
    // released one, so the count is the requests dispatched.
    try std.testing.expectEqual(fetches, rig.observed.close_inbound_answers);
    try rig.expectAnswersInOrder();
}

test "a window that reopened silently releases the hold when the closed edge arrives with no writable bit" {
    const fetches = 60;
    const rig = try Rig.create(std.testing.allocator, fetches);
    defer rig.destroy();
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    const wire = rig.runtime.wires.get(rig.session.peer_handle).?;
    try std.testing.expect(wire.link.output == .pending and rig.session.outboundPressured());
    try std.testing.expect(rig.resident.inbound.len != 0);

    // The window opens without a writable record, then the partner's clean
    // end arrives as readable and closed alone.
    rig.resident.write_open = true;
    rig.resident.want_write = false;
    rig.resident.read_result = 0;
    rig.resident.signal_closed = true;
    rig.resident.offer(rig.packets.items[rig.next - 1 ..]);
    rig.next = fetches;
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.inbound.len);
    try std.testing.expectEqual(fetches, rig.observed.close_inbound_answers);
    // The pending write drained into the reopened window.
    try std.testing.expect(rig.resident.written.items.len != 0);
}

test "a partner that departs while a read waits for a window that never reopens closes the connection lost" {
    const fetches = 60;
    const rig = try Rig.create(std.testing.allocator, fetches);
    defer rig.destroy();
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.resident.inbound.len);
    try std.testing.expect(rig.session.outboundPressured());

    rig.resident.departs_on_close = true;
    rig.resident.signal_closed = true;
    rig.resident.read_armed = true;
    _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
}

test "a close deferred behind the open pause closes the connection lost once the held requests reach the waterline" {
    const fetches = 60;
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = fetches, .opens_on_read = true });
    defer rig.destroy();
    rig.resident.write_open = false;
    rig.resident.departs_on_close = true;
    rig.resident.signal_closed = true;
    rig.resident.offer(&rig.burst);
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
    // The requests ahead of the waterline were dispatched and answered into
    // the refused window.
    try std.testing.expect(rig.resident.write_blocks != 0);
}

test "a resident that answers would-block after its closed edge ends the stream once every buffered request is read" {
    const fetches = 20;
    const rig = try Rig.create(std.testing.allocator, fetches);
    defer rig.destroy();
    rig.resident.signal_closed = true;
    rig.resident.offer(rig.packets.items);
    rig.next = fetches;
    try std.testing.expectEqual(net_would_block, rig.resident.read_result);
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.inbound.len);
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_tail);
}

test "a fault signalled while a read waits for the window closes the connection lost" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    _ = try rig.fillToWaterline();
    rig.offerNext();
    _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.resident.inbound.len);
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);

    rig.resident.signal_closed = true;
    _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
}

test "a departure that precedes the pressure wakes the embedder once the resumed tail meets the refused window" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 60, .opens_on_read = true });
    defer rig.destroy();
    rig.resident.write_open = false;
    rig.resident.departs_on_close = true;
    rig.resident.signal_closed = true;
    rig.resident.offer(&rig.burst);
    // The record reports the end of the stream with the read left at the open
    // pause. The core's tail then resumes into the refused window. Whatever
    // step leaves the wire open and holding input must leave the embedder
    // woken, because no writable event follows a departure.
    for (0..max_rounds) |_| {
        _ = try rig.step();
        if (rig.observed.close_events != 0) break;
        try std.testing.expect(!try rig.quiet());
    } else return error.NeverClosed;
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
}

test "a hello coalesced with the partner's abort, then its departure, end an attended session cleanly" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .opens_on_read = true });
    defer rig.destroy();
    const bytes = try rig.helloThenAbort();
    rig.resident.offer(&.{bytes});
    for (0..4) |_| _ = try rig.step();
    try std.testing.expect(rig.observed.did_open);
    rig.resident.read_result = 0;
    rig.resident.signal_closed = true;
    try stepUntilClosed(rig);
    for (0..8) |_| _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
}

test "a clean end that arrives with the window reopening runs every call accepted behind the waterline" {
    for ([_]bool{ false, true }) |message| {
        const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .message = message });
        defer rig.destroy();
        var hits: usize = 0;
        try holdAcceptedCalls(rig, &hits);

        rig.resident.write_open = true;
        rig.resident.read_result = 0;
        rig.resident.signal_closed = true;
        rig.resident.read_armed = true;
        try stepUntilClosed(rig);
        try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
        try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
        try std.testing.expectEqual(@as(usize, bulk_calls), hits);

        // Every reply left before the close.
        try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
        var settled: usize = 0;
        while (try rig.partner.host.nextAction()) |action| {
            if (action != .settled) continue;
            settled += 1;
        }
        try std.testing.expectEqual(@as(usize, bulk_calls), settled);
    }
}

test "a read the sweep finishes at the end of the stream delivers its reply before a clean close" {
    const rig = try Rig.create(std.testing.allocator, 2);
    defer rig.destroy();
    const held = try rig.holdBehindReservation();

    // The window and the end of the stream both arrive with no record, and
    // the relief lists the wire, so the sweep alone reads the held request
    // and the end behind it.
    rig.resident.write_open = true;
    rig.resident.want_write = false;
    rig.resident.read_result = 0;
    rig.session.served.port.peer.cancelPendingReservation(held.reservation);
    for (0..max_rounds) |_| {
        _ = try rig.stepQuiet();
        if (rig.observed.close_events != 0) break;
    } else return error.NeverClosed;
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try rig.expectAnswersInOrder();
}

test "a call and the partner's clean end in one record deliver the reply and the tell before a clean close" {
    for ([_]pressure_rig.Spec{
        .{ .fetches = 0 },
        .{ .fetches = 0, .lending = true },
        .{ .fetches = 0, .message = true },
    }) |spec| {
        var call: RelayCall = .{};
        defer call.deinit(std.testing.allocator);
        const rig = try Rig.build(std.testing.allocator, spec);
        defer rig.destroy();
        try call.offer(rig);
        rig.resident.read_result = 0;
        rig.resident.signal_closed = true;
        try stepUntilClosed(rig);
        try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
        try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
        try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
        try std.testing.expectEqual(@as(?i64, 7), call.reply.value);
        try std.testing.expectEqual(@as(usize, 1), call.notes);
    }
}

test "a clean end reports the discarded output when the wire takes none of the output its last call queued" {
    for ([_]bool{ false, true }) |write_fails| {
        var call: RelayCall = .{};
        defer call.deinit(std.testing.allocator);
        const rig = try Rig.create(std.testing.allocator, 0);
        defer rig.destroy();
        try call.offer(rig);
        rig.resident.write_open = false;
        rig.resident.write_fails = write_fails;
        rig.resident.write_attempts = 0;
        rig.resident.read_result = 0;
        rig.resident.signal_closed = true;
        try stepUntilClosed(rig);
        for (0..8) |_| _ = try rig.step();
        try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
        const expected: anyerror = if (write_fails) error.ConnectionLost else error.QueuedOutputDiscarded;
        try std.testing.expectEqual(@as(?anyerror, expected), rig.observed.close_failure);
        try std.testing.expectEqual(@as(usize, 0), rig.resident.written.items.len);
        // The end offers the queue once and does not retry it.
        try std.testing.expectEqual(@as(usize, 1), rig.resident.write_attempts);
    }
}

test "a departure closes the connection lost when the window never reopens for the calls accepted behind the waterline" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    var hits: usize = 0;
    try holdAcceptedCalls(rig, &hits);

    rig.resident.read_result = 0;
    rig.resident.departs_on_close = true;
    rig.resident.signal_closed = true;
    rig.resident.read_armed = true;
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
    try std.testing.expect(hits < bulk_calls);
}

test "a clean end reports the output of a session the application is finishing when it cannot leave" {
    var call: RelayCall = .{};
    defer call.deinit(std.testing.allocator);
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    try call.offer(rig);
    rig.resident.write_open = false;
    _ = try rig.step();
    // A question the partner never answers keeps the finish from completing.
    _ = try rig.runtime.core.fetch(rig.session, "treasure");
    try std.testing.expect(rig.session.owesOutput());
    try rig.runtime.beginSessionClose(rig.session, .{ .finish = .unbounded });
    _ = try rig.step();
    try std.testing.expect(rig.session.sessionOpen() and rig.session.owesOutput());
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
    rig.resident.read_result = 0;
    rig.resident.signal_closed = true;
    rig.resident.read_armed = true;
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, error.QueuedOutputDiscarded), rig.observed.close_failure);
    const status = try rig.runtime.sessionCloseStatus(rig.session);
    try std.testing.expectEqual(error.QueuedOutputDiscarded, status.cause.?.chain.cause);
}

test "a finish whose last frames meet a full window reports the output it could not send" {
    var call: RelayCall = .{};
    defer call.deinit(std.testing.allocator);
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    try call.offer(rig);
    rig.resident.write_open = false;
    _ = try rig.step();
    try std.testing.expect(rig.session.owesOutput() and rig.session.pendingOperations() == 0);
    try rig.runtime.beginSessionClose(rig.session, .{ .finish = .unbounded });
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, error.QueuedOutputDiscarded), rig.observed.close_failure);
}

test "a wire whose write fails reads its partner's abort before it closes" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const wire = try rig.holdBehindRefusedWrite();
    // The partner's abort arrives behind the read the full queue holds.
    var abort: std.ArrayList(u8) = .empty;
    defer abort.deinit(std.testing.allocator);
    try rig.partnerAborts(&abort);
    rig.resident.offer(&.{ rig.resident.inbound[0], abort.items });
    rig.resident.read_result = -1;
    rig.resident.held_failure = .init(error.ConnectionResetByPeer);
    rig.resident.write_fails = true;
    rig.resident.write_open = true;
    _ = try rig.step();
    // The lost write leaves the wire open for what its partner sent first.
    try std.testing.expect(wire.link.output.failed());
    var rounds: usize = 0;
    while (!wire.closed and rounds < max_rounds) : (rounds += 1) _ = try rig.step();
    try std.testing.expect(wire.closed);
    try std.testing.expect(rig.session.served.abortReason() != null);
    // The partner said why it ended, so the write it never read is no
    // failure of this close.
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
}

test "under memory pressure an abort read before the close deadline stays clean when a retained drain delays close" {
    const allocator = std.testing.allocator;
    const rig = try Rig.build(allocator, .{ .fetches = 60, .clock_step_ns = 0 });
    defer rig.destroy();
    const wire = try rig.holdBehindRefusedWrite();
    rig.resident.held_failure = .init(error.ConnectionResetByPeer);
    rig.resident.write_fails = true;
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.output == .discarded and !wire.closed);

    // No one can write the pending frame. Its bytes are available for
    // reading the partner's abort while the verdict is still open.
    try std.testing.expectEqual(0, rig.session.transport_held_bytes);

    // Keep the runtime's action drain parked past the carrier deadline.
    const deadline = wire.carrier_close_deadline_ms orelse return error.MissingCloseDeadline;
    rig.runtime.core.memory_retry_due_ms = deadline + driver.memory_retry_ms;
    var abort: std.ArrayList(u8) = .empty;
    defer abort.deinit(allocator);
    try rig.partnerAborts(&abort);
    const reads = [_][]const u8{abort.items};
    rig.resident.offer(&reads);
    for (0..max_rounds) |_| {
        _ = try rig.step();
        if (rig.session.served.partnerAbort() != null) break;
    }
    try std.testing.expect(rig.session.served.partnerAbort() != null);
    try std.testing.expect(!wire.closed);

    rig.clock.advanceMs(driver.transport_close_ms);
    try stepUntilClosed(rig);
    try std.testing.expect(wire.carrierClosed());
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
}

test "a partner abort supersedes only a lost send regardless of readiness order" {
    const Case = struct {
        phase: ?glowcap.net.carrier_failure.Phase = null,
        send: bool = false,
        suppressed: bool = false,
        cleanup: bool = false,
    };
    for ([_]Case{
        .{ .send = true, .suppressed = true },
        .{ .phase = .transmit, .suppressed = true },
        .{ .phase = .receive },
        .{ .phase = .receive, .send = true },
        .{ .phase = .shutdown },
        .{ .send = true, .cleanup = true },
        .{},
    }) |case| {
        const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0 });
        defer rig.destroy();
        var abort: std.ArrayList(u8) = .empty;
        defer abort.deinit(std.testing.allocator);
        try rig.partnerAborts(&abort);
        const reads = [_][]const u8{abort.items};
        rig.resident.offer(&reads);
        // The same error can come from either direction. The send's
        // readiness record may still be waiting in the next batch.
        var report: glowcap.net.carrier_failure.Report = .init(error.BrokenPipe);
        report.phase = case.phase;
        report.lost_send = case.send;
        if (case.cleanup) report.chain.note(error.CleanupFailed);
        rig.resident.held_failure = report;
        try stepUntilClosed(rig);
        try std.testing.expect(rig.session.served.partnerAbort() != null);
        try std.testing.expectEqual(@as(?anyerror, if (case.suppressed) null else error.BrokenPipe), rig.observed.close_failure);
    }
}

test "a physical send lost after the last output arms the close deadline" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .clock_step_ns = 0 });
    defer rig.destroy();
    const wire = rig.wire();
    try std.testing.expect(wire.link.output == .idle and wire.carrier_close_deadline_ms == null);
    rig.resident.held_failure = .init(error.BrokenPipe);
    rig.resident.send_failed = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.output.failed() and !wire.closed);
    rig.clock.advanceMs(driver.transport_close_ms);
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, error.BrokenPipe), rig.observed.close_failure);
}

test "a wire whose write fails closes at its partner's stream end" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const wire = try rig.holdBehindRefusedWrite();
    rig.resident.write_fails = true;
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.output.failed() and !wire.closed);
    rig.endStream();
    var rounds: usize = 0;
    while (!wire.closed and rounds < max_rounds) : (rounds += 1) _ = try rig.step();
    try std.testing.expect(wire.closed);
    try std.testing.expect(rig.session.served.abortReason() == null);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
}

test "a wire whose write fails and whose partner stays silent closes at the transport close deadline" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 60, .clock_step_ns = 0 });
    defer rig.destroy();
    const wire = try rig.holdBehindRefusedWrite();
    rig.resident.write_fails = true;
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.output.failed());
    rig.clock.advanceMs(driver.transport_close_ms - 1);
    for (0..4) |_| _ = try rig.step();
    try std.testing.expect(!wire.closed);
    rig.clock.advanceMs(1);
    var rounds: usize = 0;
    while (!wire.closed and rounds < max_rounds) : (rounds += 1) _ = try rig.step();
    try std.testing.expect(wire.closed);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
}

test "a wire whose write fails closes the connection lost when its read fails under a finish" {
    const rig = try Rig.create(std.testing.allocator, 60);
    defer rig.destroy();
    const wire = try rig.holdBehindRefusedWrite();
    rig.resident.write_fails = true;
    rig.resident.write_open = true;
    _ = try rig.step();
    try std.testing.expect(wire.link.output.failed() and !wire.closed);
    // A read that fails under a finish costs a session nothing by itself.
    // This one already lost a write, and that is what its close reports.
    try rig.runtime.beginSessionClose(rig.session, .{ .finish = .unbounded });
    rig.resident.read_result = -1;
    rig.resident.offer(&.{});
    rig.resident.signal_closed = true;
    var rounds: usize = 0;
    while (!wire.closed and rounds < max_rounds) : (rounds += 1) _ = try rig.step();
    try std.testing.expect(wire.closed);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionLost), rig.observed.close_failure);
}
