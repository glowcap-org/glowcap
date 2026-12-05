//! Canonical identity -> live exporter session, the rows that let a later
//! redeem or dial for the same identity reuse that session.
//!
//! Each session's rows form one chain through `Row.next`, headed by its
//! membership slot's `cached_identity`. A row with value p exists exactly when
//! it is on p's chain. Evicting a session therefore visits only that session's
//! rows, and a lookup is one map probe.

const std = @import("std");

const node_mod = @import("../../../node.zig");
const PeerSlot = @import("../../peers/membership.zig").Slot;
const PeerHandle = @import("../../../peer_handle.zig").PeerHandle;

const Node = node_mod.Node;

pub const Row = struct {
    peer: PeerHandle,
    /// The next identity cached for the same session. Borrows that row's key.
    next: ?[]const u8,
};

/// Keys are owned by the map. Chains borrow them.
pub const Map = std.StringHashMapUnmanaged(Row);

pub fn get(self: *const Node, identity: []const u8) ?PeerHandle {
    const row = self.redeems.dials.exporters.get(identity) orelse return null;
    return row.peer;
}

/// Cache `identity` (taking ownership) for the live session in `slot`. The
/// caller reserved the row. No row for `identity` exists: every path that
/// stages a dial looks the identity up here first (`staging.existingFor`,
/// `admission.acceptGive`) and reuses a cached session instead, and joins a
/// pending dial for the identity before publishing another, which
/// `dials.publishFresh` asserts.
pub fn adopt(self: *Node, peer_handle: PeerHandle, slot: *PeerSlot, identity: []u8) void {
    self.redeems.dials.exporters.putAssumeCapacityNoClobber(identity, .{
        .peer = peer_handle,
        .next = slot.cached_identity,
    });
    slot.cached_identity = identity;
}

/// Evict every row naming `peer_handle`, a session that must not be
/// selected as an exporter again. Costs one probe per row it holds.
pub fn evictPeer(self: *Node, peer_handle: PeerHandle) void {
    const slot = self.peers.getPtr(peer_handle) orelse return;
    const head = slot.cached_identity;
    slot.cached_identity = null;
    evictChain(self, head);
}

/// Evict the chain a removed membership slot headed.
pub fn evictChain(self: *Node, head: ?[]const u8) void {
    var next = head;
    while (next) |identity| {
        const removed = self.redeems.dials.exporters.fetchRemove(identity) orelse unreachable;
        next = removed.value.next;
        self.allocator.free(removed.key);
    }
}

pub fn deinit(self: *Node) void {
    const cache = &self.redeems.dials.exporters;
    var keys = cache.keyIterator();
    while (keys.next()) |key| self.allocator.free(key.*);
    cache.deinit(self.allocator);
}
