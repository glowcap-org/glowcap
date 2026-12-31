//! A visit belongs to one Peer registration and leaves with it.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const Node = engine.Node;

test "a visit request never allocates, queues a peer once, and leaves with it" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var node = Node.init(failing.allocator(), @splat(0x1c));
    defer node.deinit();
    // More peers than the smallest list growth seats by itself.
    var ids: [40]engine.PeerHandle = undefined;
    for (&ids) |*id| id.* = try node.registerPeer(.{});

    // No memory is left from here on, as when a Peer closes itself for want of it.
    failing.fail_index = failing.alloc_index;
    for (0..3) |_| for (ids) |id| node.peer(id).?.requestVisit();
    for (ids) |id| node.peer(id).?.closeSession();
    // Repeated requests preserve FIFO order even when the driver never
    // drains the queue. The one row taken goes to the back each turn.
    for (0..1000) |i| {
        try std.testing.expectEqual(ids[i % ids.len], node.takeVisit().?);
        for (ids) |id| node.peer(id).?.requestVisit();
        try std.testing.expectEqual(ids.len, node.visits.count());
    }

    // With no driver at all, a removed peer still takes its row along.
    for (ids, 1..) |id, removed| {
        node.removePeer(id);
        try std.testing.expectEqual(ids.len - removed, node.visits.count());
    }
    try std.testing.expect(!node.hasVisit());
    try std.testing.expect(!failing.has_induced_failure);
}

test "removing an adopted peer leaves its session as the owner had it" {
    var node = Node.init(std.testing.allocator, @splat(0x1d));
    defer node.deinit();
    var adopted = engine.Peer.initNegotiating(std.testing.allocator);
    defer adopted.deinit();
    node.removePeer(try node.registerPeerOver(&adopted));
    try std.testing.expect(!adopted.sessionIsClosed());
}

test "a pending visit belongs to the registration, even when its Node goes away" {
    var adopted = engine.Peer.initNegotiating(std.testing.allocator);
    defer adopted.deinit();
    {
        var node = Node.init(std.testing.allocator, @splat(0x1d));
        defer node.deinit();
        _ = try node.registerPeerOver(&adopted);
        adopted.requestVisit();
        try std.testing.expect(node.hasVisit());
    }
    var next = Node.init(std.testing.allocator, @splat(0x1e));
    defer next.deinit();
    const id = try next.registerPeerOver(&adopted);
    try std.testing.expect(!next.hasVisit());
    adopted.requestVisit();
    try std.testing.expectEqual(@as(?engine.PeerHandle, id), next.takeVisit());
    try std.testing.expect(!next.hasVisit());
}

test "one pinned Peer can have only one registration and one driver" {
    var peer = engine.Peer.initNegotiating(std.testing.allocator);
    defer peer.deinit();
    var first = Node.init(std.testing.allocator, @splat(0x1f));
    defer first.deinit();
    var other = Node.init(std.testing.allocator, @splat(0x20));
    defer other.deinit();

    const id = try first.registerPeerOver(&peer);
    const base = peer.session_state.exports.base;
    peer.requestVisit();
    for ([_]*Node{ &first, &other }) |target| {
        try std.testing.expectError(error.PeerAlreadyRegistered, target.registerPeerOver(&peer));
        try std.testing.expectEqual(base, peer.session_state.exports.base);
        try std.testing.expect(peer.node_services.get().?.node == &first);
    }
    try std.testing.expectEqual(id, first.takeVisit().?);
    peer.requestVisit();
    first.removePeer(id);
    try std.testing.expect(!first.hasVisit());

    const next = try other.registerPeerOver(&peer);
    peer.requestVisit();
    try std.testing.expectEqual(next, other.takeVisit().?);
    try std.testing.expect(!other.hasVisit());
}
