//! Promise-proxy settlement, terminal break, and peer-lifecycle retirement.

const std = @import("std");

const model = @import("model");
const actions = @import("../actions.zig");
const node_mod = @import("../../node.zig");
const membership = @import("../peers/membership.zig");
const resolution_chain = @import("../../resolution_chain.zig");
const topology = @import("topology.zig");

const Node = node_mod.Node;
const Internal = node_mod.Internal;
const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

pub fn isHomeListener(self: *const Node, home_peer: PeerHandle, listener_export: u64) bool {
    return self.proxy_by_listener.contains(.{ .home = home_peer, .listener_export = listener_export });
}

/// Peek → materialize → consume a proxy home-listener fire. Miss path never
/// allocates. Hit path takes ownership of the materialized resolution and
/// never returns false after `toOwned`.
pub fn claimProjectedListenerFire(
    self: *Node,
    allocator: std.mem.Allocator,
    home_peer: PeerHandle,
    listener_export: u64,
    view_res: model.view.Resolution,
) !bool {
    if (!isHomeListener(self, home_peer, listener_export)) return false;
    const owned = try view_res.toOwned(allocator);
    const consumed = consumeProjectedListenerFire(self, home_peer, listener_export, owned);
    std.debug.assert(consumed);
    return true;
}

/// Settle every recipient of a proxy already taken out of every index and
/// chain with the break escrowed when that recipient was admitted, then free
/// it. A break can close a recipient's session, whose sweep then finds none
/// of these rows. No allocation is permitted here: there is no event to retry.
fn breakTaken(self: *Node, taken: topology.Proxy) void {
    var proxy = taken;
    for (proxy.recipients.items) |*recipient| breakRecipient(self, recipient);
    topology.deinitStorage(self, &proxy);
}

/// Settle a recipient's projection with the break escrowed at admission.
/// The guaranteed settlement stores the break even under outbound pressure,
/// so no allocation and no later event is needed.
pub fn breakRecipient(self: *Node, recipient: *topology.Recipient) void {
    const reason = recipient.takeFailure();
    const recip = self.peer(recipient.peer) orelse {
        self.allocator.free(reason);
        actions.releaseProxyReservation(self);
        return;
    };
    _ = recip.breakAnswerTargetGuaranteed(recipient.target, reason);
    actions.queueProxyFlush(self, recipient.peer);
}

/// Settle a recipient's projection with the fire's value. A refusal before
/// commit spends the escrowed terminal break instead. After commit, only the
/// now-unneeded escrow is released.
pub fn settleRecipient(self: *Node, recipient: *topology.Recipient, resolution: model.Resolution) void {
    const recip = self.peer(recipient.peer) orelse {
        model.freeResolution(self.allocator, resolution);
        topology.retireEscrow(self, recipient);
        return;
    };
    recip.settleAnswerTargetGuaranteed(recipient.target, resolution) catch |err| switch (err) {
        // The projection was collected, settled, or its session closed: nobody holds it.
        error.InvalidReference, error.UnexpectedMessage, error.SessionClosed => {
            topology.retireEscrow(self, recipient);
            return;
        },
        // best-effort: the partner receives the escrowed break, and the local
        // cause is dropped because the recipient's session stays open and
        // Node owns no diagnostic journal.
        else => return breakRecipient(self, recipient),
    };
    recipient.releaseFailure(self.allocator);
    actions.queueProxyFlush(self, recipient.peer);
}

/// One recipient of a consumed proxy-listener fire. Host identity projection
/// remains above Node. This handle exposes only recipient identity and one
/// ownership-taking settlement operation.
pub const RelayRecipient = struct {
    node: *Node,
    recipient: *topology.Recipient,
    /// The fired promise: its home and its current wire position there.
    fired: topology.HomeKey,

    pub fn peerHandle(self: *const RelayRecipient) PeerHandle {
        return self.recipient.peer;
    }

    /// Materialize `resolution` into the recipient allocator, then settle it
    /// directly or transfer it into the shared bounded Passable transaction.
    /// A resolution that is the fired promise itself would never settle, so
    /// the recipient breaks with the engine's cycle reason. False means the
    /// recipient was broken, or the projection is gone and the fire was moot.
    pub fn adopt(self: *RelayRecipient, resolution: model.Resolution) bool {
        const recipient_peer = self.node.peer(self.recipient.peer) orelse {
            breakRecipient(self.node, self.recipient);
            return false;
        };
        const cycle = namesFiredPromise(self.node, self.fired, resolution);
        const adopted: model.Resolution = if (cycle) .{ .@"break" = .{ .message = resolution_chain.cycle_message } } else resolution;
        // best-effort: each refusal below breaks the recipient with its
        // escrow and drops the local cause, as `settleRecipient` does.
        const owned = model.materializeResolutionForStore(recipient_peer.allocator, adopted) catch {
            breakRecipient(self.node, self.recipient);
            return false;
        };
        if (cycle) {
            settleRecipient(self.node, self.recipient, owned);
            return false;
        }
        const begun = recipient_peer.session_state.beginAnswerSettlement(self.recipient.target) catch |err| {
            model.freeResolution(recipient_peer.allocator, owned);
            switch (err) {
                // The projection was collected or settled: nobody holds it.
                error.InvalidReference, error.UnexpectedMessage => topology.retireEscrow(self.node, self.recipient),
                else => breakRecipient(self.node, self.recipient),
            }
            return false;
        };
        var payload: Internal.InlinePassableOutbound = .{ .answer_settlement = .{
            .target = begun.target,
            .payload = begun.payload,
            .resolution = owned,
        } };
        // best-effort: the same escrowed break, with the cause dropped.
        const inventory = recipient_peer.inventoryResolution(owned) catch {
            payload.deinit(&recipient_peer.session_state);
            breakRecipient(self.node, self.recipient);
            return false;
        };
        defer inventory.deinit(recipient_peer.allocator);
        const staged = Internal.stageInlinePassable(
            self.node,
            self.recipient.peer,
            &payload,
            inventory,
            .{ .inbound_answer = begun.target },
            &self.recipient.failure_reason,
        ) catch {
            // best-effort: the same escrowed break, with the cause dropped.
            payload.deinit(&recipient_peer.session_state);
            breakRecipient(self.node, self.recipient);
            return false;
        };
        if (staged) {
            // The batch took the escrow and owns the terminal, and its own
            // completion seat drives the recipient.
            std.debug.assert(self.recipient.failure_reason == null);
            actions.releaseProxyReservation(self.node);
            return true;
        }
        // No cross-session projection: the guaranteed settlement begins the
        // answer again on its own path.
        recipient_peer.session_state.releaseAnswerPayload(begun.payload);
        settleRecipient(self.node, self.recipient, owned);
        return true;
    }
};

/// Whether `resolution` fulfills to the fired promise itself, by identity:
/// a promise route to the same home at the same wire position.
fn namesFiredPromise(self: *Node, fired: topology.HomeKey, resolution: model.Resolution) bool {
    if (resolution != .fulfill or resolution.fulfill != .reference) return false;
    const reference = resolution.fulfill.reference;
    if (reference != .routed or reference.routed.kind != .promise) return false;
    const route = Internal.foreignRoute(self, reference.routed.id) orelse return false;
    if (route.peer_handle != fired.home or route.far.kind != .promise) return false;
    const home = self.peer(fired.home) orelse return false;
    return home.session_state.promiseWirePosition(route.far.import_position).int() == fired.wire_pos;
}

/// Consume one proxy-listener fire after the Host has lifted its value.
pub fn projectListenerFire(
    self: *Node,
    home_peer: PeerHandle,
    listener_export: u64,
    context: anytype,
    comptime project: anytype,
) bool {
    const home_key = self.proxy_by_listener.get(.{
        .home = home_peer,
        .listener_export = listener_export,
    }) orelse return false;
    // A fired proxy is settled: it leaves every index before any recipient
    // stages, so a resolution that mentions its promise parks a new proxy
    // instead of growing this list.
    var proxy = topology.takeSettled(self, home_key) orelse return false;
    const fired: topology.HomeKey = .{ .home = home_key.home, .wire_pos = proxy.current_wire_pos };
    for (proxy.recipients.items) |*recipient| {
        var relay: RelayRecipient = .{ .node = self, .recipient = recipient, .fired = fired };
        project(context, &relay);
        if (recipient.failure_reason != null) breakRecipient(self, recipient);
    }
    topology.deinitStorage(self, &proxy);
    return true;
}

/// Consume a proxy fire whose owning Host could not lift/project. Every
/// recipient already owns a terminal seat, so failure is correlated and
/// allocation-free rather than escaping as a host-wide step error.
pub fn breakListenerFire(self: *Node, home_peer: PeerHandle, listener_export: u64) bool {
    const home_key = self.proxy_by_listener.get(.{
        .home = home_peer,
        .listener_export = listener_export,
    }) orelse return false;
    breakTaken(self, topology.takeSettled(self, home_key) orelse return false);
    return true;
}

/// Consume a complete resolution already expressed in Node identity.
pub fn consumeProjectedListenerFire(
    self: *Node,
    home_peer: PeerHandle,
    listener_export: u64,
    resolution: model.Resolution,
) bool {
    if (!isHomeListener(self, home_peer, listener_export)) return false;
    defer model.freeResolution(self.allocator, resolution);
    const Projection = struct {
        resolution: model.Resolution,

        fn recipient(context: *@This(), relay: *RelayRecipient) void {
            _ = relay.adopt(context.resolution);
        }
    };
    var projection: Projection = .{ .resolution = resolution };
    return projectListenerFire(
        self,
        home_peer,
        listener_export,
        &projection,
        Projection.recipient,
    );
}

/// Logical session close is the proxy authority boundary. A recipient closure
/// retires each of that session's recipients and its reserved action, the
/// chain its membership slot heads, and removes a proxy left with none. A home
/// closure then takes each proxy on its chain out of every index before
/// spending its recipients' terminal escrow. Admission never makes a session a
/// recipient of its own promise, so the two drains touch different rows.
/// `removePeer` repeats this operation safely if an embedder skips close.
pub fn sweepForPeer(self: *Node, peer_handle: PeerHandle) void {
    const recipients = &membership.chainsOf(self, peer_handle).proxy_recipients;
    while (!topology.RecipientChain.isNone(recipients.*)) {
        const key = recipients.*;
        const proxy = self.promise_proxies.getPtr(key.proxy) orelse unreachable;
        var retired = topology.removeRecipient(self, key.proxy, proxy, key.index);
        topology.retireEscrow(self, &retired);
        if (proxy.recipients.items.len == 0) topology.remove(self, key.proxy);
    }
    topology.Chain.assertDrained(&self.promise_proxies, peer_handle, holdsRecipient);
    breakHomedOn(self, peer_handle);
}

/// Take each proxy on a home's chain out of every index, then break its
/// recipients.
fn breakHomedOn(self: *Node, home: PeerHandle) void {
    const homes = &membership.chainsOf(self, home).proxy_homes;
    while (homes.*) |wire_pos|
        breakTaken(self, topology.takeSettled(self, .{ .home = home, .wire_pos = wire_pos }) orelse unreachable);
    topology.Chain.assertDrained(&self.promise_proxies, home, homedOn);
}

// The Debug walks behind `assertDrained` visit every proxy, so each also
// holds that a committed proxy keeps at least one recipient: every site that
// takes a committed proxy's last recipient removes the proxy.
fn holdsRecipient(_: topology.HomeKey, proxy: *const topology.Proxy, peer_handle: PeerHandle) bool {
    std.debug.assert(proxy.provisional or proxy.recipients.items.len != 0);
    for (proxy.recipients.items) |recipient| if (recipient.peer == peer_handle) return true;
    return false;
}

fn homedOn(key: topology.HomeKey, proxy: *const topology.Proxy, peer_handle: PeerHandle) bool {
    std.debug.assert(proxy.provisional or proxy.recipients.items.len != 0);
    return key.home == peer_handle;
}

/// Node destruction takes each committed proxy out and breaks its recipients
/// while borrowed peers and their stores are still live. Node-owned peers are
/// subsequently destroyed. Borrowed peers retain the terminal settlement.
/// Each proxy is on its home's chain, and its home is a member: `insert`
/// links it there. A home leaves the member table before `removePeer` sweeps
/// it, and its chain is empty before `removePeer` returns.
pub fn breakAll(self: *Node) void {
    var members = self.peers.handleIterator();
    while (members.next()) |home| breakHomedOn(self, home);
    std.debug.assert(self.promise_proxies.count() == 0);
}

/// Free the proxy tables `breakAll` emptied.
pub fn deinitAll(self: *Node) void {
    std.debug.assert(self.promise_proxies.count() == 0);
    actions.assertNoProxyReservations(self);
    self.promise_proxies.deinit(self.allocator);
    self.proxy_by_listener.deinit(self.allocator);
    self.proxy_by_source.deinit(self.allocator);
}
