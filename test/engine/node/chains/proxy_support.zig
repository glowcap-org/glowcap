//! Promise-proxy fixtures for the chain tests: open a proxy from a home's
//! wire import, add recipients, fire its home listener through the home
//! session, and walk each recipient session's chain.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const Node = engine.Node;

const support = @import("support.zig");

pub const HomeKey = @FieldType(@FieldType(Node, "promise_proxies").KV, "key");
pub const Proxy = @FieldType(@FieldType(Node, "promise_proxies").KV, "value");
pub const Recipient = @typeInfo(@FieldType(@FieldType(Proxy, "recipients"), "items")).pointer.child;

pub fn homeKey(home: engine.PeerHandle, wire_pos: ?u64) HomeKey {
    return .{ .home = home, .wire_pos = wire_pos.? };
}

/// Walk `peer`'s recipient chain and require it to hold exactly the
/// recipients that are `peer`, across every proxy.
pub fn recipientChain(node: *Node, peer: engine.PeerHandle) !usize {
    const Context = struct {
        node: *Node,
        peer: engine.PeerHandle,

        pub fn links(self: @This(), key: anytype) ?*const @FieldType(Recipient, "chain") {
            const proxy = self.node.promise_proxies.getPtr(key.proxy) orelse return null;
            if (key.index >= proxy.recipients.items.len) return null;
            const recipient = &proxy.recipients.items[key.index];
            return if (recipient.peer == self.peer) &recipient.chain else null;
        }
    };
    const length = try support.walk(node, peer, "proxy_recipients", Context{ .node = node, .peer = peer });
    var named: usize = 0;
    var proxies = node.promise_proxies.valueIterator();
    while (proxies.next()) |proxy| for (proxy.recipients.items) |recipient| {
        if (recipient.peer == peer) named += 1;
    };
    try std.testing.expectEqual(named, length);
    return length;
}

/// The one proxy row `node` holds.
pub fn onlyProxy(node: *Node) *Proxy {
    std.debug.assert(node.promise_proxies.count() == 1);
    var proxies = node.promise_proxies.valueIterator();
    return proxies.next().?;
}

/// Project the promise at `wire_pos` on `home` to `recipient` through the
/// proxy an earlier `project` opened.
pub fn join(node: *Node, home: engine.PeerHandle, recipient: engine.PeerHandle, wire_pos: u64) !void {
    const route = try node.enrollForeign(home, model.FarRef.promise(wire_pos));
    _ = (try node.proxyForeignPromiseFulfill(recipient, route.routed.id)).?;
}

/// Project the promise at `wire_pos` on `home` to `recipient` and return the
/// home listener the new proxy subscribed. A `next` import arms its
/// shortening listener first, as the session does when the promise arrives.
pub fn project(node: *Node, home: engine.PeerHandle, recipient: engine.PeerHandle, wire_pos: u64) !u64 {
    const home_peer = node.peer(home).?;
    try home_peer.session_state.registerImport(.from(wire_pos));
    if (home_peer.session_state.captp_version == .next)
        try engine.listen.ensureShorteningListener(home_peer, .from(wire_pos));
    try join(node, home, recipient, wire_pos);
    try std.testing.expectEqual(home, node.nextAction().?.flush);
    return settlingListen(home_peer, wire_pos);
}

/// Drain `home_peer`'s outbound frames and return the listener of the one
/// settling listen among them, which must target `wire_pos`.
pub fn settlingListen(home_peer: *engine.Peer, wire_pos: u64) !u64 {
    var listener: ?u64 = null;
    while ((try home_peer.step()) != .idle) {}
    while (home_peer.takeOutbound()) |taken| {
        var frame = taken;
        defer frame.deinit();
        const body = try codec.syrup.decodeBodyForProfile(home_peer.session_state.captp_version, frame.view());
        if (body.listen.mode != .settling_only) continue;
        try std.testing.expect(listener == null);
        try std.testing.expectEqual(wire_pos, body.listen.target.near.export_position.int());
        listener = body.listen.listener.far.import_position.int();
    }
    return listener orelse error.TestExpectedSettlingListen;
}

/// Deliver the home's fire of `listener` to its session as the wire carries
/// `wire`, then consume `resolution`, the same value in Node identity, as the
/// Host does once it lifts the fire. Takes ownership of `resolution`.
pub fn fire(
    node: *Node,
    home: engine.PeerHandle,
    listener: u64,
    wire: model.Argument,
    resolution: model.Resolution,
) !bool {
    errdefer model.freeResolution(std.testing.allocator, resolution);
    try deliverFire(node, home, listener, wire);
    return node.consumeProjectedProxyListenerFire(home, listener, resolution);
}

/// Deliver the home's fire of `listener` to its session as the wire carries
/// `wire`, leaving the Node to consume it.
pub fn deliverFire(node: *Node, home: engine.PeerHandle, listener: u64, wire: model.Argument) !void {
    const home_peer = node.peer(home).?;
    const args = [_]model.Argument{ .{ .symbol = "fulfill" }, wire };
    var frame = try codec.syrup.encodeMessageForProfile(std.testing.allocator, home_peer.session_state.captp_version, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(listener) },
        .args = &args,
    } });
    defer frame.deinit();
    try home_peer.recvBorrowed(frame.view());
    var event = home_peer.pollEvent() orelse return error.TestExpectedFireEvent;
    event.deinit();
}
