//! A promise proxy and the wire position its home gave the promise: the
//! proxy's row follows the promise when it shortens, and its listener holds
//! the position, so a promise the home later puts at a position an earlier
//! one used gets a proxy and a listen of its own.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const session = glowcap.ocapn.session;
const crypto = glowcap.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const proxy_support = @import("proxy_support.zig");
const homeKey = proxy_support.homeKey;
const recipientChain = proxy_support.recipientChain;
const project = proxy_support.project;

/// The application releases its one retain on `position`.
fn release(peer: *engine.Peer, position: u64) !void {
    try peer.sendBorrowed(.{ .gc_export = .{ .positions = &.{position}, .deltas = &.{1} } });
}

/// Drain `peer`'s outbound frames and return how many retains on `position`
/// they release.
fn released(peer: *engine.Peer, position: u64) !u64 {
    var count: u64 = 0;
    while ((try peer.step()) != .idle) {}
    while (peer.takeOutbound()) |taken| {
        var frame = taken;
        defer frame.deinit();
        const body = try codec.syrup.decodeBodyForProfile(peer.session_state.captp_version, frame.view());
        if (body != .gc_export) continue;
        for (0..try body.gc_export.positions.len()) |i| {
            if (try body.gc_export.positions.at(i) == position) count += try body.gc_export.deltas.at(i);
        }
    }
    return count;
}

/// The one recipient of the proxy row at `wire_pos` on `home`.
fn onlyRecipient(node: *Node, home: engine.PeerHandle, wire_pos: u64) !engine.PeerHandle {
    const proxy = node.promise_proxies.getPtr(homeKey(home, wire_pos)) orelse return error.TestExpectedProxy;
    try std.testing.expectEqual(@as(usize, 1), proxy.recipients.items.len);
    return proxy.recipients.items[0].peer;
}

test "a shortened promise takes its proxy to its target and leaves its position to the next promise" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xd1)));
    defer node.deinit();

    const home = try node.registerPeer(.{ .captp_version = .next });
    const first = try node.registerPeer(.{});
    const second = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xd2)));
    defer counterpart.deinit();
    const home_peer = node.peer(home).?;
    const state = &home_peer.session_state;

    const source: u64 = 4;
    const target: u64 = 6;
    const shortening = state.exports.nextPosition();
    const first_listener = try project(&node, home, first, source);

    // The home shortens the promise to one no proxy names yet.
    var callback = try codec.syrup.encodeMessageForProfile(allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(shortening.int()) },
        .args = &.{ .{ .symbol = "fulfill" }, .{ .reference = .{ .near = model.NearRef.promise(target) } } },
    } });
    defer callback.deinit();
    try home_peer.recvBorrowed(callback.view());
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(first, try onlyRecipient(&node, home, target));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(&node, first));
    try std.testing.expect(node.isProxyHomeListener(home, first_listener));
    try std.testing.expect(state.imports.isHeld(.from(target)));

    // The source's release leaves, and the home puts a new promise there.
    try release(home_peer, source);
    try std.testing.expectEqual(@as(u64, 1), try released(home_peer, source));
    try std.testing.expect(!state.holdsImport(.from(source)));
    const second_listener = try project(&node, home, second, source);
    try std.testing.expect(second_listener != first_listener);
    try std.testing.expectEqual(@as(usize, 2), node.promise_proxies.count());
    try std.testing.expectEqual(first, try onlyRecipient(&node, home, target));
    try std.testing.expectEqual(second, try onlyRecipient(&node, home, source));

    // Each promise settles its own recipient.
    try std.testing.expect(node.breakProxyListenerFire(home, first_listener));
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(&node, first));
    try std.testing.expectEqual(second, try onlyRecipient(&node, home, source));
    try session.audit.check(state);
}

test "a V1.0 proxy's listener holds its promise's position until it is done" {
    const allocator = std.testing.allocator;
    const Ending = enum { fire, recipient_close };
    for ([_]Ending{ .fire, .recipient_close }) |ending| {
        var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xd3)));
        defer node.deinit();

        const home = try node.registerPeer(.{});
        const first = try node.registerPeer(.{});
        const second = try node.registerPeer(.{});
        var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xd4)));
        defer counterpart.deinit();
        const home_peer = node.peer(home).?;
        const state = &home_peer.session_state;

        const position: u64 = 5;
        const listener = try project(&node, home, first, position);
        try std.testing.expect(state.imports.isHeld(.from(position)));

        // The application's release waits behind the listener, so the home
        // still counts the position as held and cannot reuse it.
        try release(home_peer, position);
        try std.testing.expectEqual(@as(u64, 0), try released(home_peer, position));
        try std.testing.expect(state.holdsImport(.from(position)));
        try session.audit.check(state);

        switch (ending) {
            .fire => try std.testing.expect(node.breakProxyListenerFire(home, listener)),
            .recipient_close => node.peer(first).?.closeSession(),
        }
        try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
        try std.testing.expectEqual(@as(u64, 1), try released(home_peer, position));
        try std.testing.expect(!state.holdsImport(.from(position)));

        // The next promise at the position gets its own proxy and listen,
        // once the ended recipient's flush is off the queue.
        while (node.nextAction()) |_| {}
        const next_listener = try project(&node, home, second, position);
        try std.testing.expectEqual(second, try onlyRecipient(&node, home, position));
        try std.testing.expect(node.breakProxyListenerFire(home, next_listener));
        try session.audit.check(state);
    }
}

test "a home's close with a V1.0 proxy waiting and a held-back release leaks nothing" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xd5)));
    defer node.deinit();

    const home = try node.registerPeer(.{});
    const recipient = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(home).?, @as([crypto.seed_bytes]u8, @splat(0xd6)));
    defer counterpart.deinit();
    const home_peer = node.peer(home).?;

    _ = try project(&node, home, recipient, 5);
    try release(home_peer, 5);
    try std.testing.expectEqual(@as(u64, 0), try released(home_peer, 5));
    home_peer.closeSession();
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
}

test "a session torn down with a V1.0 Node listener waiting frees its hold" {
    var peer = engine.Peer.init(std.testing.allocator);
    defer peer.deinit();
    try peer.session_state.registerImport(.from(5));
    const listener = try peer.session_state.allocateExport();
    try peer.session_state.installNodeSettlingResolver(listener, .from(5));
    try std.testing.expect(peer.session_state.imports.isHeld(.from(5)));
}
