//! Route rows chained per session: a close removes the closing session's
//! routes and leaves every other session's chain whole, and each single-route
//! removal closes its gap.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const support = @import("support.zig");
const expectChainIsFilter = support.expectChainIsFilter;

fn namesHome(_: model.CapabilityRouteId, row: anytype, peer: engine.PeerHandle) bool {
    return row.route.peer_handle == peer;
}

fn foreignChain(node: *Node, peer: engine.PeerHandle) !usize {
    return expectChainIsFilter(node, peer, "foreign_routes", &node.foreign_imports, support.wholeKey, namesHome);
}

fn redeemedChain(node: *Node, peer: engine.PeerHandle) !usize {
    return expectChainIsFilter(node, peer, "redeemed_routes", &node.redeemed, support.wholeKey, namesHome);
}

fn enroll(node: *Node, home: engine.PeerHandle, position: u64) !model.CapabilityRouteId {
    try node.peer(home).?.session_state.registerImport(.from(position));
    return (try node.enrollForeign(home, model.FarRef.object(position))).routed.id;
}

fn release(node: *Node, home: engine.PeerHandle, position: u64, route: model.CapabilityRouteId) void {
    node.peer(home).?.session_state.releaseImportRetain(.from(position));
    node.retireReleasedRoute(route);
}

test "closing a session removes its foreign routes and keeps another session's chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc1)));
    defer node.deinit();

    const closing = try node.registerPeer(.{});
    const staying = try node.registerPeer(.{});
    // Enroll alternately, so each chain threads past the other's rows.
    for (0..4) |i| {
        _ = try enroll(&node, closing, 10 + i);
        if (i < 3) _ = try enroll(&node, staying, 20 + i);
    }
    try std.testing.expectEqual(@as(usize, 4), try foreignChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 3), try foreignChain(&node, staying));

    node.removePeer(closing);
    try std.testing.expectEqual(@as(usize, 3), node.foreign_imports.count());
    try std.testing.expectEqual(@as(usize, 3), try foreignChain(&node, staying));
    // A second removal finds nothing left to drain.
    node.removePeer(closing);
    try std.testing.expectEqual(@as(usize, 3), try foreignChain(&node, staying));
}

test "each foreign route removal unlinks the head, a middle row, and the tail" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc2)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    var routes: [5]model.CapabilityRouteId = undefined;
    for (&routes, 0..) |*route, i| {
        route.* = try enroll(&node, home, 30 + i);
        _ = try enroll(&node, other, 40 + i);
    }
    try std.testing.expectEqual(@as(usize, 5), try foreignChain(&node, home));

    // An abandoned enrollment is the head it just became.
    const position = model.ImportPosition.from(50);
    try node.peer(home).?.session_state.registerImport(position);
    const prepared = try node.prepareForeignEnrollment(home, model.FarRef.object(position.int()));
    try std.testing.expectEqual(@as(usize, 6), try foreignChain(&node, home));
    node.abandonForeignEnrollment(prepared.abandon.?);
    try std.testing.expectEqual(@as(usize, 5), try foreignChain(&node, home));

    release(&node, home, 32, routes[2]); // middle
    try std.testing.expectEqual(@as(usize, 4), try foreignChain(&node, home));
    release(&node, home, 30, routes[0]); // tail
    try std.testing.expectEqual(@as(usize, 3), try foreignChain(&node, home));
    release(&node, home, 34, routes[4]); // head
    try std.testing.expectEqual(@as(usize, 2), try foreignChain(&node, home));
    try std.testing.expectEqual(@as(usize, 5), try foreignChain(&node, other));
}

test "route chains survive the table growing past several rehashes" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc3)));
    defer node.deinit();

    const first = try node.registerPeer(.{});
    const second = try node.registerPeer(.{});
    const count = 300;
    var routes: [count]model.CapabilityRouteId = undefined;
    for (&routes, 0..) |*route, i| {
        const home = if (i % 2 == 0) first else second;
        route.* = try enroll(&node, home, 100 + i);
    }
    try std.testing.expectEqual(@as(usize, count / 2), try foreignChain(&node, first));
    try std.testing.expectEqual(@as(usize, count / 2), try foreignChain(&node, second));

    var released: usize = 0;
    for (routes, 0..) |route, i| {
        if (i % 3 != 0) continue;
        release(&node, if (i % 2 == 0) first else second, 100 + i, route);
        released += 1;
    }
    try std.testing.expectEqual(count - released, (try foreignChain(&node, first)) + (try foreignChain(&node, second)));

    node.removePeer(second);
    const left = try foreignChain(&node, first);
    try std.testing.expectEqual(left, node.foreign_imports.count());
}

test "redeemed routes chain on their exporter and leave with its close" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc4)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(exporter).?, @as([crypto.seed_bytes]u8, @splat(0xc5)));
    defer counterpart.deinit();

    const locators = [_][]const u8{ "ocapn://127.0.0.1%3A9161.tcp", "ocapn://127.0.0.1%3A9162.tcp", "ocapn://127.0.0.1%3A9163.tcp" };
    var routes: [locators.len]model.CapabilityRouteId = undefined;
    for (&routes, locators, 0..) |*route, locator, i| {
        route.* = try harness.mintRedeemedRoute(&node, recipient, exporter, 70 + i, 40 + i, locator);
    }
    try std.testing.expectEqual(@as(usize, 3), try redeemedChain(&node, exporter));
    try std.testing.expectEqual(@as(usize, 0), try redeemedChain(&node, recipient));

    // A Host lift consumes the middle route.
    try std.testing.expect(node.consumeRedeemedRoute(routes[1]));
    try std.testing.expectEqual(@as(usize, 2), try redeemedChain(&node, exporter));
    // A release retires the new middle route.
    _ = try harness.mintRedeemedRoute(&node, recipient, exporter, 73, 43, "ocapn://127.0.0.1%3A9164.tcp");
    node.retireReleasedRoute(routes[2]);
    try std.testing.expect(node.redeemed.getPtr(routes[2]) == null);
    try std.testing.expectEqual(@as(usize, 2), try redeemedChain(&node, exporter));

    node.removePeer(exporter);
    try std.testing.expectEqual(@as(usize, 0), node.redeemed.count());
}

test "a reused peer row chains only its new session's routes" {
    // A stale handle reaching a chain is unreachable, which no test can
    // expect, so this pins the conditions that keep it out of reach.
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xc6)));
    defer node.deinit();

    const removed = try node.registerPeer(.{});
    for (0..3) |i| _ = try enroll(&node, removed, 60 + i);
    node.removePeer(removed);
    try std.testing.expect(node.removing == null);

    const reused = try node.registerPeer(.{});
    const handle_table = glowcap.foundation.handle_table;
    try std.testing.expectEqual(handle_table.index(removed), handle_table.index(reused));
    try std.testing.expect(node.peers.getPtr(removed) == null);
    try std.testing.expectEqual(@as(usize, 0), try foreignChain(&node, reused));
    _ = try enroll(&node, reused, 70);
    try std.testing.expectEqual(@as(usize, 1), try foreignChain(&node, reused));
    try std.testing.expectEqual(@as(usize, 1), node.foreign_imports.count());
}
