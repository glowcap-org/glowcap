//! Gift-id entropy ticket ownership for gifter-side handoff origination.

const std = @import("std");

const model = @import("model");
const node_mod = @import("../../../node.zig");
const passable = @import("../../passable.zig");

const Node = node_mod.Node;
const PeerHandle = @import("../../../peer_handle.zig").PeerHandle;

/// The delayed Passable occurrence completed by one gift-id draw.
pub const InlineTicket = struct {
    batch: passable.BatchId,
    gift_index: u32,
};

/// One live gift-id draw. It lives no longer than its batch row: the batch
/// finishes only after taking every ticket, and every other way out cancels
/// the batch's ticket range.
pub const Pending = struct {
    recipient_peer: PeerHandle,
    route_id: model.CapabilityRouteId,
    staged: InlineTicket,
};

/// The sole registry of live gift-id draws. It remains embedded in Node.
pub const State = struct {
    by_ticket: std.AutoHashMapUnmanaged(u64, Pending) = .empty,
};

pub fn deinit(self: *Node) void {
    self.gifts.tickets.by_ticket.deinit(self.allocator);
}

pub fn count(self: *const Node) usize {
    return self.gifts.tickets.by_ticket.count();
}

pub fn contains(self: *const Node, ticket: u64) bool {
    return self.gifts.tickets.by_ticket.contains(ticket);
}

pub fn ensureUnusedCapacity(self: *Node, count_in: u32) !void {
    try self.gifts.tickets.by_ticket.ensureUnusedCapacity(self.allocator, count_in);
}

/// Publish one already-reserved inline gift ticket after every fallible batch
/// acquisition has completed.
pub fn publishInlineAssumeCapacity(
    self: *Node,
    ticket: u64,
    recipient_peer: PeerHandle,
    route_id: model.CapabilityRouteId,
    inline_gift: InlineTicket,
) void {
    self.gifts.tickets.by_ticket.putAssumeCapacityNoClobber(ticket, .{
        .recipient_peer = recipient_peer,
        .route_id = route_id,
        .staged = inline_gift,
    });
}

pub fn take(self: *Node, ticket: u64) ?Pending {
    return if (self.gifts.tickets.by_ticket.fetchRemove(ticket)) |removed|
        removed.value
    else
        null;
}

/// Cancel exactly one inline batch's tickets, the `ticket_count` ids from
/// `first_ticket` it published. A ticket already taken has left the table,
/// and the Node never issues its id again.
pub fn cancelBatch(self: *Node, batch: passable.BatchId, first_ticket: u64, ticket_count: usize) void {
    for (0..ticket_count) |index| {
        const removed = self.gifts.tickets.by_ticket.fetchRemove(first_ticket + index) orelse continue;
        std.debug.assert(removed.value.staged.batch == batch);
    }
}

/// Terminal owner cancellation makes already-queued entropy actions stale.
pub fn cancelAll(self: *Node) void {
    self.gifts.tickets.by_ticket.clearRetainingCapacity();
}
