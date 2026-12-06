//! Promise-proxy recipients a provisional window commits (ADR-0058): a
//! window's close reads only its own session's recipients, and a recipient
//! another path already removed is never there for it to meet.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const support = @import("support.zig");
const proxy_support = @import("proxy_support.zig");
const homeKey = proxy_support.homeKey;
const recipientChain = proxy_support.recipientChain;
const onlyProxy = proxy_support.onlyProxy;
const countWindow = proxy_support.countWindow;
const join = proxy_support.join;
const project = proxy_support.project;

fn homedOn(key: anytype, _: anytype, peer: engine.PeerHandle) bool {
    return key.home == peer;
}

fn proxyChain(node: *Node, home: engine.PeerHandle) !usize {
    return support.expectChainIsFilter(node, home, "proxy_homes", &node.promise_proxies, homeKey, homedOn);
}

/// Require `peer` to hold exactly `count` retractable recipients. With none,
/// no recipient of an open window remains on its chain.
fn expectMarked(node: *Node, peer: engine.PeerHandle, count: u32) !void {
    try std.testing.expectEqual(count, countWindow(node, peer, .retractable));
    if (count == 0) try std.testing.expectEqual(@as(u32, 0), countWindow(node, peer, .stays));
}

fn retract(peer: *engine.Peer) void {
    const Ignore = struct {
        fn retracted(_: *anyopaque, _: engine.OutboundAnswerTarget) void {}
    };
    var context: u8 = 0;
    peer.retractProvisional(&context, Ignore.retracted);
}

/// Send one deliver from `sender` whose arguments are `promises`.
fn send(sender: *engine.Peer, promises: []const model.Reference) !void {
    var args: [4]model.Argument = undefined;
    for (promises, 0..) |promise, i| args[i] = .{ .reference = promise };
    try sender.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = args[0..promises.len] } });
}

fn proxyAt(node: *Node, home: engine.PeerHandle, wire_pos: u64) *proxy_support.Proxy {
    return node.promise_proxies.getPtr(.{ .home = home, .wire_pos = wire_pos }).?;
}

/// A session with an open window, its counterpart, and an import to send to.
const Fixture = struct {
    node: Node,
    counterparts: [3]engine.Peer = undefined,
    opened: usize = 0,

    fn init(self: *Fixture, seed: u8) void {
        self.* = .{ .node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(seed))) };
    }

    fn open(self: *Fixture, options: engine.Peer.NegotiatingOptions, seed: u8) !engine.PeerHandle {
        const handle = try self.node.registerPeer(options);
        self.counterparts[self.opened] = try harness.openKeyedSessionWithCounterpart(std.testing.allocator, &self.node, self.node.peer(handle).?, @as([crypto.seed_bytes]u8, @splat(seed)));
        self.opened += 1;
        return handle;
    }

    fn deinit(self: *Fixture) void {
        for (self.counterparts[0..self.opened]) |*counterpart| counterpart.deinit();
        self.node.deinit();
    }
};

test "a window's close withdraws only its own recipients and leaves another window's marked" {
    var fixture: Fixture = undefined;
    fixture.init(0xd1);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xd2);
    const first = try fixture.open(.{}, 0xd3);
    const second = try fixture.open(.{}, 0xd4);

    var promises: [4]model.Reference = undefined;
    for (&promises, 4..) |*promise, position| {
        try node.peer(home).?.session_state.registerImport(.from(position));
        promise.* = try node.enrollForeign(home, model.FarRef.promise(position));
    }
    const a = node.peer(first).?;
    const b = node.peer(second).?;
    try a.session_state.registerImport(.from(2));
    try b.session_state.registerImport(.from(2));
    // Proxies 4 and 6 are shared, 5 is the first window's alone, and 7 the
    // second's. The sends alternate, so each chain threads past the other's.
    a.openProvisional();
    b.openProvisional();
    try send(a, &.{ promises[0], promises[1] });
    try send(b, &.{promises[0]});
    try send(a, &.{promises[2]});
    try send(b, &.{ promises[2], promises[3] });
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(node, first));
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(node, second));
    try std.testing.expectEqual(@as(usize, 4), try proxyChain(node, home));
    try expectMarked(node, first, 3);
    try expectMarked(node, second, 3);

    retract(a);
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, first));
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(node, second));
    try std.testing.expectEqual(@as(usize, 3), try proxyChain(node, home));
    try expectMarked(node, first, 0);
    try expectMarked(node, second, 3);
    try std.testing.expect(node.promise_proxies.get(.{ .home = home, .wire_pos = 5 }) == null);
    // The first window created 4, and no recipient of it is kept yet.
    try std.testing.expect(proxyAt(node, home, 4).provisional);
    try std.testing.expect(proxyAt(node, home, 7).provisional);

    b.commitProvisional();
    try expectMarked(node, second, 0);
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(node, second));
    try std.testing.expectEqual(@as(usize, 3), try proxyChain(node, home));
    for ([_]u64{ 4, 6, 7 }) |position| try std.testing.expect(!proxyAt(node, home, position).provisional);
}

/// A proxy at `wire_pos` with one committed recipient, `other`, and one the
/// open window of `sender` added. Returns the home listener.
fn joinInWindow(node: *Node, home: engine.PeerHandle, other: engine.PeerHandle, sender: engine.PeerHandle, wire_pos: u64) !u64 {
    const listener = try project(node, home, other, wire_pos);
    const promise = try node.enrollForeign(home, model.FarRef.promise(wire_pos));
    const peer = node.peer(sender).?;
    try peer.session_state.registerImport(.from(2));
    peer.openProvisional();
    try send(peer, &.{promise});
    try std.testing.expectEqual(@as(usize, 2), onlyProxy(node).recipients.items.len);
    try expectMarked(node, sender, 1);
    return listener;
}

test "a retraction after the home fired its window's proxy finds nothing to withdraw" {
    var fixture: Fixture = undefined;
    fixture.init(0xd5);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xd6);
    const sender = try fixture.open(.{}, 0xd7);
    const other = try node.registerPeer(.{});

    const listener = try joinInWindow(node, home, other, sender, 4);
    try std.testing.expect(node.breakProxyListenerFire(home, listener));
    try expectMarked(node, sender, 0);
    retract(node.peer(sender).?);
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, sender));
}

test "a retraction after the home closed finds nothing to withdraw" {
    var fixture: Fixture = undefined;
    fixture.init(0xd8);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xd9);
    const sender = try fixture.open(.{}, 0xda);
    const other = try node.registerPeer(.{});

    _ = try joinInWindow(node, home, other, sender, 4);
    node.peer(home).?.closeSession();
    try expectMarked(node, sender, 0);
    retract(node.peer(sender).?);
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, other));
}

test "a retraction after its session closed finds nothing to withdraw" {
    var fixture: Fixture = undefined;
    fixture.init(0xdb);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xdc);
    const sender = try fixture.open(.{}, 0xdd);
    const other = try node.registerPeer(.{});

    _ = try joinInWindow(node, home, other, sender, 4);
    node.peer(sender).?.closeSession();
    try std.testing.expectEqual(@as(usize, 1), onlyProxy(node).recipients.items.len);
    try expectMarked(node, sender, 0);
    retract(node.peer(sender).?);
    try std.testing.expectEqual(@as(usize, 1), onlyProxy(node).recipients.items.len);
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(node, other));
}

test "a retraction after a shortening merged its proxy withdraws the moved recipient" {
    var fixture: Fixture = undefined;
    fixture.init(0xde);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{ .captp_version = .next }, 0xdf);
    const sender = try fixture.open(.{}, 0xe0);
    const other = try node.registerPeer(.{});
    const home_peer = node.peer(home).?;

    const source: u64 = 4;
    const target: u64 = 6;
    var source_shortening: model.ExportPosition = undefined;
    for ([_]u64{ target, source }) |position| {
        try home_peer.session_state.registerImport(.from(position));
        if (position == source) source_shortening = home_peer.session_state.exports.nextPosition();
        try engine.listen.ensureShorteningListener(home_peer, .from(position));
        try join(node, home, other, position);
    }
    const promise = try node.enrollForeign(home, model.FarRef.promise(source));
    const peer = node.peer(sender).?;
    try peer.session_state.registerImport(.from(2));
    peer.openProvisional();
    try send(peer, &.{promise});
    while ((try home_peer.step()) != .idle) {}
    while (home_peer.takeOutbound()) |frame| {
        var taken = frame;
        taken.deinit();
    }

    const shortening_args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .near = model.NearRef.promise(target) } },
    };
    var shortening = try codec.syrup.encodeMessageForProfile(std.testing.allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(source_shortening.int()) },
        .args = &shortening_args,
    } });
    defer shortening.deinit();
    try home_peer.recvBorrowed(shortening.view());
    while ((try home_peer.step()) != .idle) {}
    try std.testing.expectEqual(@as(usize, 3), onlyProxy(node).recipients.items.len);
    try expectMarked(node, sender, 1);

    retract(peer);
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(@as(usize, 2), onlyProxy(node).recipients.items.len);
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, 2), try recipientChain(node, other));
}

test "a kept window leaves a new proxy at a reused home position provisional" {
    var fixture: Fixture = undefined;
    fixture.init(0xe1);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xe2);
    const first = try fixture.open(.{}, 0xe3);
    const second = try fixture.open(.{}, 0xe4);
    const home_peer = node.peer(home).?;

    // The first window creates the proxy at 4, and the home's fire takes it.
    try home_peer.session_state.registerImport(.from(4));
    const a = node.peer(first).?;
    try a.session_state.registerImport(.from(2));
    a.openProvisional();
    try send(a, &.{try node.enrollForeign(home, model.FarRef.promise(4))});
    const listener = try proxy_support.settlingListen(home_peer, 4);
    try std.testing.expect(node.breakProxyListenerFire(home, listener));
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try expectMarked(node, first, 0);

    // The second window's send opens a new proxy under the same home key.
    const b = node.peer(second).?;
    try b.session_state.registerImport(.from(2));
    b.openProvisional();
    try send(b, &.{try node.enrollForeign(home, model.FarRef.promise(4))});
    try std.testing.expect(onlyProxy(node).provisional);

    a.commitProvisional();
    try std.testing.expect(onlyProxy(node).provisional);
    try expectMarked(node, second, 1);
    retract(b);
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try proxyChain(node, home));
}

test "a recipient committed onto a window's new proxy ends its provisional hold, so a later retraction removes it" {
    var fixture: Fixture = undefined;
    fixture.init(0x03);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0x04);
    const sender = try fixture.open(.{}, 0x05);
    const other = try node.registerPeer(.{});
    const peer = node.peer(sender).?;
    const home_peer = node.peer(home).?;

    try home_peer.session_state.registerImport(.from(4));
    try peer.session_state.registerImport(.from(2));
    const promise = try node.enrollForeign(home, model.FarRef.promise(4));
    peer.openProvisional();
    try send(peer, &.{promise});
    try std.testing.expect(onlyProxy(node).provisional);
    // The other session commits with no window open, so its row stays.
    try join(node, home, other, 4);
    try std.testing.expect(!onlyProxy(node).provisional);
    retract(peer);
    try std.testing.expectEqual(@as(usize, 1), onlyProxy(node).recipients.items.len);
    // The home's listen leaves, then a second window sends the promise again.
    _ = try proxy_support.settlingListen(home_peer, 4);
    peer.openProvisional();
    try send(peer, &.{promise});
    try expectMarked(node, sender, 1);
    node.peer(other).?.closeSession();
    retract(peer);
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, 0), try proxyChain(node, home));
}

/// A window's send creates proxy 4, and the session `other` commits onto it
/// inside its own open window, so that row stays. Its window then closes by
/// `keeps`, and the sender's window retracts.
fn staysOntoNewProxy(seed: u8, keeps: bool) !void {
    var fixture: Fixture = undefined;
    fixture.init(seed);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, seed +% 1);
    const sender = try fixture.open(.{}, seed +% 2);
    const other = try fixture.open(.{}, seed +% 3);
    const peer = node.peer(sender).?;
    const other_peer = node.peer(other).?;

    try node.peer(home).?.session_state.registerImport(.from(4));
    try peer.session_state.registerImport(.from(2));
    const promise = try node.enrollForeign(home, model.FarRef.promise(4));
    peer.openProvisional();
    try send(peer, &.{promise});
    try std.testing.expect(onlyProxy(node).provisional);
    other_peer.openProvisional();
    try join(node, home, other, 4);
    try std.testing.expectEqual(@as(u32, 1), countWindow(node, other, .stays));
    try std.testing.expect(!onlyProxy(node).provisional);
    if (keeps) other_peer.commitProvisional() else retract(other_peer);
    try std.testing.expectEqual(@as(u32, 1), countWindow(node, other, .outside));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(node, other));

    retract(peer);
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(@as(usize, 1), onlyProxy(node).recipients.items.len);
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(node, home));
    try std.testing.expectEqual(@as(usize, 0), try recipientChain(node, sender));
    node.peer(other).?.closeSession();
    try std.testing.expectEqual(@as(usize, 0), node.promise_proxies.count());
}

test "a recipient that stays in its open window ends the proxy's provisional hold, then its window is retracted" {
    try staysOntoNewProxy(0x08, false);
}

test "a recipient that stays in its open window ends the proxy's provisional hold, then its window is kept" {
    try staysOntoNewProxy(0x0c, true);
}

/// Count the recipients of `peer` that are not retractable.
fn unmarkedOf(node: *Node, peer: engine.PeerHandle) u32 {
    return countWindow(node, peer, .outside) + countWindow(node, peer, .stays);
}

test "a retraction withdraws two adjacent recipients of one proxy and the proxy the window created" {
    var fixture: Fixture = undefined;
    fixture.init(0xe5);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xe6);
    const sender = try fixture.open(.{}, 0xe7);
    const peer = node.peer(sender).?;

    // The sender holds one committed recipient on proxy 4 before the window.
    _ = try project(node, home, sender, 4);
    try peer.session_state.registerImport(.from(2));
    try node.peer(home).?.session_state.registerImport(.from(5));
    const old = try node.enrollForeign(home, model.FarRef.promise(4));
    const created = try node.enrollForeign(home, model.FarRef.promise(5));
    peer.openProvisional();
    // Two sends of one promise link two recipients of one proxy next to each
    // other on the chain. Proxy 5 is the window's own.
    try send(peer, &.{old});
    try send(peer, &.{old});
    try send(peer, &.{created});
    try send(peer, &.{created});
    try expectMarked(node, sender, 4);
    try std.testing.expectEqual(@as(usize, 5), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, 2), try proxyChain(node, home));

    retract(peer);
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(node, home));
    try std.testing.expectEqual(@as(usize, 1), onlyProxy(node).recipients.items.len);
    try std.testing.expect(node.promise_proxies.get(.{ .home = home, .wire_pos = 5 }) == null);
}

test "a retraction whose next recipient is swapped into the removed gap withdraws each marked row once" {
    var fixture: Fixture = undefined;
    fixture.init(0xe8);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xe9);
    const sender = try fixture.open(.{}, 0xea);
    const first = try node.registerPeer(.{});
    const second = try node.registerPeer(.{});
    const peer = node.peer(sender).?;

    // A committed proxy 4 holds recipients [first, second], and proxy 5 holds
    // an unmarked recipient of the sender.
    _ = try project(node, home, first, 4);
    try join(node, home, second, 4);
    _ = try project(node, home, sender, 5);
    try peer.session_state.registerImport(.from(2));
    const promise = try node.enrollForeign(home, model.FarRef.promise(4));
    peer.openProvisional();
    // The window appends marked rows M and N, so the proxy is
    // [first, second, M, N] and the sender's chain runs N then M.
    try send(peer, &.{promise});
    try send(peer, &.{promise});
    try expectMarked(node, sender, 2);
    // Closing `first` swap-moves N into index 0, and closing `second` moves M
    // into index 1. The walk meets N at index 0 first, and its chain successor
    // M is the last index, so withdrawing N moves M into the gap N leaves.
    node.peer(first).?.closeSession();
    node.peer(second).?.closeSession();
    try std.testing.expectEqual(@as(usize, 2), proxyAt(node, home, 4).recipients.items.len);
    try expectMarked(node, sender, 2);
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(node, sender));

    retract(peer);
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(@as(u32, 1), unmarkedOf(node, sender));
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(node, sender));
    try std.testing.expect(node.promise_proxies.get(.{ .home = home, .wire_pos = 4 }) == null);
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(node, home));
}

test "a kept window unmarks its recipients and leaves unmarked ones between them" {
    var fixture: Fixture = undefined;
    fixture.init(0xeb);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xec);
    const sender = try fixture.open(.{}, 0xed);
    const other = try node.registerPeer(.{});
    const peer = node.peer(sender).?;

    _ = try project(node, home, other, 6);
    _ = try project(node, home, other, 7);
    try peer.session_state.registerImport(.from(2));
    try node.peer(home).?.session_state.registerImport(.from(4));
    try node.peer(home).?.session_state.registerImport(.from(5));
    const four = try node.enrollForeign(home, model.FarRef.promise(4));
    const five = try node.enrollForeign(home, model.FarRef.promise(5));
    peer.openProvisional();
    // Unmarked commits to the sender's session land between its marked ones.
    try send(peer, &.{four});
    try join(node, home, sender, 6);
    try send(peer, &.{five});
    try join(node, home, sender, 7);
    try expectMarked(node, sender, 2);
    try std.testing.expectEqual(@as(u32, 2), unmarkedOf(node, sender));
    try std.testing.expectEqual(@as(usize, 4), try recipientChain(node, sender));

    peer.commitProvisional();
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(@as(u32, 4), unmarkedOf(node, sender));
    try std.testing.expectEqual(@as(usize, 4), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, 4), try proxyChain(node, home));
    for ([_]u64{ 4, 5, 6, 7 }) |position| try std.testing.expect(!proxyAt(node, home, position).provisional);
}

test "removing the session of an open window drops its marked recipients" {
    var fixture: Fixture = undefined;
    fixture.init(0xee);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xef);
    const sender = try fixture.open(.{}, 0xf0);
    const other = try node.registerPeer(.{});

    _ = try joinInWindow(node, home, other, sender, 4);
    node.removePeer(sender);
    try std.testing.expect(node.peer(sender) == null);
    try std.testing.expectEqual(@as(usize, 1), onlyProxy(node).recipients.items.len);
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(@as(usize, 1), try recipientChain(node, other));
    try std.testing.expectEqual(@as(usize, 1), try proxyChain(node, home));
}

test "a Node torn down with an open window and marked recipients leaks nothing" {
    var fixture: Fixture = undefined;
    fixture.init(0xf1);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xf2);
    const sender = try fixture.open(.{}, 0xf3);
    const other = try node.registerPeer(.{});

    _ = try joinInWindow(node, home, other, sender, 4);
    try expectMarked(node, sender, 1);
}

/// Commit unmarked recipients of `sender` between and beyond two marked ones
/// in one window, close it by `keeps`, then run a second window on the same
/// session and retract it. Every recipient of the first window is outside any
/// window afterwards, and the second window closes over only its own.
fn unmarkedAmongMarked(seed: u8, keeps: bool) !void {
    var fixture: Fixture = undefined;
    fixture.init(seed);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, seed +% 1);
    const sender = try fixture.open(.{}, seed +% 2);
    const other = try node.registerPeer(.{});
    const peer = node.peer(sender).?;

    for ([_]u64{ 6, 7, 8 }) |position| _ = try project(node, home, other, position);
    try peer.session_state.registerImport(.from(2));
    const home_peer = node.peer(home).?;
    try home_peer.session_state.registerImport(.from(4));
    try home_peer.session_state.registerImport(.from(5));
    const four = try node.enrollForeign(home, model.FarRef.promise(4));
    const five = try node.enrollForeign(home, model.FarRef.promise(5));
    peer.openProvisional();
    try join(node, home, sender, 6);
    try send(peer, &.{four});
    try join(node, home, sender, 7);
    try send(peer, &.{five});
    try join(node, home, sender, 8);
    try std.testing.expectEqual(@as(u32, 2), countWindow(node, sender, .retractable));
    try std.testing.expectEqual(@as(u32, 3), countWindow(node, sender, .stays));
    try std.testing.expectEqual(@as(usize, 5), try recipientChain(node, sender));

    if (keeps) peer.commitProvisional() else retract(peer);
    const remaining: u32 = if (keeps) 5 else 3;
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(remaining, countWindow(node, sender, .outside));
    try std.testing.expectEqual(@as(usize, remaining), try recipientChain(node, sender));
    try std.testing.expectEqual(@as(usize, remaining), try proxyChain(node, home));

    // The second window links one retractable row and one unmarked row.
    try home_peer.session_state.registerImport(.from(9));
    const nine = try node.enrollForeign(home, model.FarRef.promise(9));
    peer.openProvisional();
    try send(peer, &.{nine});
    try join(node, home, sender, 6);
    try std.testing.expectEqual(@as(u32, 1), countWindow(node, sender, .retractable));
    try std.testing.expectEqual(@as(u32, 1), countWindow(node, sender, .stays));
    try std.testing.expectEqual(@as(usize, remaining + 2), try recipientChain(node, sender));
    retract(peer);
    try expectMarked(node, sender, 0);
    try std.testing.expectEqual(remaining + 1, countWindow(node, sender, .outside));
    try std.testing.expectEqual(@as(usize, remaining + 1), try recipientChain(node, sender));
    try std.testing.expect(node.promise_proxies.get(.{ .home = home, .wire_pos = 9 }) == null);
}

test "a kept window leaves unmarked recipients outside any window, and a second window closes over its own" {
    try unmarkedAmongMarked(0xf4, true);
}

test "a retracted window leaves unmarked recipients outside any window, and a second window closes over its own" {
    try unmarkedAmongMarked(0xf8, false);
}

test "a window that linked nothing leaves the older recipients as they are" {
    var fixture: Fixture = undefined;
    fixture.init(0xfc);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0xfd);
    const sender = try fixture.open(.{}, 0xfe);
    const peer = node.peer(sender).?;

    _ = try project(node, home, sender, 4);
    _ = try project(node, home, sender, 5);
    for ([_]bool{ true, false }) |keeps| {
        peer.openProvisional();
        if (keeps) peer.commitProvisional() else retract(peer);
        try std.testing.expectEqual(@as(u32, 2), countWindow(node, sender, .outside));
        try expectMarked(node, sender, 0);
        try std.testing.expectEqual(@as(usize, 2), try recipientChain(node, sender));
        try std.testing.expectEqual(@as(usize, 2), try proxyChain(node, home));
    }
}

test "the chain check rejects an outside recipient above one of an open window and a window row on a closed window" {
    var fixture: Fixture = undefined;
    fixture.init(0xff);
    defer fixture.deinit();
    const node = &fixture.node;
    const home = try fixture.open(.{}, 0x01);
    const sender = try fixture.open(.{}, 0x02);
    const peer = node.peer(sender).?;

    _ = try project(node, home, sender, 4);
    try peer.session_state.registerImport(.from(2));
    try node.peer(home).?.session_state.registerImport(.from(5));
    const promise = try node.enrollForeign(home, model.FarRef.promise(5));
    peer.openProvisional();
    try send(peer, &.{promise});
    try join(node, home, sender, 4);
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(node, sender));

    // The chain runs newest first: the unmarked join, the send, the old row.
    const head = node.peers.getPtr(sender).?.chains.proxy_recipients;
    const second = node.promise_proxies.getPtr(head.proxy).?.recipients.items[head.index].chain.next;
    const head_row = &node.promise_proxies.getPtr(head.proxy).?.recipients.items[head.index];
    const second_row = &node.promise_proxies.getPtr(second.proxy).?.recipients.items[second.index];
    try std.testing.expectEqual(@TypeOf(head_row.window).stays, head_row.window);
    try std.testing.expectEqual(@TypeOf(head_row.window).retractable, second_row.window);

    head_row.window = .outside;
    try std.testing.expectError(error.WindowRowBelowOutsideRow, recipientChain(node, sender));
    head_row.window = .stays;
    try std.testing.expectEqual(@as(usize, 3), try recipientChain(node, sender));

    retract(peer);
    // The retraction removed the send's row, and the swap may have moved rows.
    const kept = node.peers.getPtr(sender).?.chains.proxy_recipients;
    node.promise_proxies.getPtr(kept.proxy).?.recipients.items[kept.index].window = .stays;
    try std.testing.expectError(error.ClosedWindowHoldsRow, recipientChain(node, sender));
}
