//! How many heap bytes one Peer holds: its session's tables, the frames it
//! has read and not yet served, and what it has queued to send.
//!
//! Like the session's own total this is summed on request. A frame the Node
//! stages for another Peer is charged where it is queued.

const engine = @import("../mod.zig");
const Peer = engine.Peer;

const Session = @import("session").Session;
const listBytes = Session.heldListBytes;

pub fn heldBytes(self: *const Peer) usize {
    return tableBytes(self) + rowBytes(self);
}

/// The same test as heldBytes() <= budget. A partner over budget on
/// tables alone cannot make every refused feed walk all its answers.
pub fn holdsAtMost(self: *const Peer, budget: usize) bool {
    const tables = tableBytes(self);
    return tables <= budget and rowBytes(self) <= budget - tables;
}

fn tableBytes(self: *const Peer) usize {
    var total = self.session_state.heldTableBytes() + self.queuedOutboundBytes();
    total += listBytes(self.pending_send.items) + listBytes(self.outbound.items) + listBytes(self.events.items);
    total += self.gift_registry.retainedBytes() + self.pending_withdraw_bytes;
    total += Session.heldMapBytes(self.pending_withdraws);
    return total;
}

fn rowBytes(self: *const Peer) usize {
    var total = self.session_state.heldRowBytes();
    for (self.events.items.items[self.events.head..]) |*event| total += event.bytes().len;
    // A burst can leave a long run of empty slots after the last group.
    const count = self.pending_withdraws.count();
    if (count == 0) return total;
    var groups = self.pending_withdraws.valueIterator();
    for (0..count) |_| total += listBytes(groups.next().?.rows);
    return total;
}
