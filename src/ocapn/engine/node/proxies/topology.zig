//! Promise-proxy topology and shortening across live Node peers.
//!
//! One stable home row owns one home listener and every recipient escrow.
//! Source and listener indexes are aliases into that row, never independent
//! lifecycle authorities.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const session = @import("session");
const actions = @import("../actions.zig");
const node_mod = @import("../../node.zig");
const membership = @import("../peers/membership.zig");
const row_chain = @import("../peers/row_chain.zig");

const Node = node_mod.Node;
const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

pub const max_recipients: usize = 1_024;

/// One recipient of an introducing-session foreign-promise proxy: the local
/// promise projection the recipient session minted for it. `target` carries
/// the projection's answer stamp, so a release and reuse of the export
/// between enroll and fire makes the fire moot instead of mis-settling.
pub const Recipient = struct {
    peer: PeerHandle,
    export_position: model.ExportPosition,
    target: session.AnswerTarget,
    /// Admission escrow for the one terminal break this recipient is owed.
    /// Once the home fire is consumed, allocator pressure must not leave the
    /// projected promise pending forever.
    failure_reason: ?[]u8,

    pub fn releaseFailure(self: *Recipient, allocator: std.mem.Allocator) void {
        if (self.failure_reason) |reason| allocator.free(reason);
        self.failure_reason = null;
    }

    pub fn takeFailure(self: *Recipient) []u8 {
        // Admission commits every recipient with a reason. `RelayRecipient.adopt`
        // restores it before breaking a recipient, and `deinitAll` checks it first.
        const reason = self.failure_reason orelse unreachable;
        self.failure_reason = null;
        return reason;
    }
};

/// Composite identity for a home-session wire import that is being proxied.
/// The position is the home peer's choice, so the tables hash it under the
/// Node's secret multiplier (ADR-0037).
pub const HomeKey = struct {
    home: PeerHandle,
    wire_pos: u64,

    pub fn identityWords(self: HomeKey) [2]u64 {
        return .{ self.home.int(), self.wire_pos };
    }
};

/// Home-session listener export that receives the home `op:listen` fire.
pub const ListenerKey = struct {
    home: PeerHandle,
    listener_export: u64,

    pub fn identityWords(self: ListenerKey) [2]u64 {
        return .{ self.home.int(), self.listener_export };
    }
};

/// Armed introducing-session proxy: **one** home `op:listen`, one or more
/// recipient promise projections. On fire the Host lifts once. Each
/// recipient then materializes its independently lowered tree through Node's
/// bounded Passable transaction. Never N home listens.
pub const Proxy = struct {
    listener_export: u64,
    current_wire_pos: u64,
    recipients: std.ArrayList(Recipient) = .empty,
    /// A send inside an open provisional window created this proxy, and no
    /// recipient has been kept yet. Its home listen is still queued, so
    /// retracting the window's last recipient withdraws the whole proxy.
    provisional: bool = false,
    /// This proxy's place on its home session's chain.
    chain: row_chain.Links(HomeKey) = .{},

    pub fn deinit(self: *Proxy, allocator: std.mem.Allocator) void {
        for (self.recipients.items) |*recipient| recipient.releaseFailure(allocator);
        self.recipients.deinit(allocator);
    }
};

pub const Proxies = foundation.identity_hash.MapOf(.wire, HomeKey, Proxy);
pub const ByListener = foundation.identity_hash.MapOf(.wire, ListenerKey, HomeKey);
pub const BySource = foundation.identity_hash.MapOf(.wire, HomeKey, HomeKey);
pub const Chain = row_chain.RowChain(Proxies, "chain");

/// Publish a committed proxy into reserved capacity, linked on its home's
/// chain. The home is a member.
pub fn insert(self: *Node, key: HomeKey, proxy: Proxy) void {
    var row = proxy;
    row.chain = Chain.link(&self.promise_proxies, &membership.slotOf(self, key.home).chains.proxy_homes, key);
    self.promise_proxies.putAssumeCapacityNoClobber(key, row);
}

/// Remove one proxy row and close the gap on its home's chain.
pub fn take(self: *Node, key: HomeKey) ?Proxy {
    const removed = self.promise_proxies.fetchRemove(key) orelse return null;
    unlink(self, key, removed.value.chain);
    return removed.value;
}

/// Close the gap a proxy row just removed from `promise_proxies` leaves.
pub fn unlink(self: *Node, key: HomeKey, links: row_chain.Links(HomeKey)) void {
    Chain.unlink(&self.promise_proxies, &membership.slotOf(self, key.home).chains.proxy_homes, links);
}

pub fn prepareShortening(self: *Node, home: PeerHandle, source: u64, target: u64) !void {
    const source_root = self.proxy_by_source.get(.{ .home = home, .wire_pos = source }) orelse
        return error.UnexpectedMessage;
    const source_proxy = self.promise_proxies.get(source_root) orelse return error.UnexpectedMessage;
    const target_root = self.proxy_by_source.get(.{ .home = home, .wire_pos = target }) orelse return;
    if (std.meta.eql(target_root, source_root)) return;
    const target_proxy = self.promise_proxies.getPtr(target_root) orelse return error.UnexpectedMessage;
    if (target_proxy.recipients.items.len + source_proxy.recipients.items.len > max_recipients)
        return error.ProxyRecipientCapExceeded;
    try target_proxy.recipients.ensureUnusedCapacity(self.allocator, source_proxy.recipients.items.len);
}

pub fn commitShortening(
    self: *Node,
    home: PeerHandle,
    source: u64,
    target: u64,
    target_listener: u64,
    converges: bool,
) void {
    const source_key: HomeKey = .{ .home = home, .wire_pos = source };
    const target_key: HomeKey = .{ .home = home, .wire_pos = target };
    // `prepareShortening` refused a missing source root in this same dispatch.
    const source_root = self.proxy_by_source.get(source_key) orelse unreachable;
    if (self.proxy_by_source.get(target_key)) |target_root| {
        if (std.meta.eql(target_root, source_root)) return;
        var source_proxy = take(self, source_root).?;
        const target_proxy = self.promise_proxies.getPtr(target_root).?;
        target_proxy.recipients.appendSliceAssumeCapacity(source_proxy.recipients.items);
        // Recipient rows own their terminal escrows. The append above is a
        // move into capacity reserved by `prepareShortening`; leave only the
        // source list's backing allocation for deinit.
        source_proxy.recipients.items.len = 0;
        std.debug.assert(self.proxy_by_source.remove(source_key));
        std.debug.assert(self.proxy_by_listener.remove(.{
            .home = home,
            .listener_export = source_proxy.listener_export,
        }));
        source_proxy.deinit(self.allocator);
        return;
    }

    std.debug.assert(self.proxy_by_source.remove(source_key));
    self.proxy_by_source.putAssumeCapacity(target_key, source_root);
    const proxy = self.promise_proxies.getPtr(source_root).?;
    proxy.current_wire_pos = target;
    if (converges and proxy.listener_export != target_listener) {
        std.debug.assert(self.proxy_by_listener.remove(.{
            .home = home,
            .listener_export = proxy.listener_export,
        }));
        self.proxy_by_listener.putAssumeCapacity(.{
            .home = home,
            .listener_export = target_listener,
        }, source_root);
        proxy.listener_export = target_listener;
    }
}

pub fn remove(self: *Node, key: HomeKey) void {
    var proxy = take(self, key) orelse return;
    deinitProxy(self, key, &proxy);
}

pub fn deinitProxy(self: *Node, key: HomeKey, proxy: *Proxy) void {
    if (self.peer(key.home)) |home_peer| {
        const listener = model.ExportPosition.from(proxy.listener_export);
        if (home_peer.session_state.captp_version == .next) {
            if (home_peer.session_state.shorteningIncarnationForImport(.from(proxy.current_wire_pos))) |source|
                home_peer.session_state.detachPromiseSettlingNodeConsumer(source, listener);
        }
        home_peer.session_state.retireNodeSettlingResolver(listener);
    }
    unindexProxy(self, key.home, proxy);
    deinitStorage(self, proxy);
}

pub fn deinitStorage(self: *Node, proxy: *Proxy) void {
    for (proxy.recipients.items) |*recipient| retireEscrow(self, recipient);
    proxy.deinit(self.allocator);
}

/// Give back a recipient's unspent escrow: the reserved action seat and the
/// reason it would have carried.
pub fn retireEscrow(self: *Node, recipient: *Recipient) void {
    if (recipient.failure_reason != null) actions.releaseProxyReservation(self);
    recipient.releaseFailure(self.allocator);
}

/// Drop a proxy from both indexes before its storage goes.
pub fn unindexProxy(self: *Node, home: PeerHandle, proxy: *const Proxy) void {
    std.debug.assert(self.proxy_by_listener.remove(.{ .home = home, .listener_export = proxy.listener_export }));
    std.debug.assert(self.proxy_by_source.remove(.{ .home = home, .wire_pos = proxy.current_wire_pos }));
}
