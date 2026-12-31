//! The byte-fed host under a `local_turn_budget`: the fan-out embedder's
//! amplification cap, with its attribution contract. A budget breach inside
//! the fed connection's own dispatch fails that feed (the embedder closes the
//! connection, the iroh loop's shipped posture). A breach discovered inside
//! the pump. When the fed connection's work flooded a sibling connection's
//! vat, that must not fail the fed verb or the fed connection. The flooded
//! sibling is condemned with a typed `resource_exhausted` abort and a `close`
//! action names it for the embedder, while the connection that fed the pump
//! keeps serving. Sans-io: hosts are wired by moving frames between
//! `takeOutbound` and `feed` by hand.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../support/core_host.zig");
const promise_capture = @import("../support/capture.zig");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const actors = glowcap.actors;
const driver = glowcap.driver;

const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

const frame_cap = 4096;
const budget: usize = 4;
/// One more turn than the budget admits, queued by a single inbound message.
const flood_turns: usize = budget + 2;

const EventServeOutOfMemory = struct {
    pub fn hook(ctx: ?*anyopaque, _: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
        const calls = @as(*usize, @ptrCast(@alignCast(ctx.?)));
        calls.* += 1;
        return error.OutOfMemory;
    }
};

test "event serve OOM condemns the consumed event instead of retrying it" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x0f)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var host = test_host.init(allocator, @as([32]u8, @splat(0x10)), .{
        .thread_policy = .unchecked,
        .limits = .{ .max_frame_bytes = frame_cap },
        .host_work_quantum = 1,
    });
    defer host.deinit();
    const pair = try openPair(&client, &host, "127.0.0.1:7099");

    _ = try pair.b.served.publish(&host.vat, "counter", Counter, .{});
    const target = try fetchRef(pair, "counter");
    var serve_attempts: usize = 0;
    pair.b.served.serve_options = .{
        .hook_ctx = &serve_attempts,
        .before_serve = EventServeOutOfMemory.hook,
    };

    try client.tell(pair.a, target, .{ .verb = "hit", .args = &.{} });
    var frame = (try pair.a.takeOutbound()) orelse return error.MissingDeliver;
    defer frame.deinit();
    try pair.b.served.port.peer.recvBorrowed(frame.view());

    // `flushSession` enters the finite Host pump. The event has already been
    // removed by pollEvent when the hook fails, so the Host must condemn it.
    try host.flushSession(pair.b);
    try std.testing.expectEqual(@as(usize, 1), serve_attempts);
    try std.testing.expect(!pair.b.served.port.peer.hasEvent());
    try std.testing.expect(pair.b.isTerminating());
    try std.testing.expectEqualStrings("EventServeOutOfMemory", pair.b.lastAbort().?.error_name);
    try std.testing.expectEqual(driver.core.SessionEnd.session, pair.b.transportVerdict(.ended, 0, &.{}).end);

    var saw_close = false;
    while (try host.nextAction()) |action| switch (action) {
        .close => |peer_handle| {
            try std.testing.expectEqual(pair.b.peer_handle, peer_handle);
            saw_close = true;
        },
        else => {},
    };
    try std.testing.expect(saw_close);
}

const Counter = support_actors.Counter;

/// A behavior whose one inbound `flood` queues more local turns than the
/// budget admits on its Port ingress, so the breach belongs to the fed
/// connection's own dispatch.
const SelfFlood = struct {
    amp: actors.Ref,
    pub fn handle(self: *SelfFlood, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        if (!msg.is("flood")) return error.NoSuchMethod;
        var i: usize = 0;
        while (i < flood_turns) : (i += 1) {
            try turn.tell(self.amp, .{ .verb = "hit", .args = &.{} });
        }
        return .{ .boolean = true };
    }
};

/// A behavior whose one inbound `flood` floods a *sibling* connection's ingress
/// through the host's enqueueing `tell` (legal under the callback latch).
const SiblingFlood = struct {
    host: *Host,
    sibling: *HostSession,
    target: model.Reference,
    pub fn handle(self: *SiblingFlood, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        _ = turn;
        if (!msg.is("flood")) return error.NoSuchMethod;
        var i: usize = 0;
        while (i < flood_turns) : (i += 1) {
            try self.host.tell(self.sibling, self.target, .{ .verb = "hit", .args = &.{} });
        }
        return .{ .boolean = true };
    }
};

const host_pair = @import("../support/host_pair.zig");
const support_actors = @import("../support/actors.zig");
const Pair = host_pair.Pair;
const pumpToQuiescence = host_pair.pumpToQuiescence;
const openPair = host_pair.openPair;

const CapturedRef = promise_capture.CapturedRef;
const CapturedInt = promise_capture.CapturedInt;

/// Fetch `name` over `pair` (client side `a`) and settle it to a far ref.
fn fetchRef(pair: Pair, name: []const u8) !model.Reference {
    var fetched = CapturedRef{};
    const vow = try pair.ah.fetch(pair.a, name);
    try pair.ah.vowOn(vow, .{ .ctx = &fetched, .func = CapturedRef.record });
    try pumpToQuiescence(&.{pair});
    return fetched.ref orelse error.FetchDidNotSettle;
}

test "a fed frame whose own dispatch amplifies past the budget fails that feed" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x0a)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x0b)), .{
        .thread_policy = .unchecked,
        .limits = .{ .max_frame_bytes = frame_cap },
        .local_turn_budget = budget,
    });
    defer server.deinit();

    const pair = try openPair(&client, &server, "127.0.0.1:7001");
    const amp = try pair.b.host.vat.spawn(Counter, .{});
    _ = try pair.b.served.publish(&pair.b.host.vat, "trigger", SelfFlood, .{ .amp = amp });

    const trigger = try fetchRef(pair, "trigger");
    _ = try client.send(pair.a, trigger, .{ .verb = "flood", .args = &.{} });

    // The flood deliver is the client's one queued frame; feeding it drives
    // the fed connection's own turns past the budget inside the latched
    // dispatch, which keeps the failDispatch semantics: the feed fails.
    var frame = (try pair.a.takeOutbound()) orelse return error.NoDeliverQueued;
    defer frame.deinit();
    try std.testing.expectError(
        error.LocalTurnLimitExceeded,
        server.feed(pair.b, frame.view()),
    );
}

test "a fed connection flooding a sibling condemns the sibling with a close action; the fed verb and connection survive" {
    const allocator = std.testing.allocator;
    var client_a = test_host.init(allocator, @as([32]u8, @splat(0x0a)), Host.Options.init(.unchecked, frame_cap));
    defer client_a.deinit();
    var client_b = test_host.init(allocator, @as([32]u8, @splat(0x0c)), Host.Options.init(.unchecked, frame_cap));
    defer client_b.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x0b)), .{
        .thread_policy = .unchecked,
        .limits = .{ .max_frame_bytes = frame_cap },
        .local_turn_budget = budget,
    });
    defer server.deinit();

    const pair_a = try openPair(&client_a, &server, "127.0.0.1:7001");
    const pair_b = try openPair(&client_b, &server, "127.0.0.1:7002");

    // The sibling's amplification target, and the fed connection's trigger
    // that floods it through the host's enqueueing `tell`.
    const amp = try pair_b.b.served.publish(&pair_b.b.host.vat, "amp", Counter, .{});
    _ = try pair_a.b.served.publish(&pair_a.b.host.vat, "trigger", SiblingFlood, .{
        .host = &server,
        .sibling = pair_b.b,
        .target = amp.nearRef(),
    });
    _ = try pair_a.b.served.publish(&pair_a.b.host.vat, "echo", Counter, .{});

    const trigger = try fetchRef(pair_a, "trigger");
    _ = try client_a.send(pair_a.a, trigger, .{ .verb = "flood", .args = &.{} });
    const condemned_ingress = pair_b.b.served.port.ingress;

    // Feed the flood by hand: the fed verb must SUCCEED, the breach belongs
    // to the sibling the flood landed on, not to the connection that fed it.
    var flood_frame = (try pair_a.a.takeOutbound()) orelse return error.NoDeliverQueued;
    defer flood_frame.deinit();
    try server.feed(pair_a.b, flood_frame.view());

    // Condemnation owns cleanup before the fallible abort/CLOSE notification:
    // the Port cannot enqueue and no queued ingress survives for an
    // embedder release to clean up later.
    try std.testing.expectError(
        actors.Error.UnknownIngress,
        server.vat.tellFromIngress(condemned_ingress, amp.ref, .{ .verb = "hit" }),
    );

    // The pump condemned the sibling and queued the embedder's close signal.
    var saw_close = false;
    while (try server.nextAction()) |action| {
        if (action == .close) {
            try std.testing.expect(action.close == pair_b.b.peer_handle);
            saw_close = true;
        }
    }
    try std.testing.expect(saw_close);
    // The close carries its cause, so the embedder can tell amplification
    // apart from an ordinary teardown.
    const cause = pair_b.b.served.port.peer.lastAbort() orelse return error.NoCauseRecorded;
    try std.testing.expectEqualStrings("LocalTurnLimitExceeded", cause.error_name);
    try std.testing.expectEqual(model.AbortKind.resource_exhausted, cause.kind.?);
    try std.testing.expectEqual(driver.core.SessionEnd.session, pair_b.b.transportVerdict(.ended, 0, &.{}).end);
    try std.testing.expectError(
        driver.core.HostError.SessionCondemned,
        server.fetch(pair_b.b, "amp"),
    );

    // The sibling's outbound carries the typed resource_exhausted abort;
    // its partner hears why it is being closed.
    var saw_abort = false;
    while (try pair_b.b.takeOutbound()) |frame_value| {
        var frame = frame_value;
        defer frame.deinit();
        // tolerant: the over-budget client is expected to refuse frames, and the abort info is asserted right after.
        client_b.feed(pair_b.a, frame.view()) catch {};
        if (pair_b.a.served.last_abort) |info| {
            try std.testing.expectEqual(model.AbortKind.resource_exhausted, info.kind);
            saw_abort = true;
        }
    }
    try std.testing.expect(saw_abort);

    // The fed connection still serves: an ordinary call settles after the
    // sibling's condemnation.
    const echo = try fetchRef(pair_a, "echo");
    var reply = CapturedInt{};
    const vow = try client_a.send(pair_a.a, echo, .{ .verb = "hit", .args = &.{} });
    try client_a.vowOn(vow, .{ .ctx = &reply, .func = CapturedInt.record });
    try pumpToQuiescence(&.{pair_a});
    try std.testing.expectEqual(@as(i64, 1), reply.value orelse return error.EchoDidNotSettle);
}
