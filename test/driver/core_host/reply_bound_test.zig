//! Served calls under outbound pressure: calls already accepted wait at the
//! waterline with their replies unmade, and each runs once the queue drains.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const promise_capture = @import("../../support/capture.zig");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;

const Host = driver.core.Host;

const harness = @import("harness.zig");
const frame_cap = harness.frame_cap;
const ParkedDial = harness.ParkedDial;
const openPair = harness.openPair;
const drainActions = harness.drainActions;
const pumpToQuiescence = harness.pumpToQuiescence;

const reply_bytes = 1024;

/// Answers every call with a reply far larger than the call.
const Bulky = struct {
    hits: *usize,

    const reply: [reply_bytes]u8 = @splat('r');

    pub fn handle(self: *Bulky, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        _ = turn;
        if (!msg.is("bulk")) return error.NoSuchMethod;
        self.hits.* += 1;
        return .{ .string = &reply };
    }
};

test "core host: calls queued behind the waterline run as the queue drains" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x4a)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var host = test_host.init(allocator, @as([32]u8, @splat(0x4b)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const pair = try openPair(allocator, &client, &host, "127.0.0.1:7097", &dials);

    var hits: usize = 0;
    _ = try pair.b.served.publish(&host.vat, "bulky", Bulky, .{ .hits = &hits });
    var fetched = promise_capture.CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "bulky"), .{ .ctx = &fetched, .func = promise_capture.CapturedRef.record });
    try pumpToQuiescence(allocator, &.{ &client, &host }, &.{pair}, &dials);
    const bulky = try fetched.require();

    const calls = 12;
    var answers: [calls]promise_capture.CapturedString = @splat(.{});
    for (&answers) |*answer| {
        try client.vowOn(
            try client.send(pair.a, bulky, .{ .verb = "bulk", .args = &.{} }),
            .{ .ctx = answer, .func = promise_capture.CapturedString.record },
        );
    }

    // Queue every call on the serving session at once, the state a settled
    // answer leaves when it releases the calls pipelined onto it. The last
    // call arrives as a feed, which serves the queue.
    const peer = pair.b.served.port.peer;
    const open_budget = peer.outbound_budget;
    peer.outbound_budget = 2 * reply_bytes;
    var last: ?glowcap.foundation.Frame = null;
    defer if (last) |*frame| frame.deinit();
    var queued: usize = 0;
    while (try pair.a.takeOutbound()) |frame| {
        if (last) |held| try peer.feedOwned(held);
        last = frame;
        queued += 1;
    }
    try std.testing.expectEqual(@as(usize, calls), queued);
    host.feed(pair.b, last.?.view()) catch |err| switch (err) {
        error.OutboundBackpressure => {},
        else => return err,
    };

    // Replies stop at the waterline plus the one that crossed it.
    const at_waterline = hits;
    try std.testing.expect(at_waterline >= 1 and at_waterline < calls);
    try std.testing.expect(pair.b.served.queuedOutboundBytes() < 4 * reply_bytes);
    // With nothing drained, the Host has no more work to do for the session.
    while (try drainActions(allocator, &.{&host}, &dials)) {}
    try std.testing.expectEqual(at_waterline, hits);
    try std.testing.expect(pair.b.wireLive());

    // Each frame the transport takes makes room, and the pump then runs the
    // calls that room admits, never more than the waterline allows.
    while (hits < calls) {
        var reply = (try pair.b.takeOutbound()) orelse return error.HeldCallsNeverRan;
        defer reply.deinit();
        try client.feed(pair.a, reply.view());
        while (try drainActions(allocator, &.{&host}, &dials)) {}
        try std.testing.expect(pair.b.served.queuedOutboundBytes() < 4 * reply_bytes);
    }
    peer.outbound_budget = open_budget;
    try pumpToQuiescence(allocator, &.{ &client, &host }, &.{pair}, &dials);
    try std.testing.expectEqual(@as(usize, calls), hits);
    for (&answers) |*answer| try std.testing.expect(answer.fired and !answer.broken and answer.text()[0] == 'r');
}

test "core host: a resume runs the accepted calls the pump has not reached, and holds at the waterline" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x4c)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var host = test_host.init(allocator, @as([32]u8, @splat(0x4d)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const pair = try openPair(allocator, &client, &host, "127.0.0.1:7098", &dials);

    var hits: usize = 0;
    _ = try pair.b.served.publish(&host.vat, "bulky", Bulky, .{ .hits = &hits });
    var fetched = promise_capture.CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "bulky"), .{ .ctx = &fetched, .func = promise_capture.CapturedRef.record });
    try pumpToQuiescence(allocator, &.{ &client, &host }, &.{pair}, &dials);
    const bulky = try fetched.require();

    const calls = 4;
    for (0..calls) |_| _ = try client.send(pair.a, bulky, .{ .verb = "bulk", .args = &.{} });
    const peer = pair.b.served.port.peer;
    while (try pair.a.takeOutbound()) |frame| try peer.feedOwned(frame);
    try peer.stepToIdle();
    try std.testing.expect(pair.b.owesInput() and !pair.b.inboundResumable());
    try std.testing.expectEqual(@as(usize, 0), hits);

    // At the waterline a resume moves nothing and refuses nothing, because
    // the relief of the pressure is what brings the calls back.
    const open_budget = peer.outbound_budget;
    peer.outbound_budget = 0;
    try pair.b.resumeFeed();
    try std.testing.expectEqual(@as(usize, 0), hits);
    try std.testing.expect(pair.b.owesInput());

    peer.outbound_budget = open_budget;
    try pair.b.resumeFeed();
    try std.testing.expectEqual(@as(usize, calls), hits);
    try std.testing.expect(!pair.b.owesInput());
}
