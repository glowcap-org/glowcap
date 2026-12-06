//! A proxy fire whose resolution mentions a promise of the same home. A home
//! that mentions a promise it already settled gets the ordinary admission of
//! that mention, in each profile, and a fire that mentions its own promise
//! gets the same. A fire whose whole value is its own promise is a cycle.
//! A recipient whose break its store refuses closes inside the walk that
//! breaks it, in a fire, its home's close, the Node's teardown, or the
//! cancellation of its batches, and the walk ends cleanly.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const projection_support = @import("../../../support/projection.zig");
const proxy_support = @import("proxy_support.zig");
const homeKey = proxy_support.homeKey;
const onlyProxy = proxy_support.onlyProxy;
const join = proxy_support.join;
const project = proxy_support.project;
const fire = proxy_support.fire;

/// One recipient's relayed answer, by its session and the export it holds.
const Relayed = struct {
    peer: engine.PeerHandle,
    answer: model.ExportPosition,

    fn of(recipient: proxy_support.Recipient) Relayed {
        return .{ .peer = recipient.peer, .answer = recipient.export_position };
    }
};

/// Fire `listener` with a list that names the home's promise at `wire_pos`.
fn fireNaming(node: *Node, home: engine.PeerHandle, listener: u64, wire_pos: u64) !bool {
    const promise = try node.enrollForeign(home, model.FarRef.promise(wire_pos));
    const mention = try std.testing.allocator.alloc(model.Argument, 1);
    mention[0] = .{ .reference = promise };
    const wire = [_]model.Argument{.{ .reference = .{ .near = model.NearRef.promise(wire_pos) } }};
    return fire(node, home, listener, .{ .list = &wire }, .{ .fulfill = .{ .list = mention } });
}

/// Each relayed answer after a fire whose value names the home's promise at
/// `wire_pos`, already settled. In v1_0 each answer holds a fresh promise,
/// and their one new proxy sends the home a listen. A next home already took
/// that promise's one settling listen, so admission refuses and each breaks.
fn expectMentionParkedOrBroken(node: *Node, home: engine.PeerHandle, wire_pos: u64, relayed: []const Relayed) !void {
    const home_peer = node.peer(home).?;
    if (home_peer.session_state.captp_version == .next)
        return expectBroken(node, home, relayed, escrowed_reason);
    for (relayed) |each| {
        const recipient = node.peer(each.peer).?;
        try std.testing.expect(recipient.sessionIsOpen());
        const resolution = projection_support.resolution(&recipient.session_state, each.answer).?;
        try std.testing.expectEqual(@as(usize, 1), resolution.fulfill.list.len);
        try std.testing.expectEqual(.promise, resolution.fulfill.list[0].reference.near.kind);
    }
    try std.testing.expect(home_peer.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    const proxy = node.promise_proxies.getPtr(homeKey(home, wire_pos)).?;
    try std.testing.expectEqual(relayed.len, proxy.recipients.items.len);
    _ = try proxy_support.settlingListen(home_peer, wire_pos);
}

/// The break each recipient escrowed at admission.
const escrowed_reason = "relayed promise could not be settled";

/// Each relayed answer is broken with `reason`, no proxy is left, and the
/// home, still open, has no listen to send.
fn expectBroken(node: *Node, home: engine.PeerHandle, relayed: []const Relayed, reason: []const u8) !void {
    for (relayed) |each| {
        const recipient = node.peer(each.peer).?;
        try std.testing.expect(recipient.sessionIsOpen());
        const resolution = projection_support.resolution(&recipient.session_state, each.answer).?;
        try std.testing.expectEqualStrings(reason, resolution.@"break".message);
    }
    const home_peer = node.peer(home).?;
    try std.testing.expect(home_peer.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(engine.StepOutcome.idle, try home_peer.step());
    try std.testing.expect(home_peer.takeOutbound() == null);
}

/// Register a home in `profile` and two recipients, and open each one's
/// session with its partner in `counterparts`.
fn openPeers(node: *Node, profile: model.CaptpVersion, counterparts: *[3]engine.Peer) ![3]engine.PeerHandle {
    const peers = [_]engine.PeerHandle{
        try node.registerPeer(.{ .captp_version = profile }),
        try node.registerPeer(.{}),
        try node.registerPeer(.{}),
    };
    try openSessions(node, peers, counterparts);
    return peers;
}

/// Open each registered peer's session with its partner in `counterparts`.
fn openSessions(node: *Node, peers: [3]engine.PeerHandle, counterparts: *[3]engine.Peer) !void {
    for (counterparts, peers, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(std.testing.allocator, node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xd6 + i))));
    }
}

/// A home settles its promise 4, then settles its promise 5 with a value that
/// mentions 4, relayed to another recipient.
fn expectLaterMention(profile: model.CaptpVersion) !void {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xd5)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, profile, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const settled = try project(&node, home, first, 4);
    const carrier = try project(&node, home, second, 5);
    const relayed = [_]Relayed{.of(node.promise_proxies.getPtr(homeKey(home, 5)).?.recipients.items[0])};
    const value = try std.testing.allocator.dupe(u8, "settled");
    try std.testing.expect(try fire(&node, home, settled, .{ .bytes = "settled" }, .{ .fulfill = .{ .bytes = value } }));
    try std.testing.expect(try fireNaming(&node, home, carrier, 4));
    try expectMentionParkedOrBroken(&node, home, 4, &relayed);
}

test "a later mention of a settled promise parks a new proxy in v1_0" {
    try expectLaterMention(.v1_0);
}

test "a later mention of a settled promise breaks its recipient in next, which listens once" {
    try expectLaterMention(.next);
}

/// A fire whose list names its own promise, with the recipient list full, so
/// growing that list while the fire walks it would move it.
fn expectSelfMention(profile: model.CaptpVersion) !void {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xd1)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, profile, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const listener = try project(&node, home, first, 4);
    try join(&node, home, second, 4);
    var turn: usize = 0;
    while (onlyProxy(&node).recipients.items.len != onlyProxy(&node).recipients.capacity) : (turn += 1)
        try join(&node, home, if (turn % 2 == 0) first else second, 4);
    // The walk could move the list only if it is full when the fire begins.
    const recipients = onlyProxy(&node).recipients;
    try std.testing.expectEqual(recipients.capacity, recipients.items.len);
    var held: [8]Relayed = undefined;
    if (recipients.items.len > held.len) return error.TestUnexpectedCapacity;
    const relayed = held[0..recipients.items.len];
    for (relayed, recipients.items) |*each, recipient| each.* = .of(recipient);
    // The fire takes the settled proxy out before staging, so the mention
    // finds no proxy and is admitted as a later message's would be.
    try std.testing.expect(try fireNaming(&node, home, listener, 4));
    try std.testing.expect(!node.isProxyHomeListener(home, listener));
    try expectMentionParkedOrBroken(&node, home, 4, relayed);
    // In v1_0 each relayed answer is one recipient of the new proxy.
    for ([_]engine.PeerHandle{ first, second }) |peer| {
        var chained: usize = 0;
        if (profile == .v1_0) for (relayed) |each| {
            chained += @intFromBool(each.peer == peer);
        };
        try std.testing.expectEqual(chained, try proxy_support.recipientChain(&node, peer));
    }
}

test "a fire whose value names its own promise parks a new proxy in v1_0, as a later mention does" {
    try expectSelfMention(.v1_0);
}

test "a fire whose value names its own promise breaks each recipient in next, as a later mention does" {
    try expectSelfMention(.next);
}

/// Project the home's promise 4 to two recipients and return the home
/// listener and each recipient's relayed answer.
fn projectToTwo(node: *Node, home: engine.PeerHandle, first: engine.PeerHandle, second: engine.PeerHandle) !struct { u64, [2]Relayed } {
    const listener = try project(node, home, first, 4);
    try join(node, home, second, 4);
    const recipients = onlyProxy(node).recipients.items;
    return .{ listener, .{ .of(recipients[0]), .of(recipients[1]) } };
}

/// The home's promise 4 as the whole value, on the wire and in Node identity.
const Itself = struct {
    wire: model.Argument = .{ .reference = .{ .near = model.NearRef.promise(4) } },
    resolution: model.Resolution,

    fn of(node: *Node, home: engine.PeerHandle) !Itself {
        return .{ .resolution = .{ .fulfill = .{ .reference = try node.enrollForeign(home, model.FarRef.promise(4)) } } };
    }
};

/// A fire whose value is its own promise, which would never settle, breaks
/// each recipient with the engine's cycle reason.
fn expectSelfResolution(profile: model.CaptpVersion) !void {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xda)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, profile, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const listener, const relayed = try projectToTwo(&node, home, first, second);
    const itself: Itself = try .of(&node, home);
    try std.testing.expect(try fire(&node, home, listener, itself.wire, itself.resolution));
    try expectBroken(&node, home, &relayed, engine.resolution_chain.cycle_message);
    try std.testing.expectEqual(@as(usize, 0), try proxy_support.recipientChain(&node, first));
    try std.testing.expectEqual(@as(usize, 0), try proxy_support.recipientChain(&node, second));
}

test "a fire whose value is its own promise breaks each recipient with the cycle reason in v1_0" {
    try expectSelfResolution(.v1_0);
}

test "a fire whose value is its own promise breaks each recipient with the cycle reason in next" {
    try expectSelfResolution(.next);
}

test "a self-resolving fire refused memory for the cycle reason breaks each recipient with its escrow" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var node = Node.init(failing.allocator(), @as([crypto.seed_bytes]u8, @splat(0xdb)));
    defer node.deinit();
    defer failing.fail_index = std.math.maxInt(usize);
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, .v1_0, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const listener, const relayed = try projectToTwo(&node, home, first, second);
    const itself: Itself = try .of(&node, home);
    try proxy_support.deliverFire(&node, home, listener, itself.wire);
    failing.fail_index = failing.alloc_index;
    try std.testing.expect(node.consumeProjectedProxyListenerFire(home, listener, itself.resolution));
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(failing.has_induced_failure);
    try expectBroken(&node, home, &relayed, escrowed_reason);
}

test "a recipient whose break the store refuses closes inside the fire, and the fire ends cleanly" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xdc)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, .v1_0, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const listener, const relayed = try projectToTwo(&node, home, first, second);
    const closing = node.peer(relayed[0].peer).?;
    closing.session_state.limits.max_retained_sent_answer_bytes = 0;
    const itself: Itself = try .of(&node, home);
    try std.testing.expect(try fire(&node, home, listener, itself.wire, itself.resolution));

    // The refused break aborts that session, whose close sweeps the Node
    // while the fire still walks the proxy it took out of every index.
    try std.testing.expect(!closing.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 0), try proxy_support.recipientChain(&node, relayed[0].peer));
    try expectBroken(&node, home, relayed[1..], engine.resolution_chain.cycle_message);
}

test "a fire the Host cannot project breaks each recipient, and the one whose store refuses closes" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xe3)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, .v1_0, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const listener, const relayed = try projectToTwo(&node, home, first, second);
    const closing = node.peer(first).?;
    closing.session_state.limits.max_retained_sent_answer_bytes = 0;
    try std.testing.expect(node.breakProxyListenerFire(home, listener));

    try std.testing.expect(!closing.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 0), try proxy_support.recipientChain(&node, first));
    try expectBroken(&node, home, relayed[1..], escrowed_reason);
}

test "a recipient whose break the store refuses closes inside its home's close, and the close ends cleanly" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xdd)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, .v1_0, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    // The refusing session holds the first row and the last, past another's.
    _, const relayed = try projectToTwo(&node, home, first, second);
    try join(&node, home, first, 4);
    const closing = node.peer(first).?;
    closing.session_state.limits.max_retained_sent_answer_bytes = 0;
    node.peer(home).?.closeSession();

    try std.testing.expect(!closing.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try proxy_support.recipientChain(&node, first));
    try std.testing.expectEqual(@as(usize, 0), try proxy_support.recipientChain(&node, second));
    const after = node.peer(second).?;
    try std.testing.expect(after.sessionIsOpen());
    const resolution = projection_support.resolution(&after.session_state, relayed[1].answer).?;
    try std.testing.expectEqualStrings(escrowed_reason, resolution.@"break".message);
}

/// The Node's teardown walks its members in registration order, so the home
/// meets its recipients first or last as `home_first` says. Either way the
/// recipient whose store refuses its break closes, and the other hears it.
fn expectTeardownClosesRefuser(seed: u8, home_first: bool) !void {
    const allocator = std.testing.allocator;
    var borrowed: [2]engine.Peer = .{ .initNegotiating(allocator), .initNegotiating(allocator) };
    defer for (&borrowed) |*peer| peer.deinit();
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(seed)));
    var torn_down = false;
    defer if (!torn_down) node.deinit();
    var home: engine.PeerHandle = undefined;
    if (home_first) home = try node.registerPeer(.{});
    const first = try node.registerPeerOver(&borrowed[0]);
    const second = try node.registerPeerOver(&borrowed[1]);
    if (!home_first) home = try node.registerPeer(.{});
    var counterparts: [3]engine.Peer = undefined;
    try openSessions(&node, .{ home, first, second }, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    _, const relayed = try projectToTwo(&node, home, first, second);
    try join(&node, home, first, 4);
    borrowed[0].session_state.limits.max_retained_sent_answer_bytes = 0;
    node.deinit();
    torn_down = true;

    try std.testing.expect(!borrowed[0].sessionIsOpen());
    try std.testing.expect(borrowed[1].sessionIsOpen());
    const resolution = projection_support.resolution(&borrowed[1].session_state, relayed[1].answer).?;
    try std.testing.expectEqualStrings(escrowed_reason, resolution.@"break".message);
}

test "a recipient whose break the store refuses closes inside the Node's teardown, which ends cleanly" {
    try expectTeardownClosesRefuser(0xde, true);
}

test "a recipient whose break the store refuses closes inside the Node's teardown when its home registered after it" {
    try expectTeardownClosesRefuser(0xe1, false);
}

test "a home that closes while its recipient's refused break closes back into it ends cleanly" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xe2)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const refuser, const bystander = try openPeers(&node, .v1_0, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    // The home's proxy relays to the refuser and the bystander. The refuser's
    // own proxy relays back to the home, so the refuser's close, nested in
    // the home's sweep, walks a proxy whose recipient is the closing home.
    _, const relayed = try projectToTwo(&node, home, refuser, bystander);
    _ = try project(&node, refuser, home, 5);
    node.peer(refuser).?.session_state.limits.max_retained_sent_answer_bytes = 0;
    node.peer(home).?.session_state.limits.max_retained_sent_answer_bytes = 0;
    node.peer(home).?.closeSession();

    try std.testing.expect(!node.peer(home).?.sessionIsOpen());
    try std.testing.expect(!node.peer(refuser).?.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    for ([_]engine.PeerHandle{ home, refuser, bystander }) |peer|
        try std.testing.expectEqual(@as(usize, 0), try proxy_support.recipientChain(&node, peer));
    const after = node.peer(bystander).?;
    try std.testing.expect(after.sessionIsOpen());
    const resolution = projection_support.resolution(&after.session_state, relayed[1].answer).?;
    try std.testing.expectEqualStrings(escrowed_reason, resolution.@"break".message);
}

/// Fire the home's promise 4, relayed to `first`, `second`, then `first`
/// again, with an object of the home's. Each recipient's settlement is a
/// batch waiting for gift entropy that holds its escrowed break. `first`'s
/// store then refuses that break.
fn stageEscrowedBatches(node: *Node, home: engine.PeerHandle, first: engine.PeerHandle, second: engine.PeerHandle) ![2]Relayed {
    const listener, const relayed = try projectToTwo(node, home, first, second);
    try join(node, home, first, 4);
    try node.peer(home).?.session_state.registerImport(.from(9));
    const gifted = try node.enrollForeign(home, model.FarRef.object(9));
    const wire: model.Argument = .{ .reference = .{ .near = model.NearRef.object(9) } };
    try std.testing.expect(try fire(node, home, listener, wire, .{ .fulfill = .{ .reference = gifted } }));
    try std.testing.expectEqual(@as(usize, 3), node.inline_passable_batches.rows.count());
    node.peer(first).?.session_state.limits.max_retained_sent_answer_bytes = 0;
    return relayed;
}

test "a batch whose escrowed break the store refuses closes its session inside the Node's teardown, which ends cleanly" {
    const allocator = std.testing.allocator;
    var borrowed: [2]engine.Peer = .{ .initNegotiating(allocator), .initNegotiating(allocator) };
    defer for (&borrowed) |*peer| peer.deinit();
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xdf)));
    var torn_down = false;
    defer if (!torn_down) node.deinit();
    const home = try node.registerPeer(.{});
    const first = try node.registerPeerOver(&borrowed[0]);
    const second = try node.registerPeerOver(&borrowed[1]);
    var counterparts: [3]engine.Peer = undefined;
    try openSessions(&node, .{ home, first, second }, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const relayed = try stageEscrowedBatches(&node, home, first, second);
    node.deinit();
    torn_down = true;

    try std.testing.expect(!borrowed[0].sessionIsOpen());
    try std.testing.expect(borrowed[1].sessionIsOpen());
    const resolution = projection_support.resolution(&borrowed[1].session_state, relayed[1].answer).?;
    try std.testing.expectEqualStrings(escrowed_reason, resolution.@"break".message);
}

test "a batch whose escrowed break the store refuses closes its session inside cancellation, which ends cleanly" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0xe0)));
    defer node.deinit();
    var counterparts: [3]engine.Peer = undefined;
    const home, const first, const second = try openPeers(&node, .v1_0, &counterparts);
    defer for (&counterparts) |*counterpart| counterpart.deinit();

    const relayed = try stageEscrowedBatches(&node, home, first, second);
    node.cancelPendingGifts();

    try std.testing.expect(!node.peer(first).?.sessionIsOpen());
    try std.testing.expectEqual(@as(usize, 0), node.inline_passable_batches.rows.count());
    try std.testing.expectEqual(@as(usize, 0), node.pendingGiftEffects());
    const after = node.peer(second).?;
    try std.testing.expect(after.sessionIsOpen());
    const resolution = projection_support.resolution(&after.session_state, relayed[1].answer).?;
    try std.testing.expectEqualStrings(escrowed_reason, resolution.@"break".message);
}
