//! Registered-peer ownership, liveness, export ranges, and Node services.

const std = @import("std");

const model = @import("model");
const wire_hash = @import("../wire_hash.zig");
const engine = @import("../../mod.zig");
const export_ranges = @import("../../export_ranges.zig");
const node_mod = @import("../../node.zig");
const gift_recipe = @import("../handoffs/gifts/recipe.zig");
const routes = @import("routes.zig");
const exporter_cache = @import("../redeem/dials/exporter_cache.zig");
const withdrawals = @import("../redeem/withdrawals.zig");
const passable = @import("../passable.zig");
const topology = @import("../proxies/topology.zig");

const Node = node_mod.Node;
const Internal = node_mod.Internal;
const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

/// Who frees one registered peer after its Node membership ends.
pub const Ownership = enum {
    /// `registerPeer` allocated the peer. Removal and Node teardown free it.
    node_owned,
    /// `registerPeerOver` adopted an embedder-owned peer and only unregisters it.
    borrowed,
};

/// One live peer plus its membership-owned lifecycle facts.
pub const Slot = struct {
    peer: *engine.Peer,
    /// Withdraws awaiting a resolve on this session. The count decides in O(1)
    /// whether a failed redeem was the last use of a redeem-only connection.
    pending_withdraw_count: u32 = 0,
    ownership: Ownership,
    /// Opened only to redeem a handoff and not yet selected by an application.
    provisional_exporter: bool = false,
    /// The session waits in `Node.visits`.
    visit_requested: bool = false,
    /// Head of this session's exporter-cache rows, chained through
    /// `exporter_cache.Row.next`. Borrows the cache's key bytes.
    cached_identity: ?[]const u8 = null,
    chains: Chains = .{},
};

/// The per-session membership footprint ceiling, paid once per live session
/// beside `engine.Peer`. Its bytes buy the peer pointer, the withdraw count,
/// the ownership and provisional flags, the exporter-cache head, and the
/// `Chains` heads that let a close drain only this session's rows. A larger
/// slot raises the footprint of every live session, so raise the budget
/// deliberately and justify the bytes.
pub const slot_struct_budget_bytes = 120;
comptime {
    if (@sizeOf(Slot) > slot_struct_budget_bytes) @compileError(std.fmt.comptimePrint(
        "membership.Slot is {d} bytes, over the {d}-byte per-session membership budget. " ++
            "A larger slot raises the footprint of every live session. Raise the budget deliberately and justify the bytes.",
        .{ @sizeOf(Slot), slot_struct_budget_bytes },
    ));
}

/// Heads of this session's occurrences in the Node tables that name it, each
/// a `row_chain` through those rows or their elements. A close drains each
/// chain. An empty chain's head holds its key's sentinel.
pub const Chains = struct {
    /// Redeemed routes whose exporter is this session.
    redeemed_routes: model.CapabilityRouteId = routes.no_route,
    /// Foreign-import routes whose home is this session.
    foreign_routes: model.CapabilityRouteId = routes.no_route,
    /// Inline Passable batches whose recipient is this session.
    recipient_batches: passable.BatchId = .none,
    /// Gifts and promises of inline Passable batches whose home is this
    /// session.
    batch_homes: passable.Occurrence = .none,
    /// Pending withdrawals this session's exporter will answer, by answer
    /// position.
    withdrawals: u64 = withdrawals.no_answer,
    /// Promise proxies whose home is this session, by wire position.
    proxy_homes: ?u64 = null,
    /// Promise-proxy recipients that are this session.
    proxy_recipients: topology.RecipientKey = .none,
};

/// The session `removePeer` is removing, whose slot has left `peers` while
/// rows that name it remain to drain.
pub const Removing = struct {
    peer: PeerHandle,
    chains: *Chains,
};

/// The chain heads of a session a chained Node row names. A chained row's
/// session is a member, or is the one `removePeer` is removing.
pub fn chainsOf(self: *Node, peer_handle: PeerHandle) *Chains {
    if (self.peers.getPtr(peer_handle)) |slot| return &slot.chains;
    const removing = self.removing orelse unreachable;
    if (removing.peer != peer_handle) unreachable;
    return removing.chains;
}

/// Register one Node-owned, heap-pinned negotiating peer.
///
/// The embedder builds its live connection over `node.peer(id)`, whose address
/// remains stable for the membership lifetime. Negotiation options are applied
/// at construction, so the host never mutates session authority after the fact.
///
/// Export-range capacity and the range itself are acquired before membership
/// becomes visible. Every failure unwinds the peer and range, and the row
/// commits last, so a failed registration spends no handle.
pub fn registerPeer(self: *Node, options: engine.Peer.NegotiatingOptions) !PeerHandle {
    if (self.peers.full()) return error.CapabilitySpaceExhausted;
    try self.visits.ensureTotalCapacity(self.allocator, self.peers.count() + 1);
    const new_peer = try self.allocator.create(engine.Peer);
    new_peer.* = engine.Peer.initNegotiatingWith(self.allocator, options);
    errdefer {
        new_peer.node_services = .none;
        new_peer.deinit();
        self.allocator.destroy(new_peer);
    }
    try export_ranges.applyExportRange(self, new_peer);
    errdefer export_ranges.recycleExportBase(self, new_peer.session_state.exports.base);

    const handle = try self.peers.mint(self.allocator, .{ .peer = new_peer, .ownership = .node_owned });
    new_peer.keyWireTables(
        wire_hash.multiplier(self.wire_hash_secret, handle.int()),
        wire_hash.bearerSecret(self.wire_hash_secret, handle.int()),
    );
    new_peer.node_services = .of(self, handle);
    return handle;
}

/// Register an embedder-owned, stably pinned peer without taking ownership.
///
/// This is how a peer-owning completion loop joins Node routing without
/// surrendering its inline peer. The embedder must keep it alive until removal.
/// Node detaches services and membership but never frees the peer itself.
pub fn registerPeerOver(self: *Node, adopted: *engine.Peer) !PeerHandle {
    if (self.peers.full()) return error.CapabilitySpaceExhausted;
    try self.visits.ensureTotalCapacity(self.allocator, self.peers.count() + 1);
    try export_ranges.applyExportRange(self, adopted);
    errdefer export_ranges.recycleExportBase(self, adopted.session_state.exports.base);
    const handle = try self.peers.mint(self.allocator, .{ .peer = adopted, .ownership = .borrowed });
    adopted.keyWireTables(
        wire_hash.multiplier(self.wire_hash_secret, handle.int()),
        wire_hash.bearerSecret(self.wire_hash_secret, handle.int()),
    );
    adopted.node_services = .of(self, handle);
    return handle;
}

/// Remove one live peer and retire every Node fact that names its generation.
///
/// Cleanup remains allocation-free after membership disappears. Each child
/// authority owns its rows. This function fixes the ordering between them and
/// frees the peer only when the membership row says the Node owns it.
/// The handle's generation is spent with the row, so a stale routed reference
/// can only fail closed and can never acquire a later session's meaning.
pub fn removePeer(self: *Node, peer_handle: PeerHandle) void {
    freeDetached(self, detachPeer(self, peer_handle) orelse return);
}

/// Free a Peer `detachPeer` returned.
pub fn freeDetached(self: *Node, detached: *engine.Peer) void {
    detached.deinit();
    self.allocator.destroy(detached);
}

/// Queue `peer_handle` for the driver's next visit, once however often it is
/// asked. This cannot fail or lose the request: registration reserved a seat for
/// every live Peer, a take keeps that storage, and a Peer holds one seat at most.
pub fn requestVisit(self: *Node, peer_handle: PeerHandle) void {
    const slot = self.peers.getPtr(peer_handle) orelse return;
    if (slot.visit_requested) return;
    slot.visit_requested = true;
    self.visits.pushReserved(peer_handle);
}

/// The next session that asked for a visit, or null.
pub fn takeVisit(self: *Node) ?PeerHandle {
    const peer_handle = self.visits.pop(self.allocator) orelse return null;
    self.peers.getPtr(peer_handle).?.visit_requested = false;
    return peer_handle;
}

pub fn hasVisit(self: *const Node) bool {
    return self.visits.peek() != null;
}

/// End a session's membership as `removePeer` does. A Peer the Node owned is
/// closed and returned for a holder that still reads it, which frees it with
/// `freeDetached`. An adopted Peer stays as its owner has it, so this returns
/// null for one.
pub fn detachPeer(self: *Node, peer_handle: PeerHandle) ?*engine.Peer {
    // Nothing this call reaches removes a peer.
    std.debug.assert(self.removing == null);
    const live = (self.peers.getPtr(peer_handle) orelse return null).peer;
    // A recipient batch carries a reservation charged on this exact Peer.
    // Retire it while the Peer is still alive; exporter-side failures are
    // projected only after liveness disappears, so a retry cannot route back
    // through the closing exporter.
    Internal.retireInlinePassableRecipientBatchesForPeer(self, peer_handle);
    // Receiver-side dependencies must leave while the services back-pointer
    // is valid. This also makes an adopted peer safe to deinit later.
    live.detachNodeServices();
    var removed = self.peers.fetchRemove(peer_handle) orelse return null;
    if (removed.visit_requested) {
        const waiting = std.mem.findScalar(PeerHandle, self.visits.unpopped(), peer_handle).?;
        _ = self.visits.removeUnpopped(waiting);
    }
    const removing: Removing = .{ .peer = peer_handle, .chains = &removed.chains };
    self.removing = &removing;
    defer self.removing = null;
    // Mark only receivers that name this exact Gifter-Exporter session after
    // liveness disappears, so their retry observes closure.
    Internal.markGifterHandoffsChanged(self, peer_handle);
    // Give the range back before the peer goes, while it remains the only
    // record of the range this session held. Reclamation makes the slot bound
    // live sessions rather than all sessions over the Node's lifetime.
    export_ranges.recycleExportBase(self, removed.peer.session_state.exports.base);
    gift_recipe.removeForPeer(self, peer_handle);

    exporter_cache.evictChain(self, removed.cached_identity);
    Internal.failWithdrawsForPeer(self, peer_handle);
    // Home-owned staged Passable work must fail while its foreign routes still
    // identify the exact projections and escrows that need retirement.
    Internal.failInlinePassableBatchesForHome(self, peer_handle);

    routes.removeForPeer(self, .redeemed, peer_handle);
    routes.removeForPeer(self, .foreign_imports, peer_handle);
    // Proxies are last: their retirement may inspect route liveness, and no
    // later home fire may relay onto a peer or route generation now gone.
    Internal.sweepPromiseProxiesForPeer(self, peer_handle);
    if (removed.ownership != .node_owned) return null;
    // Its services are gone, so this close reaches no table of the Node.
    removed.peer.closeSession();
    return removed.peer;
}

/// The live peer for `peer_handle`, or null after membership retirement. Presence
/// in the membership map is the sole liveness marker used by routing.
pub fn peer(self: *Node, peer_handle: PeerHandle) ?*engine.Peer {
    const slot = self.peers.getPtr(peer_handle) orelse return null;
    return slot.peer;
}
