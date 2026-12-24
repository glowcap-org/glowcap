//! A served call's reply under outbound pressure: the call ran once, so its
//! answer waits for the queue to drain and then reaches the caller.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const promise_capture = @import("../../support/capture.zig");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;

const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

const harness = @import("harness.zig");
const frame_cap = harness.frame_cap;
const ParkedDial = harness.ParkedDial;
const openPair = harness.openPair;
const pumpToQuiescence = harness.pumpToQuiescence;

/// Answers once, after leaving its session's outbound queue at the waterline.
const Squeezed = struct {
    session: *HostSession,
    hits: *usize,

    pub fn handle(self: *Squeezed, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        _ = turn;
        if (!msg.is("answer")) return error.NoSuchMethod;
        self.hits.* += 1;
        self.session.served.port.peer.outbound_budget = 0;
        return .{ .integer = 7 };
    }
};

test "core host: a reply refused at the waterline is sent once the queue drains" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x3a)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var host = test_host.init(allocator, @as([32]u8, @splat(0x3b)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const pair = try openPair(allocator, &client, &host, "127.0.0.1:7096", &dials);

    var hits: usize = 0;
    _ = try pair.b.served.publish(&host.vat, "squeezed", Squeezed, .{ .session = pair.b, .hits = &hits });
    var fetched = promise_capture.CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "squeezed"), .{ .ctx = &fetched, .func = promise_capture.CapturedRef.record });
    try pumpToQuiescence(allocator, &.{ &client, &host }, &.{pair}, &dials);
    const squeezed = try fetched.require();
    const open_budget = pair.b.served.port.peer.outbound_budget;

    var answer = promise_capture.CapturedInt{};
    try client.vowOn(
        try client.send(pair.a, squeezed, .{ .verb = "answer", .args = &.{} }),
        .{ .ctx = &answer, .func = promise_capture.CapturedInt.record },
    );
    var call = (try pair.a.takeOutbound()) orelse return error.MissingCall;
    defer call.deinit();
    host.feed(pair.b, call.view()) catch |err| switch (err) {
        error.OutboundBackpressure => {},
        else => return err,
    };
    try std.testing.expectEqual(@as(usize, 1), hits);
    try std.testing.expect(pair.b.wireLive());

    pair.b.served.port.peer.outbound_budget = open_budget;
    try pumpToQuiescence(allocator, &.{ &client, &host }, &.{pair}, &dials);
    try std.testing.expectEqual(@as(usize, 1), hits);
    try std.testing.expectEqual(@as(?i64, 7), answer.value);
}
