//! Gift-id entropy ticket ownership for gifter-side handoff origination.

const std = @import("std");

const model = @import("model");
const node_mod = @import("../../../node.zig");
const passable = @import("../../passable.zig");
const membership = @import("../../peers/membership.zig");
const row_chain = @import("../../peers/row_chain.zig");

const Node = node_mod.Node;
const PeerHandle = @import("../../../peer_handle.zig").PeerHandle;

/// The delayed Passable occurrence completed by one gift-id draw.
pub const InlineTicket = struct {
    batch: passable.BatchId,
    gift_index: u32,
};

pub const Pending = struct {
    recipient_peer: PeerHandle,
    route_id: model.CapabilityRouteId,
    staged: InlineTicket,
    /// This ticket's place on its recipient's chain.
    chain: row_chain.Links(u64) = .{},
};

pub const Table = std.AutoHashMapUnmanaged(u64, Pending);
const Chain = row_chain.RowChain(Table, "chain");

/// The sole registry of live gift-id draws. It remains embedded in Node.
pub const State = struct {
    by_ticket: Table = .empty,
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
/// acquisition has completed, linked on its recipient's chain. The recipient
/// is a member.
pub fn publishInlineAssumeCapacity(
    self: *Node,
    ticket: u64,
    recipient_peer: PeerHandle,
    route_id: model.CapabilityRouteId,
    inline_gift: InlineTicket,
) void {
    const tickets = &self.gifts.tickets.by_ticket;
    const head = &membership.slotOf(self, recipient_peer).chains.gift_tickets;
    tickets.putAssumeCapacityNoClobber(ticket, .{
        .recipient_peer = recipient_peer,
        .route_id = route_id,
        .staged = inline_gift,
        .chain = Chain.link(tickets, head, ticket),
    });
}

pub fn take(self: *Node, ticket: u64) ?Pending {
    const tickets = &self.gifts.tickets.by_ticket;
    const removed = tickets.fetchRemove(ticket) orelse return null;
    unlink(self, removed.value);
    return removed.value;
}

/// Cancel exactly one inline batch's tickets, the `ticket_count` ids from
/// `first_ticket` it published for `recipient_peer`. A ticket already taken
/// has left the table, and the Node never issues its id again.
pub fn cancelBatch(
    self: *Node,
    batch: passable.BatchId,
    recipient_peer: PeerHandle,
    first_ticket: u64,
    ticket_count: usize,
) void {
    const tickets = &self.gifts.tickets.by_ticket;
    const head = &membership.slotOf(self, recipient_peer).chains.gift_tickets;
    for (0..ticket_count) |index| {
        const removed = tickets.fetchRemove(first_ticket + index) orelse continue;
        std.debug.assert(removed.value.staged.batch == batch);
        Chain.unlink(tickets, head, removed.value.chain);
    }
}

fn unlink(self: *Node, removed: Pending) void {
    const head = &membership.slotOf(self, removed.recipient_peer).chains.gift_tickets;
    Chain.unlink(&self.gifts.tickets.by_ticket, head, removed.chain);
}

/// Retire every claimed gift whose recipient membership disappeared, the
/// chain `head` held in its removed slot.
pub fn retireRecipient(self: *Node, head: *?u64, recipient_peer: PeerHandle) void {
    const tickets = &self.gifts.tickets.by_ticket;
    while (Chain.pop(tickets, head)) |_| {}
    Chain.assertDrained(tickets, recipient_peer, namesRecipient);
}

fn namesRecipient(_: u64, row: *const Pending, recipient_peer: PeerHandle) bool {
    return row.recipient_peer == recipient_peer;
}

/// Terminal owner cancellation makes already-queued entropy actions stale.
/// Every chain empties with the table.
pub fn cancelAll(self: *Node) void {
    self.gifts.tickets.by_ticket.clearRetainingCapacity();
    var slots = self.peers.valueIterator();
    while (slots.next()) |slot| slot.chains.gift_tickets = null;
}
