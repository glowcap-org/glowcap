//! A finishing Host waits for a settlement parked on a partner's outbound
//! pressure, so the close never drops work the Host already owes.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const pressure_support = @import("../../support/pressure.zig");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;

const engine = glowcap.ocapn.engine;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

const harness = @import("harness.zig");
const frame_cap = harness.frame_cap;
const ParkedDial = harness.ParkedDial;
const drainActions = harness.drainActions;
const pumpToQuiescence = harness.pumpToQuiescence;
const CapturedRef = harness.CapturedRef;
const CapturedString = harness.CapturedString;
const openPair = harness.openPair;

/// Defers its answer and records the resolver and the wire answer it owes.
const Deferring = struct {
    host: *Host,
    session: *HostSession,
    out_resolver: *u64,
    out_answer: *?engine.AnswerTarget,

    pub fn handle(self: *Deferring, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        if (!msg.is("work")) return error.NoSuchMethod;
        self.out_answer.* = turn.origin.served;
        self.out_resolver.* = try self.host.deferTurn(self.session, turn);
        return .{ .void = {} };
    }
};

test "a finishing Host stays open while a settlement is parked on a partner's pressure" {
    try finishOverParkedSettlement(.host);
}

test "a finishing session stays open while a settlement is parked on its partner's pressure" {
    try finishOverParkedSettlement(.session);
}

fn finishOverParkedSettlement(scope: enum { host, session }) !void {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x4c)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x4d)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try openPair(allocator, &client, &server, "127.0.0.1:7842", &dials);

    var resolver: u64 = 0;
    var answer: ?engine.AnswerTarget = null;
    _ = try pair.b.served.publish(&server.vat, "worker", Deferring, .{ .host = &server, .session = pair.b, .out_resolver = &resolver, .out_answer = &answer });
    var worker = CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &worker, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    var reply = CapturedString{};
    try client.vowOn(
        try client.send(pair.a, try worker.require(), .{ .verb = "work", .args = &.{} }),
        .{ .ctx = &reply, .func = CapturedString.record },
    );
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(resolver != 0);

    // A break the router owes this partner parks on its full outbound. The
    // worker then settles, so only the parked row is left to hold the close.
    const held = try pressure_support.hold(pair.b.served.port.peer);
    try server.node.actions.queue.reserve(allocator, 1);
    server.node.actions.queue.pushReserved(.{ .fail = .{
        .dest = .{ .served_answer = .{ .recipient_peer = pair.b.peer_handle, .answer = answer.? } },
        .reason = engine.Node.FailureReason.borrowed(.{}, "exporter gone"),
    } });
    try drainUnderPressure(allocator, &server, &dials);
    try std.testing.expectEqual(@as(usize, 1), server.parked_node_actions.count());
    try server.resolverFulfill(resolver, .{ .string = "computed" });

    switch (scope) {
        .host => server.beginClose(.{ .finish = .unbounded }, 0),
        .session => try server.beginSessionClose(pair.b, .{ .finish = .unbounded }, 0),
    }
    try drainUnderPressure(allocator, &server, &dials);
    switch (scope) {
        .host => try std.testing.expectEqual(Host.LifecyclePhase.finishing, server.lifecyclePhase()),
        .session => try std.testing.expectEqual(.finishing, pair.b.lifecyclePhase()),
    }

    // Once the partner reads, the parked row returns to the queue and the
    // close completes behind it.
    held.release();
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
    switch (scope) {
        .host => try std.testing.expect(server.lifecyclePhase() != .finishing),
        .session => try std.testing.expect(pair.b.lifecyclePhase() != .finishing),
    }
    try std.testing.expectEqualStrings("computed", reply.buf[0..reply.len]);
}

fn drainUnderPressure(allocator: std.mem.Allocator, host: *Host, dials: *std.ArrayList(ParkedDial)) !void {
    _ = drainActions(allocator, &.{host}, dials) catch |err| switch (err) {
        error.OutboundBackpressure => {},
        else => return err,
    };
}
