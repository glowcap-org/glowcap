//! Promise proxies chained per home session, and their recipients chained per
//! recipient session: a close retires only its own proxies and recipients,
//! and every removal, swap, and merge leaves every other chain resolvable.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const support = @import("support.zig");
const proxy_support = @import("proxy_support.zig");
const expectChainIsFilter = support.expectChainIsFilter;
const homeKey = proxy_support.homeKey;
const recipientChain = proxy_support.recipientChain;
const onlyProxy = proxy_support.onlyProxy;
const join = proxy_support.join;
const project = proxy_support.project;

fn homedOn(key: anytype, _: anytype, peer: engine.PeerHandle) bool {
    return key.home == peer;
}

fn proxyChain(node: *Node, home: engine.PeerHandle) !usize {
    return expectChainIsFilter(node, home, "proxy_homes", &node.promise_proxies, homeKey, homedOn);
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

/// A home's queued row by what tells it apart: a deliver's answer or a
/// listen's listener, offset so the two never meet.
fn homeRowKey(row: engine.PendingOutbound) !u64 {
    switch (row.item) {
        .encoded => |sent| return (sent.answer orelse return error.TestUnexpectedResult).int(),
        .message => |message| if (message == .listen and message.listen.listener == .near)
            return (1 << 32) | message.listen.listener.near.export_position.int(),
        else => {},
    }
    return error.TestUnexpectedResult;
}

test "a retracted window withdraws its listen from behind the home's older rows" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xe5)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const recipient = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    var counterparts: [2]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ home, recipient }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xe6 + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const home_peer = node.peer(home).?;
    var promises: [2]model.Reference = undefined;
    for (&promises, 4..) |*promise, position| {
        try home_peer.session_state.registerImport(.from(position));
        promise.* = try node.enrollForeign(home, model.FarRef.promise(position));
    }
    // A deliver and another proxy's listen are queued on the home first.
    try home_peer.session_state.registerImport(.from(2));
    try home_peer.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = &.{}, .answer = .from(30) } });
    _ = (try node.proxyForeignPromiseFulfill(other, promises[0].routed.id)).?;
    var before: [2]u64 = undefined;
    try std.testing.expectEqual(before.len, home_peer.pending_send.pending().len);
    for (&before, home_peer.pending_send.pending()) |*key, row| key.* = try homeRowKey(row);

    const sender = node.peer(recipient).?;
    try sender.session_state.registerImport(.from(2));
    sender.openProvisional();
    try sender.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = &.{.{ .reference = promises[1] }} } });
    try std.testing.expectEqual(before.len + 1, home_peer.pending_send.pending().len);

    const Ignore = struct {
        fn retracted(_: *anyopaque, _: engine.OutboundAnswerTarget) void {}
    };
    var context: u8 = 0;
    sender.retractProvisional(&context, Ignore.retracted);
    try std.testing.expectEqual(before.len, home_peer.pending_send.pending().len);
    for (before, home_peer.pending_send.pending()) |key, row| try std.testing.expectEqual(key, try homeRowKey(row));
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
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

test "a shortening merge past the recipient cap moves every recipient and keeps the home session" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xd4)));
    defer node.deinit();

    const home = try node.registerPeer(.{ .captp_version = .next });
    const recipient = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xd5)));
    defer counterpart.deinit();
    const home_peer = node.peer(home).?;

    // The target is full and the source holds one more. Both were admitted
    // under the cap, and the home that links them did nothing to refuse.
    const source: u64 = 4;
    const target: u64 = 6;
    var source_shortening: model.ExportPosition = undefined;
    for ([_]u64{ target, source }) |position| {
        try home_peer.session_state.registerImport(.from(position));
        if (position == source) source_shortening = home_peer.session_state.exports.nextPosition();
        try engine.listen.ensureShorteningListener(home_peer, .from(position));
    }
    for (0..Node.max_proxy_recipients) |_| try join(&node, home, recipient, target);
    try std.testing.expectError(error.ProxyRecipientCapExceeded, join(&node, home, recipient, target));
    try join(&node, home, recipient, source);
    while ((try home_peer.step()) != .idle) {}
    while (home_peer.takeOutbound()) |frame| {
        var taken = frame;
        taken.deinit();
    }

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
    try std.testing.expect(home_peer.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(Node.max_proxy_recipients + 1, onlyProxy(&node).recipients.items.len);
    try std.testing.expectEqual(Node.max_proxy_recipients + 1, try recipientChain(&node, recipient));
    // The merged row is over the cap, so it admits no one new.
    try std.testing.expectError(error.ProxyRecipientCapExceeded, join(&node, home, recipient, target));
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
