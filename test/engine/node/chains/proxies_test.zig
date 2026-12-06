//! Promise proxies chained per home session: a home's close retires only its
//! own proxies, and a fire or a recipient's close that removes one proxy
//! closes its gap on another home's chain.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const expectChainIsFilter = @import("support.zig").expectChainIsFilter;

fn homedOn(key: anytype, _: anytype, peer: engine.PeerHandle) bool {
    return key.home == peer;
}

fn proxyChain(node: *Node, home: engine.PeerHandle) !usize {
    return expectChainIsFilter(&node.promise_proxies, node.peers.getPtr(home).?.chains.proxy_homes, home, homedOn);
}

/// Project the promise at `wire_pos` on `home` to `recipient` and return the
/// home listener the new proxy subscribed.
fn project(node: *Node, home: engine.PeerHandle, recipient: engine.PeerHandle, wire_pos: u64) !u64 {
    try node.peer(home).?.session_state.registerImport(.from(wire_pos));
    const route = try node.enrollForeign(home, model.FarRef.promise(wire_pos));
    _ = (try node.proxyForeignPromiseFulfill(recipient, route.routed.id)).?;
    try std.testing.expectEqual(engine.StepOutcome.progress, try node.peer(home).?.step());
    var frame = node.peer(home).?.takeOutbound().?;
    defer frame.deinit();
    const body = try codec.syrup.decodeBody(frame.view());
    try std.testing.expectEqual(home, node.nextAction().?.flush);
    return body.listen.listener.far.import_position.int();
}

test "a home's close retires only its proxies and each removal closes its gap" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xf1)));
    defer node.deinit();

    const closing = try node.registerPeer(.{});
    const staying = try node.registerPeer(.{});
    const recipient = try node.registerPeer(.{});
    const leaving = try node.registerPeer(.{});
    var closing_counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(closing).?, @as([crypto.seed_bytes]u8, @splat(0xf2)));
    defer closing_counterpart.deinit();
    var staying_counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(staying).?, @as([crypto.seed_bytes]u8, @splat(0xf3)));
    defer staying_counterpart.deinit();

    // Alternate homes, so each chain threads past the other's rows. The last
    // staying proxy, the chain's head, is the leaving recipient's only one.
    var listeners: [3]u64 = undefined;
    for (&listeners, 0..) |*listener, i| {
        _ = try project(&node, closing, recipient, 4 + i);
        listener.* = try project(&node, staying, recipient, 4 + i);
    }
    _ = try project(&node, staying, leaving, 7);
    try std.testing.expectEqual(@as(usize, 3), try proxyChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 4), try proxyChain(&node, staying));

    // A recipient's close removes the head through the recipient walk.
    node.peer(leaving).?.closeSession();
    try std.testing.expectEqual(@as(usize, 3), try proxyChain(&node, staying));
    try std.testing.expect(node.breakProxyListenerFire(staying, listeners[1])); // middle
    try std.testing.expectEqual(@as(usize, 2), try proxyChain(&node, staying));
    try std.testing.expect(node.breakProxyListenerFire(staying, listeners[0])); // tail
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(&node, staying));

    node.peer(closing).?.closeSession();
    try std.testing.expectEqual(@as(usize, 0), try proxyChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(&node, staying));
    // Removal after close, and a second removal, find nothing left to drain.
    node.removePeer(closing);
    node.removePeer(closing);
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(&node, staying));
    try std.testing.expect(node.breakProxyListenerFire(staying, listeners[2])); // last
    try std.testing.expectEqual(@as(usize, 0), try proxyChain(&node, staying));
}

test "removing a home without a close, and closing recipients, unlink only their proxies" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xf4)));
    defer node.deinit();

    const removed = try node.registerPeer(.{});
    const staying = try node.registerPeer(.{});
    const recipient = try node.registerPeer(.{});
    const middle = try node.registerPeer(.{});
    const tail = try node.registerPeer(.{});
    var counterparts: [2]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ removed, staying }, 0..) |*counterpart, home, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xf5 + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    // Each closing recipient is the sole recipient of one staying proxy.
    _ = try project(&node, staying, tail, 4);
    _ = try project(&node, removed, recipient, 4);
    _ = try project(&node, staying, recipient, 5);
    _ = try project(&node, staying, middle, 6);
    _ = try project(&node, removed, recipient, 5);
    _ = try project(&node, staying, recipient, 7);
    try std.testing.expectEqual(@as(usize, 4), try proxyChain(&node, staying));

    node.removePeer(removed);
    try std.testing.expectEqual(@as(usize, 4), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 4), try proxyChain(&node, staying));
    node.peer(middle).?.closeSession();
    try std.testing.expectEqual(@as(usize, 3), try proxyChain(&node, staying));
    node.peer(tail).?.closeSession();
    try std.testing.expectEqual(@as(usize, 2), try proxyChain(&node, staying));
}

test "a shortening merge takes its source proxy from the middle of its home's chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xf7)));
    defer node.deinit();

    const home = try node.registerPeer(.{ .captp_version = .next });
    const recipient = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xf8)));
    defer counterpart.deinit();
    const home_peer = node.peer(home).?;

    // The source is the middle of three proxies on the home's chain.
    const source: u64 = 4;
    const target: u64 = 6;
    var source_shortening: model.ExportPosition = undefined;
    for ([_]u64{ 2, source, target }) |position| {
        try home_peer.session_state.registerImport(.from(position));
        if (position == source) source_shortening = home_peer.session_state.exports.nextPosition();
        try engine.listen.ensureShorteningListener(home_peer, .from(position));
        const route = try node.enrollForeign(home, model.FarRef.promise(position));
        _ = (try node.proxyForeignPromiseFulfill(recipient, route.routed.id)).?;
    }
    while ((try home_peer.step()) != .idle) {}
    while (home_peer.takeOutbound()) |frame| {
        var taken = frame;
        taken.deinit();
    }
    try std.testing.expectEqual(@as(usize, 3), try proxyChain(&node, home));

    const shortening_args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .near = model.NearRef.promise(target) } },
    };
    var shortening = try codec.syrup.encodeMessageForProfile(allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(source_shortening.int()) },
        .args = &shortening_args,
    } });
    defer shortening.deinit();
    try home_peer.recvBorrowed(shortening.view());
    while ((try home_peer.step()) != .idle) {}
    try std.testing.expectEqual(@as(usize, 2), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 2), try proxyChain(&node, home));
}

test "a retracted window withdraws its proxy from the middle of its home's chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xf9)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const recipient = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    var counterparts: [2]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ home, recipient }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xfa + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    var promises: [3]model.Reference = undefined;
    for (&promises, 4..) |*promise, position| {
        try node.peer(home).?.session_state.registerImport(.from(position));
        promise.* = try node.enrollForeign(home, model.FarRef.promise(position));
    }
    // Nothing steps the home inside the window, so its queued listens stay.
    _ = (try node.proxyForeignPromiseFulfill(other, promises[0].routed.id)).?;
    const sender = node.peer(recipient).?;
    try sender.session_state.registerImport(.from(2));
    sender.openProvisional();
    try sender.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = &.{.{ .reference = promises[1] }} } });
    _ = (try node.proxyForeignPromiseFulfill(other, promises[2].routed.id)).?;
    try std.testing.expectEqual(@as(usize, 3), try proxyChain(&node, home));

    const Ignore = struct {
        fn retracted(_: *anyopaque, _: engine.OutboundAnswerTarget) void {}
    };
    var context: u8 = 0;
    sender.retractProvisional(&context, Ignore.retracted);
    try std.testing.expectEqual(@as(usize, 2), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 2), try proxyChain(&node, home));
}
