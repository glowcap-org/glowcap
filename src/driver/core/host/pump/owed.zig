//! Which work the Host still holds for one partner: Node actions, queued or
//! parked on a session's pressure, whose execution can write to it. The
//! answer is read from the actions themselves, so it ends when they run.

const engine = @import("engine");

const capability = @import("../../capability.zig");
const capability_promise = @import("../../capability_promise.zig");
const Host = @import("../../host.zig").Host;

/// Whether an action on the Node's queue can write to `recipient`, so a drain
/// can still produce output for it.
pub fn queued(self: *Host, recipient: engine.PeerHandle) bool {
    for (self.node.queuedActions()) |action| {
        if (writesTo(self, action, recipient)) return true;
    }
    return false;
}

/// Whether any action the Host holds can write to `recipient`: a queued one,
/// or one that waits for some session's room.
pub fn held(self: *Host, recipient: engine.PeerHandle) bool {
    if (queued(self, recipient)) return true;
    var refusers = self.parked_node_actions.keyIterator();
    while (refusers.next()) |refuser| {
        if (parkedOn(self, refuser.*, recipient)) return true;
    }
    return false;
}

/// Whether the row that waits on `refuser` holds work for `recipient`.
fn parkedOn(self: *Host, refuser: engine.PeerHandle, recipient: engine.PeerHandle) bool {
    const row = self.parked_node_actions.getPtr(refuser) orelse return false;
    for (row.actions.items) |action| if (writesTo(self, action, recipient)) return true;
    for (row.settlements.keys()) |id| if (settlementWritesTo(self, id, recipient)) return true;
    return false;
}

fn writesTo(self: *Host, action: engine.Node.Action, recipient: engine.PeerHandle) bool {
    return switch (action) {
        .fail => |failure| switch (failure.dest) {
            .served_answer => |answer| answer.recipient_peer == recipient,
            .deferred => |deferred| settlementWritesTo(self, @fromBackingInt(@intCast(deferred.id)), recipient),
            .answer => false,
        },
        .settle => |settle| switch (settle.dest) {
            .deferred => |deferred| settlementWritesTo(self, @fromBackingInt(@intCast(deferred.id)), recipient),
            .answer => false,
        },
        .promise_settled => |id| settlementWritesTo(self, @fromBackingInt(@intCast(id)), recipient),
        // A relief returns what its session's room held back.
        .flush => |relieved| parkedOn(self, relieved, recipient),
        .dial, .cancel_dial, .retire_exporter, .need_gift_id, .release_capability => false,
    };
}

/// Whether finishing promise `id` writes to `recipient`: it is owed the
/// settlement, or it is the home of the capability the promise settled to and
/// operations queued on the promise go there.
fn settlementWritesTo(self: *Host, id: capability.PromiseId, recipient: engine.PeerHandle) bool {
    const row = self.capability_promises.getPtr(id) orelse return false;
    for (row.projections.items) |projection| if (projection.peer_handle == recipient) return true;
    if (row.state != .settling or !row.hasOperations()) return false;
    const end = capability_promise.chainEnd(self, row.state.settling.ref) orelse return false;
    const target = self.capabilities.resolve(end.ref) orelse return false;
    return target.peerHandle() == recipient;
}
