//! The session worklist `Node.visits`: a request always finds its seat, and
//! what leaves the Node takes its row with it.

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
    for (0..3) |_| for (ids) |id| node.requestVisit(id);
    for (ids) |id| node.peer(id).?.closeSession();
    try std.testing.expectEqualSlices(engine.PeerHandle, &ids, node.visits.unpopped());

    // A driver that never empties the queue keeps every seat, past the point
    // where the popped prefix slides forward.
    for (0..1000) |_| {
        const visited = node.takeVisit().?;
        for (ids) |id| node.requestVisit(id);
        try std.testing.expectEqual(ids.len, node.visits.unpopped().len);
        try std.testing.expectEqual(visited, node.visits.unpopped()[ids.len - 1]);
    }

    // With no driver at all, a removed peer still takes its row along.
    for (ids, 1..) |id, removed| {
        node.removePeer(id);
        try std.testing.expectEqual(ids.len - removed, node.visits.unpopped().len);
        node.requestVisit(id);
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
