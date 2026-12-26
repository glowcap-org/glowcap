//! Host-owned capability promises: a signed handoff give that appears inline in
//! a Passable value, a partner's pending answer passed as an argument, or a
//! public Host vow passed as one (ADR-0068).
//!
//! The Node owns cross-session redemption, the answer's own session owns its
//! settlement, and the vow row owns its fire. A promise carries the application
//! identity that exists while any is pending and the eventual settlement: a
//! Host capability, data, or a break. The row contract shared with Host storage
//! lives in `capability_promise/row.zig`, the answer subscription in
//! `capability_promise/answer.zig`, the vow watcher in
//! `capability_promise/vow.zig`, the queued operations in
//! `capability_promise/operations.zig`, the session a refused settlement
//! waits on in `capability_promise/pressure.zig`, the walk over a chain of settled
//! promises in `capability_promise/chain.zig`, the bounds on reading
//! settled data in `capability_promise/settled_data.zig`, and the retiring
//! of a row nothing holds in `capability_promise/release.zig`.

const std = @import("std");
const identity = @import("host/capabilities/identity.zig");

const engine = @import("engine");
const model = @import("model");
const capability = @import("capability.zig");
const value_mod = @import("value.zig");
const promise_answer = @import("capability_promise/answer.zig");
const promise_chain = @import("capability_promise/chain.zig");
const origins = @import("capability_promise/origins.zig");
const promise_operations = @import("capability_promise/operations.zig");
const promise_pressure = @import("capability_promise/pressure.zig");
const promise_projection = @import("capability_promise/projection.zig");
const promise_release = @import("capability_promise/release.zig");
const promise_row = @import("capability_promise/row.zig");
const promise_vow = @import("capability_promise/vow.zig");
const settled_data = @import("capability_promise/settled_data.zig");
const host_mod = @import("host.zig");
const host_pump = @import("host/pump.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const Row = promise_row.Row;

pub const prepareProjection = promise_projection.prepare;
pub const ProjectionReceipt = promise_projection.Receipt;
pub const liftAnswer = promise_answer.lift;
pub const liftNearPromise = promise_answer.liftNearPromise;
pub const vowCapability = promise_vow.vowCapability;
pub const stageVowSettlement = promise_vow.stage;
pub const stageHeldSettlement = promise_vow.stageHeld;
pub const stageLocalSettlement = promise_vow.stageLocal;
pub const vowPromiseAwaitsStaging = promise_vow.awaitsStaging;
pub const listenSettled = promise_answer.listenSettled;
pub const settledAnswerTarget = promise_answer.settledTarget;
pub const RemoteTarget = @import("capability_promise/answer_outcome.zig").RemoteTarget;
pub const vowMoved = origins.moveVow;
pub const ChainEnd = promise_chain.ChainEnd;
pub const chainEnd = promise_chain.chainEnd;
pub const pendingEnd = promise_chain.pendingEnd;
const chainRefusal = promise_chain.chainRefusal;
pub const resolvedRef = promise_chain.resolvedRef;
pub const SettledRoom = settled_data.Room;
pub const abandon = promise_release.abandon;
pub const retireProvisionalData = promise_release.retireProvisionalData;
pub const queueSendValues = promise_operations.queueSendValues;
pub const queueTellValues = promise_operations.queueTellValues;
pub const queueListen = promise_operations.queueListen;
pub const queueLocal = promise_operations.queueLocal;
pub const queuedCancel = promise_operations.queuedCancel;
pub const TurnQueue = @import("capability_promise/staging.zig").TurnQueue;
const dispatchQueuedOperations = promise_operations.dispatchQueuedOperations;
const refuseOperationTerminal = promise_operations.refuseOperationTerminal;
const retireOperationTerminal = promise_operations.retireOperationTerminal;

pub fn checkLinks(self: *Host) void {
    if (comptime !@import("builtin").is_test) return;
    promise_projection.checkLinks(self);
    promise_answer.checkCharges(self);
    origins.checkLists(self);
    self.promise_queues.check(self);
}

/// Turn one inline signed give into an immediately usable Host identity and
/// start the same Node redemption transaction returned handoffs use. The row
/// is installed before the Node can queue a terminal action. Every refusal
/// before that point rolls both authorities back.
pub fn liftInlineGive(
    self: *Host,
    session: *HostSession,
    give: model.view.HandoffGive,
) !Host.CapabilityLift {
    const pending = self.pending_inline_gives.get(session.peer_handle) orelse 0;
    if (pending >= session.served.port.peer.session_state.limits.max_pending_withdraws)
        return error.PendingWithdrawCapExceeded;
    try self.pending_inline_gives.ensureUnusedCapacity(self.allocator, 1);
    var projected = try engine.handoff_recipient.projectGiveForRedeem(self.allocator, give);
    defer projected.deinit(self.allocator);

    // The Node's acceptance is fallible and comes after the row exists, so
    // the id commits by hand once the Node has it.
    const id = (try reserveRow(self)).id;
    const ref = try self.capabilities.retainTarget(self.allocator, .{ .deferred = id });
    var ref_live = true;
    errdefer if (ref_live) {
        _ = self.capabilities.release(self.allocator, ref, 1) catch unreachable;
    };

    self.capability_promises.putAssumeCapacity(id, .{
        .origin = .{ .inline_give = session.peer_handle },
    });
    errdefer std.debug.assert(self.capability_promises.remove(id));
    const locator = switch (projected.locator) {
        .uri => |uri| uri,
        .absent, .malformed => "",
    };
    try self.node.acceptInlineGive(
        session.peer_handle,
        @backingInt(id),
        projected.bytes() orelse "",
        locator,
    );
    self.capability_promise_ids.commit(@backingInt(id));
    origins.link(self, id, self.capability_promises.getPtr(id).?);
    ref_live = false;
    const seat = self.pending_inline_gives.getOrPutAssumeCapacity(session.peer_handle);
    if (!seat.found_existing) seat.value_ptr.* = 0;
    seat.value_ptr.* += 1;
    return .{ .ref = ref, .claimed_wire_retain = false };
}

/// The `promise_settled` action: what a promise stands for has settled, or a
/// session that refused part of the settlement has room again. A row that
/// holds its settlement goes on from where it stopped, whatever its origin.
pub fn finishSettlement(self: *Host, id: capability.PromiseId) !host_pump.ActionOutcome {
    const row = self.capability_promises.getPtr(id) orelse return .done;
    switch (row.state) {
        .pending => return switch (row.origin) {
            .answer => promise_answer.settle(self, id),
            // A vow publishes only after staging, and an inline give settles
            // through the Node's own `settle` action.
            .vow, .inline_give => unreachable,
        },
        .settling => |lifted| return fulfillLifted(self, id, lifted),
        .settling_data => return promise_answer.finishData(self, id),
        // A promise passed after it broke owes the new projection its break
        // (`promise_projection.prepare`). The break rewrites the row's copy,
        // so the reason leaves it first.
        .breaking, .broken => |*held| {
            const failure = held.*;
            return breakPromise(self, id, failure.broken());
        },
        .fulfilled, .fulfilled_data => return .done,
    }
}

/// Work joining a pending row waits for its origin. Once settlement has
/// begun, earlier work may be parked on a different session. Reserve a wake
/// for the new work and publish it only when its owner commits.
pub const Settlement = enum {
    /// The origin or an earlier operation in this turn already owes the wake.
    covered,
    reserved,

    pub fn reserve(host: *Host, row: *const Row) error{OutOfMemory}!Settlement {
        if (row.state == .pending) return .covered;
        try host.node.reservePromiseSettlement();
        return .reserved;
    }

    pub fn cancel(self: Settlement, host: *Host) void {
        if (self == .reserved) host.node.releasePromiseSettlement();
    }

    pub fn commit(self: Settlement, host: *Host, id: capability.PromiseId) void {
        if (self == .reserved) host.node.publishPromiseSettled(@backingInt(id));
    }
};

/// A promise row about to exist. Its id is known and the registry has room,
/// so an origin's own fallible work can name the id before `commit` publishes
/// the row with one application retain on it. Nothing is committed until then.
pub const RowReservation = struct {
    id: capability.PromiseId,

    pub fn commit(self: RowReservation, host: *Host, row: Row) !Host.CapabilityLift {
        const ref = try host.capabilities.retainTarget(host.allocator, .{ .deferred = self.id });
        host.capability_promises.putAssumeCapacity(self.id, row);
        if (row.state.awaitsSettlement()) origins.link(host, self.id, host.capability_promises.getPtr(self.id).?);
        host.capability_promise_ids.commit(@backingInt(self.id));
        return .{ .ref = ref, .claimed_wire_retain = false };
    }
};

pub fn reserveRow(self: *Host) !RowReservation {
    const id: capability.PromiseId = @fromBackingInt(self.capability_promise_ids.peek() orelse
        return error.CapabilitySpaceExhausted);
    try self.capability_promises.ensureUnusedCapacity(self.allocator, 1);
    return .{ .id = id };
}

/// One more application retain on a promise that already exists for its
/// origin. A row the application had let go of is wanted again.
pub fn retainShared(self: *Host, id: capability.PromiseId) !Host.CapabilityLift {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    const ref = try self.capabilities.retainTarget(self.allocator, .{ .deferred = id });
    row.abandoned = false;
    return .{ .ref = ref, .claimed_wire_retain = false };
}

/// A row reached its settlement or broke: release what its origin held for
/// the wait. An answer drops its subscription, and a vow drops its watch.
pub fn finishOrigin(self: *Host, id: capability.PromiseId, row: *Row) void {
    origins.unlink(self, id, row);
    switch (row.origin) {
        .answer => |*answer| promise_answer.finished(self, answer),
        .vow => |*vow| promise_vow.finished(self, id, vow),
        .inline_give => {},
    }
}

fn settledPending(self: *Host, row: *const Row) void {
    const introducing_peer = switch (row.origin) {
        .inline_give => |peer_handle| peer_handle,
        .answer, .vow => return,
    };
    const count = self.pending_inline_gives.getPtr(introducing_peer).?;
    count.* -= 1;
    if (count.* == 0) std.debug.assert(self.pending_inline_gives.remove(introducing_peer));
}

/// Resolve the Node's routed capability into the ordinary Host capability the
/// promise row owns. The Node action is only consumed after this succeeds or
/// the promise breaks. The retry set is `retriesLater`: allocation failure
/// leaves the exact settlement retryable, and work that outbound pressure
/// refuses stays on the row and waits on the session that refused it
/// (`promise_pressure.settleRefusal`). A route or session that is gone, and
/// every other refusal of the lift, such as a condemned exporter session,
/// never clears, so the promise breaks with its name. An exporter that named
/// the import under a conflicting kind is condemned too (`liftRoute`).
pub fn fulfill(self: *Host, id: capability.PromiseId, route_id: model.CapabilityRouteId) !host_pump.ActionOutcome {
    const row = self.capability_promises.getPtr(id) orelse {
        discardRoute(self, route_id);
        return .done;
    };
    const lifted = switch (row.state) {
        .pending => blk: {
            const lifted = liftRoute(self, route_id) catch |err| return breakUnlessRetried(self, id, err);
            row.state = .{ .settling = lifted };
            settledPending(self, row);
            self.commitCapabilityLift(lifted);
            break :blk lifted;
        },
        .settling => |prepared| prepared,
        .breaking => {
            discardRoute(self, route_id);
            return resumeBreak(self, id);
        },
        .settling_data, .fulfilled, .fulfilled_data, .broken => {
            discardRoute(self, route_id);
            return .done;
        },
    };
    return fulfillLifted(self, id, lifted);
}

/// Give back a redeemed route whose settlement has no one left to take it:
/// the import the exporter's answer retained, and the Node row that names it.
/// A route already lifted or retired is left alone.
pub fn discardRoute(self: *Host, route_id: model.CapabilityRouteId) void {
    const route = self.node.routeCapability(route_id) orelse return;
    const session = self.sessions.get(route.peer_handle) orelse return;
    self.discardCapabilityObservation(session, .{ .routed = .{ .id = route_id } });
}

fn liftRoute(self: *Host, route_id: model.CapabilityRouteId) !Host.CapabilityLift {
    const route = self.node.routeCapability(route_id) orelse return error.UnknownCapability;
    const session = self.sessions.get(route.peer_handle) orelse return error.UnknownCapability;
    return self.liftCapabilityTracked(session, .{ .routed = .{ .id = route_id } }) catch |err| {
        // The exporter's violation leaves the route and the import behind it
        // held, with no Host row to release them. Its teardown does.
        if (err == error.ImportKindConflict)
            identity.refuseCapabilityObservation(self, session, err);
        return err;
    };
}

/// Finish a promise whose settled capability is lifted and held in its
/// `settling` state: project it, dispatch what was queued, then settle the
/// row. Shared by inline-give redemption and answer settlement.
pub fn fulfillLifted(self: *Host, id: capability.PromiseId, lifted: Host.CapabilityLift) !host_pump.ActionOutcome {
    const resolved = lifted.ref;
    if (chainRefusal(self, id, resolved)) |message| {
        // The row stops claiming the lift before its release, which may
        // abandon rows along the chain, and the break then sees no lift.
        const failure = Row.Failure.init(engine.Broken.unnamed(message));
        const row = self.capability_promises.getPtr(id) orelse return .done;
        row.state = .{ .breaking = failure };
        self.releaseCapabilityTerminalNested(resolved);
        return breakPromise(self, id, failure.broken());
    }
    // Operations first: a listen settled in place runs an in-process
    // listener, which may pass the promise on and owe one more projection.
    // A projection that ends its recipient's session runs listeners too, and
    // the row still takes their operations, so the pair runs until both are
    // drained.
    while (true) {
        if (try dispatchQueuedOperations(self, id, resolved)) |waits| return waits;
        try settleProjections(self, id, resolved);
        const row = self.capability_promises.getPtr(id) orelse return .done;
        if (row.hasOperations()) continue;
        // Each projection left waits on the session that refused it.
        if (row.projections.items.len != 0) return .done;
        finishOrigin(self, id, row);
        return completeFulfilled(self, id, resolved);
    }
}

/// The data a promise settled to, through promises that settled to other
/// promises. Null when the chain ends anywhere else.
pub fn settledData(self: *Host, id: capability.PromiseId) ?*const value_mod.Value {
    var row = self.capability_promises.getPtr(id) orelse return null;
    if (row.state == .fulfilled) {
        // A chain past the bound reads as no data, as a broken promise does.
        const end = chainEnd(self, row.state.fulfilled) orelse return null;
        const target = self.capabilities.resolve(end.ref) orelse return null;
        if (target != .deferred) return null;
        row = self.capability_promises.getPtr(target.deferred) orelse return null;
    }
    return switch (row.state) {
        .fulfilled_data => |*data| &data.value,
        .pending, .settling, .settling_data, .breaking, .broken, .fulfilled => null,
    };
}

/// Both kinds of fulfillment leave a drained row or retire it before
/// releasing the result. A release can invoke listeners that grow the map.
pub fn prepareFulfillment(self: *Host, id: capability.PromiseId, row: *Row) bool {
    if (row.abandoned) {
        discardDrained(self, id, row);
        return false;
    }
    freeDrainedQueues(self, row);
    return true;
}

fn freeDrainedQueues(self: *Host, row: *Row) void {
    std.debug.assert(row.projections.items.len == 0);
    std.debug.assert(!row.hasOperations());
    row.projections.deinit(self.allocator);
    row.projections = .empty;
    var drained = row.takeOperations();
    drained.deinit(self.allocator);
}

pub fn discardDrained(self: *Host, id: capability.PromiseId, row: *Row) void {
    freeDrainedQueues(self, row);
    removeRow(self, id, row);
}

/// Take a row out of the registry, with what the row itself was charged.
fn removeRow(self: *Host, id: capability.PromiseId, row: *const Row) void {
    switch (row.origin) {
        .answer => |answer| promise_answer.returnSeat(self, answer),
        .inline_give, .vow => {},
    }
    std.debug.assert(self.capability_promises.remove(id));
}

pub fn completeFulfilled(self: *Host, id: capability.PromiseId, ref: capability.Ref) host_pump.ActionOutcome {
    const row = self.capability_promises.getPtr(id) orelse return .done;
    if (prepareFulfillment(self, id, row)) {
        row.state = .{ .fulfilled = ref };
    } else {
        self.releaseCapabilityTerminalNested(ref);
    }
    return .done;
}

/// The next projection owed to a live recipient below `next`, newest first,
/// leaving `next` at its index. The ones at `next` and above are refused and
/// wait already. A projection whose recipient has already closed or left is
/// dropped on the way. The shell may remain indexed until its transport
/// retires. Only a live wire can receive a resolution.
pub fn nextOwedProjection(self: *Host, id: capability.PromiseId, row: *Row, next: *usize) ?struct { projection: Row.Projection, recipient: *HostSession } {
    while (next.* != 0) {
        next.* -= 1;
        const projection = row.projections.items[next.*];
        if (self.sessions.get(projection.peer_handle)) |recipient| {
            if (recipient.wireLive()) return .{ .projection = projection, .recipient = recipient };
        }
        _ = promise_projection.removeAt(self, id, row, next.*);
    }
    return null;
}

/// Project the settled capability to every recipient it was promised to,
/// newest first. One that outbound pressure refuses keeps its projection owed
/// and waits on the session that refused, and the rest go on. A recipient that
/// cannot hold the capability hears the refusal as its break, and one that
/// cannot hear the break either ends (`endProjection`).
fn settleProjections(self: *Host, id: capability.PromiseId, resolved: capability.Ref) !void {
    var row = self.capability_promises.getPtr(id) orelse return;
    var next = row.projections.items.len;
    while (nextOwedProjection(self, id, row, &next)) |owed| {
        projectCapability(self, owed.recipient, owed.projection, resolved) catch |err| {
            row = try refuseProjection(self, id, row, &next, owed.recipient, .{ .capability = resolved }, err) orelse return;
            continue;
        };
        host_pump.markDirty(self, owed.projection.peer_handle);
        _ = promise_projection.removeAt(self, id, row, next);
    }
}

/// Handle the refusal of the projection at `next`, which was to carry
/// `value`. Pressure leaves it owed and waiting. Any other refusal, one no
/// session's room would clear included, is told to the recipient as its
/// break. The row is returned as the walk goes on with it, null once it is
/// gone. `promise_pressure.Refusal` says why the cause is `anyerror`.
pub fn refuseProjection(
    self: *Host,
    id: capability.PromiseId,
    row: *Row,
    next: *usize,
    recipient: *HostSession,
    value: value_mod.Value,
    err: anyerror,
) host_pump.RetryError!?*Row {
    const refusal = switch (try promise_pressure.settleRefusal(self, id, recipient.peer_handle, &.{value}, err)) {
        .waits => return row,
        .lasting => |cause| cause,
    };
    breakAnswerTarget(self, recipient, row.projections.items[next.*].answer_target, engine.Broken.unnamed(@errorName(refusal))) catch |break_err| {
        return switch (try promise_pressure.settleRefusal(self, id, recipient.peer_handle, &.{}, break_err)) {
            .waits => row,
            .lasting => |cause| endProjection(self, id, row, next, recipient, cause),
        };
    };
    _ = promise_projection.removeAt(self, id, row, next.*);
    return row;
}

/// Lower the capability into the recipient's session and resolve the
/// projection with it. The prepared lift rolls back on every refusal, so the
/// projection stays owed (ADR-0017).
fn projectCapability(self: *Host, recipient: *HostSession, projection: Row.Projection, resolved: capability.Ref) !void {
    var prepared = try self.prepareCapability(recipient, resolved);
    defer prepared.deinit();
    switch (try self.interceptFulfilledReference(recipient, projection.answer_target, prepared.reference())) {
        .claimed => {},
        .resolve => |projected| try recipient.served.port.peer.sendAnswerTargetResolutionViewCopying(
            projection.answer_target,
            model.view.Resolution{ .fulfill = projected },
        ),
    }
    _ = prepared.commit();
}

/// Resolve the answer `recipient` waits on at `target` broken, with the
/// reason it hears. A projection and a served answer both end here.
pub fn breakAnswerTarget(self: *Host, recipient: *HostSession, target: engine.AnswerTarget, reason: engine.Broken) !void {
    var buffer: [engine.Broken.diagnostic_capacity]u8 = undefined;
    try recipient.served.port.peer.sendAnswerTargetResolutionCopying(
        target,
        .{ .@"break" = .{ .message = reason.render(&buffer) } },
    );
    host_pump.markDirty(self, recipient.peer_handle);
}

/// End the projection at `next`, whose recipient refused its settlement for
/// good: an error outside the retry set, or any error in a terminal break,
/// which has no later pump. The projection leaves the row first. A target
/// that is gone has nobody left to tell. Otherwise the recipient still waits
/// and can never hear, so its session ends with the cause. Ending a session
/// fires listeners that may grow or rehash the rows, so the row is fetched
/// again, null once it is gone, and the walk starts over on what is left.
/// `promise_pressure.Refusal` says why the cause is `anyerror`.
fn endProjection(self: *Host, id: capability.PromiseId, row: *Row, next: *usize, recipient: *HostSession, err: anyerror) ?*Row {
    _ = promise_projection.removeAt(self, id, row, next.*);
    if (!engine.Peer.answerTargetGone(err)) {
        host_pump.endSession(self, recipient, err);
    }
    const left = self.capability_promises.getPtr(id) orelse return null;
    next.* = left.projections.items.len;
    return left;
}

/// Break the promise toward every projection and every queued operation. A
/// recipient whose outbound pressure refuses the break keeps its projection
/// owed and waits on its own room, and the row holds the reason until then. A
/// row that already broke breaks the projections owed since.
pub fn breakPromise(self: *Host, id: capability.PromiseId, reason: engine.Broken) !host_pump.ActionOutcome {
    return breakPromiseImpl(self, id, reason, false);
}

/// The answer to a refusal met while settling `id`, before its row changed
/// state. One that clears with time (`host_pump.retriesLater`) returns, so the
/// action stays for a later pass. Any other breaks the promise with its name,
/// since repeating the action could not change it. The refusal keeps its own
/// error set, so the caller's set gains only what it could already return.
pub fn breakUnlessRetried(self: *Host, id: capability.PromiseId, err: anytype) !host_pump.ActionOutcome {
    if (host_pump.retriesLater(err)) return err;
    return breakPromise(self, id, engine.Broken.unnamed(@errorName(err)));
}

/// Finish the break a row holds in its `breaking` state: one a vow staged,
/// or one a refused settle began and a full recipient has yet to hear.
pub fn resumeBreak(self: *Host, id: capability.PromiseId) !host_pump.ActionOutcome {
    const row = self.capability_promises.getPtr(id) orelse return .done;
    // The break replaces the row's copy, so the reason leaves it first.
    const failure = row.state.breaking;
    return breakPromise(self, id, failure.broken());
}

fn breakPromiseImpl(
    self: *Host,
    id: capability.PromiseId,
    reason: engine.Broken,
    terminal: bool,
) !host_pump.ActionOutcome {
    var row = self.capability_promises.getPtr(id) orelse return .done;
    var settling_ref: ?capability.Ref = null;
    var settling_data: ?Row.SettledData = null;
    switch (row.state) {
        .pending, .breaking, .broken => {},
        .settling => |lifted| if (terminal) {
            settling_ref = lifted.ref;
        } else return .done,
        .settling_data => |data| if (terminal) {
            settling_data = data;
        } else return .done,
        .fulfilled, .fulfilled_data => return .done,
    }
    const was_pending = row.state == .pending;
    const origin_peer = row.origin.peer();
    var next = row.projections.items.len;
    while (nextOwedProjection(self, id, row, &next)) |owed| {
        breakAnswerTarget(self, owed.recipient, owed.projection.answer_target, reason) catch |err| {
            // A terminal break has no later pump, so even pressure ends it.
            const refusal = if (terminal) err else switch (try promise_pressure.settleRefusal(self, id, owed.projection.peer_handle, &.{}, err)) {
                .waits => continue,
                .lasting => |cause| cause,
            };
            // One recipient that can never hear keeps no other from hearing.
            row = endProjection(self, id, row, &next, owed.recipient, refusal) orelse return .done;
            continue;
        };
        _ = promise_projection.removeAt(self, id, row, next);
    }
    const failure = Row.Failure.init(reason);
    const unheard = row.projections.items.len != 0;
    const owed = row.state.awaitsSettlement();
    if (!unheard or was_pending) row.state = if (unheard) .{ .breaking = failure } else .{ .broken = failure };
    if (was_pending) settledPending(self, row);
    if (!unheard) {
        // A previously broken promise may owe a new projection, but its
        // original subscription has already ended.
        if (owed) finishOrigin(self, id, row);
        row.projections.deinit(self.allocator);
        row.projections = .empty;
    }
    var operations = row.takeOperations();
    for (operations.unpopped()) |*op| self.promise_queues.remove(self.allocator, op.owner(), id);
    if (!unheard and row.abandoned) removeRow(self, id, row);

    if (settling_ref) |ref| self.releaseCapabilityTerminalNested(ref);
    if (settling_data) |*data| promise_answer.releaseData(self, data, origin_peer);

    for (operations.unpopped()) |pending| {
        var owned = pending;
        refuseOperationTerminal(self, &owned, error.PromiseBroken, failure.broken());
    }
    operations.deinit(self.allocator);
    return .done;
}

/// Retire every promise edge owned by a session before its Port is freed:
/// redemption authority, projections, queued sends, tells, and listeners.
pub fn sessionReleased(self: *Host, peer_handle: engine.PeerHandle, reason: []const u8) void {
    const session = self.sessions.get(peer_handle) orelse unreachable;
    if (self.pending_inline_gives.contains(peer_handle)) self.node.cancelInlineGivesForPeer(peer_handle);
    // A terminal callback can retire another row or grow the map. Read
    // the current head after each break, never a saved successor.
    while (session.promise_head != 0) {
        const id: capability.PromiseId = @fromBackingInt(session.promise_head);
        // Terminal: every projection is broken or its recipient condemned, so
        // nothing is left to wait for room.
        std.debug.assert((breakPromiseImpl(self, id, engine.Broken.unnamed(reason), true) catch unreachable) == .done);
    }

    std.debug.assert(!self.pending_inline_gives.contains(peer_handle));

    promise_projection.forgetSession(self, peer_handle);

    retireOperationsOf(self, session, reason);
}

/// Host teardown: fail every operation still waiting with no session, while
/// the Vat, the registry, and the sessions it may name are alive.
pub fn hostReleased(self: *Host, reason: []const u8) void {
    // All sessions are still live. Return answer retains and vow seats
    // in one pass across the Host, including vows with no session.
    var rows = self.capability_promises.valueIterator();
    while (rows.next()) |row| switch (row.origin) {
        .answer => |*answer| promise_answer.finished(self, answer),
        .vow => |*vow| promise_vow.forget(self, vow),
        .inline_give => {},
    };
    retireOperationsOf(self, null, reason);
}

/// Retire work owned by the closing session. At Host teardown, null
/// selects deliveries that have no session.
fn retireOperationsOf(self: *Host, session: ?*HostSession, reason: []const u8) void {
    const owner = if (session) |source| source.peer_handle else null;
    // A listener may enqueue more Host work and rehash the promise map. Detach
    // each operation that can run a listener and refetch after it returns.
    while (self.promise_queues.first(owner)) |queue| {
        const id = queue.id;
        const row = self.capability_promises.getPtr(id) orelse unreachable;
        var pending = row.withdraw(self, id, session, queue.count) orelse continue;
        retireOperationTerminal(self, &pending, engine.Broken.unnamed(reason));
    }
}

pub fn deinit(self: *Host) void {
    var rows = self.capability_promises.valueIterator();
    while (rows.next()) |row| {
        for (row.operations().unpoppedMut()) |*pending| {
            // Host destruction collapses the capability registry, every
            // session, and the Vat as one ownership barrier. Emitting wire GC
            // or releasing actor roots here would address owners that the
            // outer teardown has already destroyed; free only this row's
            // private storage and let those aggregate owners deinit once.
            switch (pending.action) {
                .send, .tell => |*message| message.storage.promote(self.allocator).deinit(),
                .listen => {},
            }
        }
        row.operations().deinit(self.allocator);
        row.projections.deinit(self.allocator);
        switch (row.state) {
            .settling_data, .fulfilled_data => |*data| data.storage.promote(self.allocator).deinit(),
            .pending, .settling, .breaking, .fulfilled, .broken => {},
        }
    }
    self.promise_queues.deinit(self.allocator);
    self.capability_promises.deinit(self.allocator);
    self.capability_promises = .empty;
    self.pending_inline_gives.deinit(self.allocator);
    self.pending_inline_gives = .empty;
}
