//! What `Host.transportClosed` reports when an adapter says the transport is
//! gone. A session that still owes received input to the application did not
//! close cleanly, so the call names `ReceivedInputDiscarded`. Every other
//! close is clean. The session is retired either way.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");

const driver = glowcap.driver;
const stream_framing = glowcap.foundation.stream_framing;
const Host = driver.core.Host;

const frame_cap = harness.frame_cap;

/// An open pair whose server publishes `widget`. Nothing is held yet.
const Rig = struct {
    client: Host,
    server: Host,
    dials: std.ArrayList(harness.ParkedDial),
    pair: harness.Pair,

    fn open(rig: *Rig) !void {
        const allocator = std.testing.allocator;
        rig.dials = .empty;
        rig.client = test_host.init(allocator, @as([32]u8, @splat(0x61)), Host.Options.init(.unchecked, frame_cap));
        errdefer rig.client.deinit();
        rig.server = test_host.init(allocator, @as([32]u8, @splat(0x62)), Host.Options.init(.unchecked, frame_cap));
        errdefer rig.server.deinit();
        errdefer rig.dials.deinit(allocator);
        rig.pair = try harness.openPair(allocator, &rig.client, &rig.server, "127.0.0.1:7181", &rig.dials);
        _ = try rig.pair.b.served.publish(&rig.server.vat, "widget", harness.Widget, .{});
    }

    fn deinit(rig: *Rig) void {
        rig.dials.deinit(std.testing.allocator);
        rig.server.deinit();
        rig.client.deinit();
    }

    /// Leave one whole fetch in the server session's undispatched bytes.
    fn holdBytes(rig: *Rig) !void {
        _ = try rig.client.fetch(rig.pair.a, "widget");
        var frame = (try rig.pair.a.takeOutbound()) orelse return error.MissingFetch;
        defer frame.deinit();
        var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        const tail = &rig.pair.b.feed_tail;
        try tail.absorbBytes(std.testing.allocator, stream_framing.renderPrefix(&prefix, frame.bytes().len));
        try tail.absorbBytes(std.testing.allocator, frame.bytes());
        try std.testing.expect(rig.pair.b.inboundResumable());
    }

    /// Leave the server session one accepted fetch behind its waterline.
    fn holdEvent(rig: *Rig) !void {
        const peer = rig.pair.b.served.port.peer;
        _ = try rig.client.fetch(rig.pair.a, "widget");
        while (try rig.pair.a.takeOutbound()) |frame| try peer.feedOwned(frame);
        try peer.stepToIdle();
        peer.outbound_budget = 0;
        try std.testing.expect(rig.pair.b.owesInput() and !rig.pair.b.inboundResumable());
    }

    fn expectDiscarded(rig: *Rig) !void {
        const session = rig.pair.b;
        const answered = rig.server.vat.local_ingress.pending_turns;
        try std.testing.expectError(error.ReceivedInputDiscarded, rig.server.transportClosed(session, "transport gone"));
        const cause = session.lastAbort() orelse return error.NoCauseRecorded;
        try std.testing.expectEqualStrings("ReceivedInputDiscarded", cause.error_name);
        try std.testing.expect(cause.secondary_error_name.name() == null);
        // Retired, with nothing owed and nothing dispatched on the way out.
        try std.testing.expect(session.isTerminating());
        try std.testing.expect(!session.owesInput());
        try std.testing.expectEqual(answered, rig.server.vat.local_ingress.pending_turns);
        // A repeated report gives the same verdict.
        try std.testing.expectError(error.ReceivedInputDiscarded, rig.server.transportClosed(session, "transport gone again"));
        try std.testing.expect((session.lastAbort() orelse return error.NoCauseRecorded).secondary_error_name.name() == null);
    }

    fn expectClean(rig: *Rig) !void {
        try rig.server.transportClosed(rig.pair.b, "transport gone");
        try std.testing.expect(rig.pair.b.isTerminating());
        try std.testing.expect(rig.pair.b.lastAbort() == null);
    }
};

test "a transport close reports the whole frames it discards and retires the session" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdBytes();
    try rig.expectDiscarded();
}

test "a transport close reports the accepted events held behind the waterline and retires the session" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdEvent();
    try rig.expectDiscarded();
}

test "a transport close with nothing owed is clean" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.expectClean();
}

test "a transport close on a session the application is closing is clean while input is held" {
    for ([_]driver.core.PendingWork{ .{ .finish = .unbounded }, .cancel }) |pending| {
        var rig: Rig = undefined;
        try rig.open();
        defer rig.deinit();
        // Work in flight keeps a finishing session from closing first.
        _ = try rig.server.fetch(rig.pair.b, "nothing");
        try rig.holdBytes();
        try rig.server.beginSessionClose(rig.pair.b, pending, 0);
        try std.testing.expectEqual(pending == .finish, rig.pair.b.owesInput());
        try rig.expectClean();
    }
}

test "a transport close on a Host the application is closing is clean while input is held" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    _ = try rig.server.fetch(rig.pair.b, "nothing");
    try rig.holdBytes();
    rig.server.beginClose(.{ .finish = .unbounded }, 0);
    try std.testing.expect(rig.pair.b.owesInput());
    try rig.expectClean();
}

test "the driver's retirement gives no verdict on held input" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdBytes();
    try rig.server.retireTransport(rig.pair.b, "connection closed");
    try std.testing.expect(rig.pair.b.isTerminating());
    try std.testing.expect(rig.pair.b.lastAbort() == null);
}
