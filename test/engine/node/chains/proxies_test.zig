//! Promise proxies chained per home session, and their recipients chained per
//! recipient session: a close retires only its own proxies and recipients,
//! and every removal, swap, and merge leaves every other chain resolvable.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const support = @import("support.zig");
const expectChainIsFilter = support.expectChainIsFilter;
const HomeKey = @FieldType(@FieldType(Node, "promise_proxies").KV, "key");

fn homeKey(home: engine.PeerHandle, wire_pos: ?u64) HomeKey {
    return .{ .home = home, .wire_pos = wire_pos.? };
}

const Proxy = @FieldType(@FieldType(Node, "promise_proxies").KV, "value");
const Recipient = @typeInfo(@FieldType(@FieldType(Proxy, "recipients"), "items")).pointer.child;

/// Walk `peer`'s recipient chain and require it to hold exactly the
/// recipients that are `peer`, across every proxy.
fn recipientChain(node: *Node, peer: engine.PeerHandle) !usize {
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

/// Project the promise at `wire_pos` on `home` to `recipient` through the
/// proxy an earlier `project` opened.
/// The one proxy row `node` holds.
fn onlyProxy(node: *Node) *Proxy {
    std.debug.assert(node.promise_proxies.count() == 1);
    var proxies = node.promise_proxies.valueIterator();
    return proxies.next().?;
}

fn join(node: *Node, home: engine.PeerHandle, recipient: engine.PeerHandle, wire_pos: u64) !void {
    const route = try node.enrollForeign(home, model.FarRef.promise(wire_pos));
    _ = (try node.proxyForeignPromiseFulfill(recipient, route.routed.id)).?;
}

fn homedOn(key: anytype, _: anytype, peer: engine.PeerHandle) bool {
    return key.home == peer;
}

fn proxyChain(node: *Node, home: engine.PeerHandle) !usize {
    return expectChainIsFilter(node, home, "proxy_homes", &node.promise_proxies, homeKey, homedOn);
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

test "a recipient's close removes exactly its recipients and the proxy with its last" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc1)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const first = try node.registerPeer(.{});
    const twice = try node.registerPeer(.{});
    const last = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xc2)));
    defer counterpart.deinit();

    // The list is first, twice, last, twice: closing `twice` pops the tail,
    // then swaps `last` into the gap it leaves in the middle.
    _ = try project(&node, home, first, 4);
    for ([_]engine.PeerHandle{ twice, last, twice }) |recipient| try join(&node, home, recipient, 4);
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, first));
    try std.testing.expectEqual(@as(usize, 2), try recipientChain(&node, twice));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, last));

    node.peer(twice).?.closeSession();
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(&node, twice));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, first));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, last));
    node.removePeer(twice);

    node.peer(first).?.closeSession();
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, last));
    node.peer(last).?.closeSession();
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(&node, last));
    try std.testing.expectEqual(@as(usize, 0), try proxyChain(&node, home));
}

test "a fire ends every recipient and leaves every chain without them" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc3)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const recipient = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xc4)));
    defer counterpart.deinit();

    // The staying proxy's recipients thread both chains past the fired one's.
    const fired = try project(&node, home, recipient, 4);
    _ = try project(&node, home, other, 5);
    try join(&node, home, other, 4);
    try join(&node, home, recipient, 5);
    try join(&node, home, recipient, 4);
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 2), try recipientChain(&node, other));

    try std.testing.expect(node.breakProxyListenerFire(home, fired));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, other));
}

test "a withdraw from the middle of a list re-keys the recipient its swap moves" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc5)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const sender = try node.registerPeer(.{});
    const before = try node.registerPeer(.{});
    const after = try node.registerPeer(.{});
    var counterparts: [2]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ home, sender }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xc6 + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    try node.peer(home).?.session_state.registerImport(.from(4));
    const promise = try node.enrollForeign(home, model.FarRef.promise(4));
    _ = (try node.proxyForeignPromiseFulfill(before, promise.routed.id)).?;
    const peer = node.peer(sender).?;
    try peer.session_state.registerImport(.from(2));
    peer.openProvisional();
    try peer.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = &.{.{ .reference = promise }} } });
    _ = (try node.proxyForeignPromiseFulfill(after, promise.routed.id)).?;
    try std.testing.expectEqual(@as(usize, 3), onlyProxy(&node).recipients.items.len);

    const Ignore = struct {
        fn retracted(_: *anyopaque, _: engine.OutboundAnswerTarget) void {}
    };
    var context: u8 = 0;
    peer.retractProvisional(&context, Ignore.retracted);
    const proxy = onlyProxy(&node);
    try std.testing.expectEqual(@as(usize, 2), proxy.recipients.items.len);
    try std.testing.expectEqual(after, proxy.recipients.items[1].peer);
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(&node, sender));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, before));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, after));
}

test "a shortening merge re-keys every moved recipient onto its target" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc8)));
    defer node.deinit();

    const home = try node.registerPeer(.{ .captp_version = .next });
    const one = try node.registerPeer(.{});
    const two = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xc9)));
    defer counterpart.deinit();
    const home_peer = node.peer(home).?;

    // The source holds one, two and the target holds two, so each chain
    // threads both rows before the merge.
    const source: u64 = 4;
    const target: u64 = 6;
    var source_shortening: model.ExportPosition = undefined;
    for ([_]u64{ target, source }) |position| {
        try home_peer.session_state.registerImport(.from(position));
        if (position == source) source_shortening = home_peer.session_state.exports.nextPosition();
        try engine.listen.ensureShorteningListener(home_peer, .from(position));
    }
    try join(&node, home, two, target);
    try join(&node, home, one, source);
    try join(&node, home, two, source);
    while ((try home_peer.step()) != .idle) {}
    while (home_peer.takeOutbound()) |frame| {
        var taken = frame;
        taken.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), try recipientChain(&node, two));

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
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 3), onlyProxy(&node).recipients.items.len);
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, one));
    try std.testing.expectEqual(@as(usize, 2), try recipientChain(&node, two));
}

test "a close of a session that is both a home and a recipient drains both chains" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xca)));
    defer node.deinit();

    // A session is never a recipient of its own proxy (`foreignPromiseFulfill`
    // and the Passable walk keep a same-session promise local), so `both`
    // homes one proxy and receives another.
    const both = try node.registerPeer(.{});
    const home = try node.registerPeer(.{});
    const recipient = try node.registerPeer(.{});
    var counterparts: [2]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ both, home }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xcb + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    _ = try project(&node, both, recipient, 4);
    _ = try project(&node, home, both, 4);
    try join(&node, home, recipient, 4);
    try join(&node, both, home, 4);
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, both));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, home));

    node.peer(both).?.closeSession();
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(&node, both));
    try std.testing.expectEqual(@as(usize, 0), try proxyChain(&node, both));
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(&node, home));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, recipient));
    node.removePeer(both);
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(&node, home));
}

test "a withdraw that empties a committed proxy removes it and its home listener" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xcd)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const sender = try node.registerPeer(.{});
    const before = try node.registerPeer(.{});
    var counterparts: [2]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ home, sender }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xce + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    // A committed recipient opens the proxy, a provisional one joins, and the
    // committed one's close leaves only the provisional one.
    const listener = try project(&node, home, before, 4);
    const promise = try node.enrollForeign(home, model.FarRef.promise(4));
    const peer = node.peer(sender).?;
    try peer.session_state.registerImport(.from(2));
    peer.openProvisional();
    try peer.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = &.{.{ .reference = promise }} } });
    node.peer(before).?.closeSession();
    try std.testing.expectEqual(@as(usize, 1), onlyProxy(&node).recipients.items.len);

    const Ignore = struct {
        fn retracted(_: *anyopaque, _: engine.OutboundAnswerTarget) void {}
    };
    var context: u8 = 0;
    peer.retractProvisional(&context, Ignore.retracted);
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try proxyChain(&node, home));
    // A later fire names no proxy listener, so the Host passes it on as an
    // ordinary deliver.
    try std.testing.expect(!node.isProxyHomeListener(home, listener));
    try std.testing.expect(!node.breakProxyListenerFire(home, listener));
}

test "a fire whose resolution mentions its own promise parks a new proxy instead of growing its list" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xd1)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const first = try node.registerPeer(.{});
    const second = try node.registerPeer(.{});
    var counterparts: [3]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ home, first, second }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xd2 + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const listener = try project(&node, home, first, 4);
    try join(&node, home, second, 4);
    var turn: usize = 0;
    while (onlyProxy(&node).recipients.items.len != onlyProxy(&node).recipients.capacity) : (turn += 1)
        try join(&node, home, if (turn % 2 == 0) first else second, 4);
    const before = onlyProxy(&node).recipients.items.len;
    try std.testing.expectEqual(@as(usize, 2), before);
    const promise = try node.enrollForeign(home, model.FarRef.promise(4));
    // The fire takes the settled proxy out before staging, so the mention
    // finds no proxy and parks a new one, as a later message's would.
    const mention = try allocator.alloc(model.Argument, 1);
    mention[0] = .{ .reference = promise };
    try std.testing.expect(node.consumeProjectedProxyListenerFire(home, listener, .{ .fulfill = .{ .list = mention } }));
    try std.testing.expect(!node.isProxyHomeListener(home, listener));
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 2), onlyProxy(&node).recipients.items.len);
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, first));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, second));
}
