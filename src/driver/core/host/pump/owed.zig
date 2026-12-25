//! Which work the Host still holds for one partner: Node actions, queued or
//! parked on a session's pressure, whose execution can write to it. The
//! answer is read from the actions themselves, so it ends when they run.

const engine = @import("engine");
const model = @import("model");

const capability = @import("../../capability.zig");
const capability_promise = @import("../../capability_promise.zig");
const Row = @import("../../capability_promise/row.zig").Row;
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
    for (row.settlements.keys()) |id| if (settlementWritesTo(self, id, null, recipient)) return true;
    return false;
}

fn writesTo(self: *Host, action: engine.Node.Action, recipient: engine.PeerHandle) bool {
    return switch (action) {
        .fail => |failure| switch (failure.dest) {
            .served_answer => |answer| answer.recipient_peer == recipient,
            // A break ends the queued operations here, so only the partners
            // that hear it are written to.
            .deferred => |deferred| settlementWritesTo(self, @fromBackingInt(@intCast(deferred.id)), null, recipient),
            .answer => false,
        },
        .settle => |settle| switch (settle.dest) {
            .deferred => |deferred| settlementWritesTo(self, @fromBackingInt(@intCast(deferred.id)), settle.route_id, recipient),
            .answer => false,
        },
        .promise_settled => |id| settlementWritesTo(self, @fromBackingInt(@intCast(id)), null, recipient),
        // A relief returns what its session's room held back.
        .flush => |relieved| parkedOn(self, relieved, recipient),
        .dial, .cancel_dial, .retire_exporter, .need_gift_id, .release_capability => false,
    };
}

/// Whether finishing promise `id` writes to `recipient`: it is owed the
/// settlement, or operations queued on the promise go there. `redeemed` is the
/// route a gift's settle carries.
fn settlementWritesTo(self: *Host, id: capability.PromiseId, redeemed: ?model.CapabilityRouteId, recipient: engine.PeerHandle) bool {
    const row = self.capability_promises.getPtr(id) orelse return false;
    for (row.projections.items) |projection| if (projection.peer_handle == recipient) return true;
    if (!row.hasOperations()) return false;
    const target = operationsTarget(self, row, redeemed) orelse return false;
    if (target.peer_handle != recipient) return false;
    if (target.kind == .promise) return true;
    // A listen on an object settles here and writes nothing.
    for (row.operations().unpopped()) |*operation| if (operation.action != .listen) return true;
    return false;
}

/// The remote capability that operations queued on `row` go to when its
/// settlement runs. A settlement that has begun holds the capability. One that
/// has not is read from where it will come: the route a gift's settle carries,
/// or the answer the promise stands for. Null when they go to no session: the
/// promise breaks, settles to data or to an actor here, or waits on another
/// promise.
fn operationsTarget(self: *Host, row: *const Row, redeemed: ?model.CapabilityRouteId) ?capability_promise.RemoteTarget {
    switch (row.state) {
        .settling => |lifted| {
            const end = capability_promise.chainEnd(self, lifted.ref) orelse return null;
            return switch (self.capabilities.resolve(end.ref) orelse return null) {
                .remote => |remote| .{ .peer_handle = remote.peer_handle, .kind = remote.far.kind },
                .local, .deferred => null,
            };
        },
        .pending => switch (row.origin) {
            .inline_give => return .fromRoute(self.node.routeCapability(redeemed orelse return null)),
            .answer => |answer| return capability_promise.settledAnswerTarget(self, answer),
            // A vow's settlement is staged on the row before its action.
            .vow => return null,
        },
        .settling_data, .fulfilled, .fulfilled_data, .breaking, .broken => return null,
    }
}
