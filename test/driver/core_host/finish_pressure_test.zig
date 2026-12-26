//! A settlement parked on a partner's outbound pressure is work the Host
//! owes. A finishing Host waits for it, and it returns when the pressure
//! clears, whether or not a frame was taken.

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

test "a parked settlement returns when the pressure clears with no frame to take" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;

    // The charge falls without the embedder taking a byte, so the relief
    // alone must bring the parked row back.
    scene.held.release();
    try drainUnderPressure(scene.allocator, server, &scene.dials);
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
    try scene.pump();
    try std.testing.expect(scene.reply.broken);
}

test "a parked settlement returns after its partner fills again before the pump runs" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;

    // The first relief is spent on a pump that finds the session full again.
    scene.held.release();
    scene.held = try pressure_support.hold(scene.pair.b.served.port.peer);
    try drainUnderPressure(scene.allocator, server, &scene.dials);
    try std.testing.expectEqual(@as(usize, 1), server.parked_node_actions.count());

    scene.held.release();
    try drainUnderPressure(scene.allocator, server, &scene.dials);
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
}

test "a parked settlement returns to the queue when its session is canceled" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;

    try server.beginSessionClose(scene.pair.b, .cancel, 0);
    try drainUnderPressure(scene.allocator, server, &scene.dials);
    try std.testing.expect(server.sessions.get(scene.pair.b.peer_handle) != null);
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
    scene.held.release();
}

/// A server whose break for one deferred answer is parked on its partner's
/// full outbound.
const Scene = struct {
    allocator: std.mem.Allocator,
    client: Host,
    server: Host,
    dials: std.ArrayList(ParkedDial),
    pair: harness.Pair,
    resolver: u64,
    answer: ?engine.AnswerTarget,
    worker: CapturedRef,
    reply: CapturedString,
    held: pressure_support.Hold,

    fn init(self: *Scene) !void {
        const allocator = std.testing.allocator;
        self.allocator = allocator;
        self.client = test_host.init(allocator, @as([32]u8, @splat(0x4c)), Host.Options.init(.unchecked, frame_cap));
        errdefer self.client.deinit();
        self.server = test_host.init(allocator, @as([32]u8, @splat(0x4d)), Host.Options.init(.unchecked, frame_cap));
        errdefer self.server.deinit();
        self.dials = .empty;
        errdefer harness.deinitParked(allocator, &self.dials);
        self.pair = try openPair(allocator, &self.client, &self.server, "127.0.0.1:7842", &self.dials);
        const client = &self.client;
        const server = &self.server;
        const pair = self.pair;

        self.resolver = 0;
        self.answer = null;
        _ = try pair.b.served.publish(&server.vat, "worker", Deferring, .{ .host = server, .session = pair.b, .out_resolver = &self.resolver, .out_answer = &self.answer });
        self.worker = .{};
        try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &self.worker, .func = CapturedRef.record });
        try self.pump();
        self.reply = .{};
        try client.vowOn(
            try client.send(pair.a, try self.worker.require(), .{ .verb = "work", .args = &.{} }),
            .{ .ctx = &self.reply, .func = CapturedString.record },
        );
        try self.pump();
        try std.testing.expect(self.resolver != 0);

        self.held = try pressure_support.hold(pair.b.served.port.peer);
        try server.node.actions.queue.reserve(allocator, 1);
        server.node.actions.queue.pushReserved(.{ .fail = .{
            .dest = .{ .served_answer = .{ .recipient_peer = pair.b.peer_handle, .answer = self.answer.? } },
            .reason = engine.Node.FailureReason.borrowed(.{}, "exporter gone"),
        } });
        try drainUnderPressure(allocator, server, &self.dials);
        try std.testing.expectEqual(@as(usize, 1), server.parked_node_actions.count());
    }

    fn deinit(self: *Scene) void {
        harness.deinitParked(self.allocator, &self.dials);
        self.server.deinit();
        self.client.deinit();
    }

    fn pump(self: *Scene) !void {
        try pumpToQuiescence(self.allocator, &.{ &self.client, &self.server }, &.{self.pair}, &self.dials);
    }
};

fn finishOverParkedSettlement(scope: enum { host, session }) !void {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;
    const pair = scene.pair;

    // The worker settles, so only the parked row is left to hold the close.
    try server.resolverFulfill(scene.resolver, .{ .string = "computed" });
    switch (scope) {
        .host => server.beginClose(.{ .finish = .unbounded }, 0),
        .session => try server.beginSessionClose(pair.b, .{ .finish = .unbounded }, 0),
    }
    try drainUnderPressure(scene.allocator, server, &scene.dials);
    switch (scope) {
        .host => try std.testing.expectEqual(Host.LifecyclePhase.finishing, server.lifecyclePhase()),
        .session => try std.testing.expectEqual(.finishing, pair.b.lifecyclePhase()),
    }

    // Once the partner reads, the parked row returns to the queue and the
    // close completes behind it.
    scene.held.release();
    try scene.pump();
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
    switch (scope) {
        .host => try std.testing.expect(server.lifecyclePhase() != .finishing),
        .session => try std.testing.expect(pair.b.lifecyclePhase() != .finishing),
    }
    try std.testing.expectEqualStrings("computed", scene.reply.buf[0..scene.reply.len]);
}

fn drainUnderPressure(allocator: std.mem.Allocator, host: *Host, dials: *std.ArrayList(ParkedDial)) !void {
    _ = drainActions(allocator, &.{host}, dials) catch |err| switch (err) {
        error.OutboundBackpressure => {},
        else => return err,
    };
}
