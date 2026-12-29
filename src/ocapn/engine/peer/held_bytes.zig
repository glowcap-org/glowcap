//! How many heap bytes one Peer holds: its session's tables, the frames it
//! has read and not yet served, and what it has queued to send.
//!
//! Like the session's own total this is summed on request. A frame the Node
//! stages for another Peer is charged where it is queued.

const engine = @import("../mod.zig");
const Peer = engine.Peer;

fn listBytes(list: anytype) usize {
    return list.capacity * @sizeOf(@typeInfo(@TypeOf(list.items)).pointer.child);
}

pub fn heldBytes(self: *const Peer) usize {
    var total = self.session_state.heldBytes() + self.queuedOutboundBytes();
    total += listBytes(self.pending_send.items) + listBytes(self.outbound.items) + listBytes(self.events.items);
    for (self.events.items.items[self.events.head..]) |*event| total += event.bytes().len;
    total += self.gift_registry.retainedBytes() + self.pending_withdraw_bytes;
    total += self.pending_withdraws.capacity() * (@sizeOf(@TypeOf(self.pending_withdraws).KV) + 1);
    var groups = self.pending_withdraws.valueIterator();
    while (groups.next()) |group| total += listBytes(group.rows);
    return total;
}
