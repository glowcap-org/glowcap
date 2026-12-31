//! What a failed read of the transport means to a session. Under a close the
//! application asked for, a read that fails costs nothing by itself, so the
//! session ends clean unless output it promised is lost with the transport.
//! With no close asked for, the read's error is the session's error. A stream
//! that stops inside a frame is a failed read only then: under a close it ends
//! the session as a whole stream does. Bytes the
//! resident already took are decided by their own write.

const std = @import("std");
const glowcap = @import("glowcap");

const pressure_rig = @import("pressure_rig.zig");
const Rig = pressure_rig.Rig;
const CapturedRef = @import("../../support/capture.zig").CapturedRef;
const Treasure = @import("harness.zig").Treasure;
const driver = glowcap.driver;

const Scope = enum { session, host };
/// How the resident says that a read failed: the read itself, the closed edge
/// with nothing readable, or a stream that stops inside a frame.
const Fault = enum { read, closed_edge, truncated };
const failed_reads = [_]Fault{ .read, .closed_edge };

fn beginClose(rig: *Rig, scope: Scope, pending: driver.PendingWork) !void {
    switch (scope) {
        .session => try rig.runtime.beginSessionClose(rig.session, pending),
        .host => rig.runtime.beginClose(pending),
    }
}

fn failRead(rig: *Rig, fault: Fault) void {
    switch (fault) {
        .read => {
            rig.resident.read_result = -1;
            rig.resident.offer(&.{});
            rig.resident.signal_closed = true;
        },
        .closed_edge => rig.resident.signal_closed = true,
        .truncated => {
            rig.resident.offer(&.{"9:ab"});
            rig.resident.read_result = 0;
            rig.resident.signal_closed = true;
        },
    }
}

fn faultError(fault: Fault) anyerror {
    return if (fault == .truncated) error.TruncatedFrame else error.ConnectionLost;
}

fn stepUntilClosed(rig: *Rig) !void {
    for (0..pressure_rig.max_rounds) |_| {
        _ = try rig.step();
        if (rig.observed.close_events != 0) return;
    }
    return error.NeverClosed;
}

fn expectClosed(rig: *Rig, cause: ?anyerror, consequence: ?[]const u8) !void {
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(cause, rig.observed.close_failure);
    const detail = rig.observed.close_detail orelse return try std.testing.expect(cause == null);
    try std.testing.expectEqualDeep(consequence, detail.chain.secondaryName());
}

/// Leave the session with a fetch its partner has not answered, and with every
/// frame it queued written.
fn awaitAnswer(rig: *Rig) !void {
    _ = try rig.runtime.core.fetch(rig.session, "treasure");
    for (0..4) |_| _ = try rig.step();
    try std.testing.expect(rig.wire().link.output == .idle and !rig.session.owesOutput());
}

test "a read that fails under a finish with nothing left to send ends the session clean" {
    for (std.enums.values(Scope)) |scope| for (failed_reads) |fault| for ([_]bool{ false, true }) |held| {
        const rig = try Rig.create(std.testing.allocator, 0);
        defer rig.destroy();
        var waiter: CapturedRef = .{};
        try rig.runtime.core.vowOn(try rig.runtime.core.fetch(rig.session, "treasure"), .{ .ctx = &waiter, .func = CapturedRef.record });
        try awaitAnswer(rig);
        try beginClose(rig, scope, .{ .finish = .unbounded });
        for (0..4) |_| _ = try rig.step();
        try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
        try std.testing.expect(!waiter.broken);

        if (held) rig.resident.held_failure = .init(error.ConnectionResetByPeer);
        failRead(rig, fault);
        try expectClosed(rig, null, null);
        // The close is clean, and whoever still waited hears what ended it.
        try std.testing.expectEqualStrings(@errorName(faultError(fault)), waiter.brokenReason());
    };
}

test "a read that fails under a finish loses the output still queued, which is its consequence" {
    for (std.enums.values(Scope)) |scope| for (failed_reads) |fault| for ([_]bool{ false, true }) |held| {
        const rig = try Rig.create(std.testing.allocator, 0);
        defer rig.destroy();
        rig.resident.write_open = false;
        _ = try rig.runtime.core.fetch(rig.session, "treasure");
        for (0..4) |_| _ = try rig.step();
        try std.testing.expect(rig.wire().link.output == .pending);
        try beginClose(rig, scope, .{ .finish = .unbounded });
        for (0..4) |_| _ = try rig.step();
        try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);

        if (held) rig.resident.held_failure = .init(error.ConnectionResetByPeer);
        failRead(rig, fault);
        try expectClosed(rig, if (held) error.ConnectionResetByPeer else faultError(fault), "QueuedOutputDiscarded");
    };
}

test "a stream cut inside a frame under a finish ends the session as a whole stream does" {
    for (std.enums.values(Scope)) |scope| for ([_]bool{ true, false }) |written| {
        const rig = try Rig.create(std.testing.allocator, 0);
        defer rig.destroy();
        rig.resident.write_open = written;
        _ = try rig.runtime.core.fetch(rig.session, "treasure");
        for (0..4) |_| _ = try rig.step();
        try std.testing.expectEqual(written, rig.wire().link.output == .idle);
        try beginClose(rig, scope, .{ .finish = .unbounded });
        for (0..4) |_| _ = try rig.step();
        try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);

        failRead(rig, .truncated);
        try expectClosed(rig, if (written) null else error.QueuedOutputDiscarded, null);
    };
}

test "a read that fails under a cancel ends the session clean, whatever was queued" {
    for (std.enums.values(Scope)) |scope| for ([_]bool{ true, false }) |written| {
        const rig = try Rig.create(std.testing.allocator, 0);
        defer rig.destroy();
        rig.resident.write_open = written;
        _ = try rig.runtime.core.fetch(rig.session, "treasure");
        for (0..4) |_| _ = try rig.step();
        rig.resident.held_failure = .init(error.ConnectionResetByPeer);
        try beginClose(rig, scope, .cancel);
        // The read is served before the step runs the cancel.
        failRead(rig, .read);
        _ = try driver.HostRuntime.testing.feedReadable(&rig.runtime, rig.wire(), null);
        try std.testing.expect(rig.wire().closed);
        try expectClosed(rig, null, null);
    };
}

test "a read that fails with no close asked for is the session's error" {
    for (std.enums.values(Fault)) |fault| for ([_]bool{ false, true }) |held| {
        const rig = try Rig.create(std.testing.allocator, 0);
        defer rig.destroy();
        try awaitAnswer(rig);
        if (held) rig.resident.held_failure = .init(error.ConnectionResetByPeer);
        failRead(rig, fault);
        try expectClosed(rig, if (held) error.ConnectionResetByPeer else faultError(fault), null);
    };
}

test "a write the resident took and then lost is the session's error under a finish whose read failed" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    try awaitAnswer(rig);
    try beginClose(rig, .session, .{ .finish = .unbounded });
    rig.resident.close_failure = .init(error.BrokenPipe);
    failRead(rig, .read);
    try expectClosed(rig, error.BrokenPipe, null);
}

test "a finish whose last frames the window refuses reports the held failure with the lost output" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    const core = rig.runtime.core;
    const partner = rig.partner;
    _ = try partner.session.served.publish(&partner.host.vat, "notes", driver.core.Hosting(Treasure), .{ .inner = .{} });
    var fetched: CapturedRef = .{};
    try core.vowOn(try core.fetch(rig.session, "notes"), .{ .ctx = &fetched, .func = CapturedRef.record });
    _ = try rig.step();
    try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
    var answer: std.ArrayList(u8) = .empty;
    defer answer.deinit(std.testing.allocator);
    try rig.takeFrames(&answer);
    rig.resident.offer(&.{answer.items});
    for (0..4) |_| _ = try rig.step();

    rig.resident.write_open = false;
    try core.tell(rig.session, try fetched.require(), .{ .verb = "note", .args = &.{} });
    rig.resident.held_failure = .init(error.ConnectionResetByPeer);
    try beginClose(rig, .session, .{ .finish = .unbounded });
    try expectClosed(rig, error.ConnectionResetByPeer, "QueuedOutputDiscarded");
}
