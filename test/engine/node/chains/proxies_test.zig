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
