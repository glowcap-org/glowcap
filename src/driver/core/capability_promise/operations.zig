//! Operations an application queues against a capability promise before it
//! settles: eventual sends, tells, and listens. Each is admitted against the
//! source session, or against the Host for a send with no session
//! (`host/parked.zig`). The row owns it until settlement dispatches it here
//! onto the capability the promise settled to, and its Host vow cancels it.
//! `capability_promise.zig` retires the ones a break leaves.

const std = @import("std");

const engine = @import("engine");
const model = @import("model");
const capability = @import("../capability.zig");
const capability_lower = @import("../host/capabilities/lower.zig");
const capability_promise = @import("../capability_promise.zig");
const host_delivery = @import("../host/delivery.zig");
const host_pump = @import("../host/pump.zig");
const routing = @import("../host/capabilities/routing.zig");
const promise_pressure = @import("pressure.zig");
const promise_row = @import("row.zig");
const promise_values = @import("values.zig");
const staging = @import("staging.zig");
const host_mod = @import("../host.zig");
const PendingCancel = @import("../vows/settlement.zig").PendingCancel;
const Parked = @import("../host/parked.zig").Parked;
const value_mod = @import("../value.zig");
const vows = @import("../vows.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const Row = promise_row.Row;

/// Admit one eventual send against a promise whose exporter session does not
/// exist yet. The Host vow is public immediately. The owned values stay
/// session-neutral until redemption selects the real route.
pub fn queueSendValues(
    self: *Host,
    id: capability.PromiseId,
    source: *HostSession,
    verb: ?[]const u8,
    values: []const value_mod.Value,
    observer: ?host_delivery.Observation,
) !u64 {
    return (try queueMessage(self, id, source, .send, verb, values, observer)).?;
}

/// Admit one fire-and-forget delivery against an unresolved handoff promise.
/// There is no synthetic result. A target that later breaks or settles to
/// something that takes no message is reported where failed tells are
/// (`refuseOperationTerminal`).
pub fn queueTellValues(
    self: *Host,
    id: capability.PromiseId,
    source: *HostSession,
    verb: ?[]const u8,
    values: []const value_mod.Value,
) !void {
    _ = try queueMessage(self, id, source, .tell, verb, values, null);
}

const MessageKind = enum { send, tell };

/// Admit one delivery with no session against a pending promise. `source`
/// already owns its answer, so no vow is minted here, and the queue takes
/// one reference to its producer.
pub fn queueLocal(
    self: *Host,
    id: capability.PromiseId,
    source: Parked,
    verb: ?[]const u8,
    values: []const value_mod.Value,
) !void {
    const settlement = try prepareOperationSlot(self, id, null);
    errdefer settlement.cancel(self);
    errdefer self.promise_queues.remove(self.allocator, null, id);
    const message = try ownMessage(self, verb, values);
    append(self, id, settlement, .{
        .source = .{ .local = source },
        .finishes_seen = self.session_finishes.begun,
        .action = switch (source.answer) {
            .row, .forward => .{ .send = message },
            .none => .{ .tell = message },
        },
    });
    source.producer.retain();
}

/// Put an admitted operation on its promise's queue. `prepareOperationSlot`
/// reserved its room there and in the running turn.
fn append(self: *Host, id: capability.PromiseId, settlement: capability_promise.Settlement, operation: Row.PendingOperation) void {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    var queued = operation;
    if (self.vat.turn_depth != 0) {
        const turn = self.turn_queue.?;
        turn.promises.appendAssumeCapacity(.{ .id = id, .settlement = settlement });
        queued.stage = .{ .provisional = turn };
    } else settlement.commit(self, id);
    row.operations().pushReserved(queued);
}

/// How a row whose delivery waits on promise `id` withdraws it.
pub fn queuedCancel(id: capability.PromiseId) PendingCancel.Fallible {
    return .{ .owner = @backingInt(id), .func = cancelQueuedVow, .terminal_func = cancelQueuedVowTerminal };
}

/// Clone a message into storage the queue owns, with one Host retain per
/// capability it names.
fn ownMessage(self: *Host, verb: ?[]const u8, values: []const value_mod.Value) !Row.PendingOperation.OwnedMessage {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    var retained: std.ArrayList(capability.Ref) = .empty;
    errdefer promise_values.rollbackRetains(self, retained.items);
    const owned_verb = if (verb) |method| try arena.allocator().dupe(u8, method) else null;
    const owned_values = try promise_values.cloneForSend(self, arena.allocator(), values, &retained);
    return .{
        .storage = arena.state,
        .verb = owned_verb,
        .values = owned_values,
        .retained_capabilities = retained.items,
    };
}

fn queueMessage(
    self: *Host,
    id: capability.PromiseId,
    source: *HostSession,
    kind: MessageKind,
    verb: ?[]const u8,
    values: []const value_mod.Value,
    observer: ?host_delivery.Observation,
) !?u64 {
    const settlement = try prepareOperationSlot(self, id, source);
    errdefer settlement.cancel(self);
    errdefer self.promise_queues.remove(self.allocator, source.peer_handle, id);
    var message = try ownMessage(self, verb, values);
    errdefer {
        promise_values.rollbackRetains(self, message.retained_capabilities);
        message.storage.promote(self.allocator).deinit();
    }
    const result_vow = switch (kind) {
        .send => try self.mintDeferredVow(source, queuedCancel(id)),
        .tell => null,
    };
    if (observer) |recipient| recipient.install(self.vows.get(result_vow.?) orelse unreachable);
    append(self, id, settlement, .{
        .source = .{ .session = .{ .peer = source.peer_handle, .vow = result_vow } },
        .finishes_seen = self.session_finishes.begun,
        .action = switch (kind) {
            .send => .{ .send = message },
            .tell => .{ .tell = message },
        },
    });
    if (kind == .tell) self.beginSessionOperation(source);
    return result_vow;
}

pub fn queueListen(self: *Host, id: capability.PromiseId, source: *HostSession) !u64 {
    const settlement = try prepareOperationSlot(self, id, source);
    errdefer settlement.cancel(self);
    errdefer self.promise_queues.remove(self.allocator, source.peer_handle, id);
    const vow_id = try self.mintDeferredVow(source, queuedCancel(id));
    append(self, id, settlement, .{
        .source = .{ .session = .{ .peer = source.peer_handle, .vow = vow_id } },
        .finishes_seen = self.session_finishes.begun,
        .action = .listen,
    });
    return vow_id;
}

/// A session's operation is bounded by that session's `queue_cap`. One with
/// no session is bounded by the Host's, and its caller holds the admission.
fn prepareOperationSlot(self: *Host, id: capability.PromiseId, source: ?*HostSession) !capability_promise.Settlement {
    const queue_cap = if (source) |session| cap: {
        try self.admitSessionOperation(session);
        try self.checkSession(session);
        break :cap session.served.port.peer.limits().queue_cap;
    } else self.opts.limits.queue_cap;
    const row = self.capability_promises.getPtr(id) orelse return error.UnknownCapability;
    if (!row.state.isPending()) return error.PromiseNotPending;
    if (row.operationCount() >= queue_cap)
        return error.QueueCapExceeded;
    try row.operations().reserve(self.allocator, 1);
    try staging.reserve(self);
    const settlement = try capability_promise.Settlement.reserve(self, row);
    errdefer settlement.cancel(self);
    try self.promise_queues.add(self.allocator, if (source) |s| s.peer_handle else null, id);
    return settlement;
}

// The explicit set breaks an inferred-error dependency loop through the
// promise rows. A cancel's caller hears every refusal, and a settle keeps
// only the retry set (`releaseRetainedForSettle`). The release never pumps,
// so the caller's row and operation stay in place.
fn releaseRetainedCapabilities(self: *Host, message: *Row.PendingOperation.OwnedMessage) PendingCancel.CancelError!void {
    while (message.retained_capabilities.len != 0) {
        try self.releaseCapabilityNested(message.retained_capabilities[0], 1);
        message.retained_capabilities = message.retained_capabilities[1..];
    }
}

/// A queued operation moved to another promise row: its vow's cancel must
/// find it there.
fn reown(self: *Host, vow_id: u64, owner: capability.PromiseId) void {
    const row = self.vows.get(vow_id) orelse return;
    row.pending_cancel.fallible_no_answer.owner = @backingInt(owner);
}

/// Hand every operation still queued on `id` to the pending promise
/// `onward`, in order, behind what that promise already holds. Each moved
/// vow cancels against the new row. `queue_cap` is an admission bound: each
/// operation was admitted on the row it first queued on, and a hand-on never
/// fails one. A row past the bound after a hand-on admits nothing more until
/// it drains.
fn moveQueued(self: *Host, id: capability.PromiseId, onward: capability.PromiseId) error{OutOfMemory}!void {
    const from = self.capability_promises.getPtr(id) orelse return;
    const to = self.capability_promises.getPtr(onward) orelse unreachable;
    try reserveMove(self, from, to);
    const settlement = try capability_promise.Settlement.reserve(self, to);
    settlement.commit(self, onward);
    moveQueuedReserved(self, id, from, to, onward);
}

/// An empty destination takes the whole FIFO, including its head.
pub fn reserveMove(self: *Host, from: *const Row, to: *Row) error{OutOfMemory}!void {
    if (to.hasOperations()) try to.operations().reserve(self.allocator, from.operationCount());
}

pub fn moveQueuedReserved(self: *Host, id: capability.PromiseId, from: *Row, to: *Row, onward: capability.PromiseId) void {
    const pending = from.operations().unpopped();
    if (pending.len == 0) return;
    for (pending) |*operation| {
        self.promise_queues.move(operation.owner(), id, onward);
        if (operation.resultVow()) |vow_id| reown(self, vow_id, onward);
    }
    from.transferQueue(self, to);
}

fn cancelQueuedVow(self: *Host, vow_id: u64, owner: u64) PendingCancel.CancelError!void {
    const id: capability.PromiseId = @fromBackingInt(@intCast(owner));
    var row = self.capability_promises.getPtr(id) orelse unreachable;
    var index = row.operationForVow(vow_id);
    const pending = &row.operations().unpoppedMut()[index];
    std.debug.assert(pending.stage.waits());
    if (pending.retainedMessage()) |message| {
        try releaseRetainedCapabilities(self, message);
        row = self.capability_promises.getPtr(id) orelse unreachable;
        index = row.operationForVow(vow_id);
    }
    var owned = row.removeOperation(self, id, index);
    std.debug.assert(owned.stage.waits() and owned.resultVow() == vow_id);
    owned.deinit(self.allocator);
}

fn cancelQueuedVowTerminal(self: *Host, vow_id: u64, owner: u64) void {
    const id: capability.PromiseId = @fromBackingInt(@intCast(owner));
    const row = self.capability_promises.getPtr(id) orelse return;
    const index = row.operationForVow(vow_id);
    var owned = row.removeOperation(self, id, index);
    std.debug.assert(owned.stage.waits() and owned.resultVow() == vow_id);
    releaseRetainedCapabilitiesTerminal(self, &owned);
    owned.deinit(self.allocator);
}

/// Tell whoever waits on an operation that it will never be delivered. A
/// tell has nobody here (`refuseOperationTerminal`), and neither does an
/// operation with no session once it is delivered (`Parked.dispatch`).
fn failAnswer(self: *Host, pending: *const Row.PendingOperation, reason: engine.Broken) void {
    switch (pending.source) {
        .session => {},
        .local => |parked| parked.failForward(reason),
    }
    if (pending.resultVow()) |vow_id| if (self.vows.contains(vow_id))
        self.fireVow(vow_id, .{ .broken = reason });
}

/// A session's tell has no result vow to end the operation it began there.
fn finishTell(self: *Host, pending: *const Row.PendingOperation) void {
    if (pending.action != .tell) return;
    const source = self.sessions.get(pending.source.peer() orelse return) orelse return;
    self.finishSessionOperation(source);
}

/// Retire an operation its promise can never deliver. `err` is what a direct
/// tell to that promise is refused with. A tell queued here was admitted, so
/// its caller is gone and the Vat's observer hears of it instead. An operation
/// withdrawn by its own turn, or by the end of the session or Host that queued
/// it, is not reported, because that end is its report.
pub fn refuseOperationTerminal(self: *Host, pending: *Row.PendingOperation, err: anyerror, reason: engine.Broken) void {
    if (pending.action == .tell and !sourceEnded(self, pending)) self.vat.reportUndeliveredTell(err, reason.detail);
    retireOperationTerminal(self, pending, reason);
}

/// Whether the session that queued the operation has ended. A promise that
/// session's end breaks can hold operations from other sessions, whose
/// senders hear of that end nowhere else.
fn sourceEnded(self: *Host, pending: *const Row.PendingOperation) bool {
    const source = self.sessions.get(pending.source.peer() orelse return false) orelse return true;
    return source.lifecyclePhase().condemned();
}

/// Terminal callers detach the operation before entering this boundary:
/// releasing arguments or firing a result may invoke callbacks that mutate rows.
pub fn retireOperationTerminal(self: *Host, pending: *Row.PendingOperation, reason: engine.Broken) void {
    releaseRetainedCapabilitiesTerminal(self, pending);
    failAnswer(self, pending, reason);
    finishTell(self, pending);
    pending.deinit(self.allocator);
}

pub fn releaseRetainedCapabilitiesTerminal(self: *Host, pending: *Row.PendingOperation) void {
    const message = pending.retainedMessage() orelse return;
    while (message.retained_capabilities.len != 0) {
        self.releaseCapabilityTerminalNested(message.retained_capabilities[0]);
        message.retained_capabilities = message.retained_capabilities[1..];
    }
}

/// Release a settling operation's retained capabilities from the pump, where
/// only a refusal that clears with time keeps the operation at the queue head.
/// Any other refusal retires the rest terminally.
pub fn releaseRetainedForSettle(self: *Host, pending: *Row.PendingOperation) host_pump.RetryError!void {
    const message = pending.retainedMessage() orelse return;
    releaseRetainedCapabilities(self, message) catch |err| {
        if (host_pump.retriesLater(err)) return @errorCast(err);
        // tolerant: the refusal's name is lost. The terminal path tries each
        // release again and, for one that still refuses, closes a live home,
        // closes nothing for a home that is gone, and gives back its retain once.
        releaseRetainedCapabilitiesTerminal(self, pending);
    };
}

/// Dispatch every operation queued against the promise while it was
/// pending. A directly settled listen may run an in-process vow listener, so
/// the row is refetched after every operation instead of holding a pointer
/// across code that may release this promise or rehash the Host tables.
///
/// Operations keep their order, so one that outbound pressure refuses holds
/// the rest behind it and waits on the session that refused. It holds the
/// promise's projections as well: a partner told what the promise settled to
/// could reach the target ahead of a message it queued here.
pub fn dispatchQueuedOperations(self: *Host, id: capability.PromiseId, resolved: capability.Ref) !?host_pump.ActionOutcome {
    // Settled to a promise that is still pending: the work waits there.
    if (capability_promise.pendingEnd(self, resolved)) |onward| {
        try moveQueued(self, id, onward);
        return null;
    }
    while (true) {
        const current = self.capability_promises.getPtr(id) orelse return null;
        if (!current.hasOperations()) return null;
        const pending = &current.operations().unpoppedMut()[0];
        // The pump runs between turns, never inside one (`staging.zig`).
        std.debug.assert(pending.stage != .provisional);
        if (pending.stage == .queued) switch (dispatchQueued(self, id, current, pending, resolved) catch |err| {
            const refusal = switch (try refuseOperation(self, id, pending, resolved, err)) {
                .waits => return .done,
                .lasting => |cause| cause,
            };
            // The operation cannot reach what the promise settled to, as a
            // send to the capability itself could not. Its vow hears why.
            var owned = current.removeOperation(self, id, 0);
            refuseOperationTerminal(self, &owned, refusal, engine.Broken.unnamed(@errorName(refusal)));
            continue;
        }) {
            .dispatched => {},
            .settled_in_place => continue,
            .local_queue_full => return .local_queue_full,
        };
        releaseRetainedForSettle(self, pending) catch |err| {
            switch (try refuseOperation(self, id, pending, resolved, err)) {
                .waits => return .done,
                // tolerant: no session's room admits the release, so it ends
                // as any other refused release does (`releaseRetainedForSettle`).
                .lasting => releaseRetainedCapabilitiesTerminal(self, pending),
            }
        };
        finishTell(self, pending);
        pending.deinit(self.allocator);
        current.advanceOperation(self, id);
    }
}

/// Sort the refusal of the operation at the head of its queue
/// (`promise_pressure.settleRefusal`). A wait leaves it there until the session
/// that refused it has room: the one that carries it, which is its target's
/// home or the session that queued it for a local target, or the home of a
/// promise its message names. `promise_pressure.Refusal` says why the cause is
/// `anyerror`.
fn refuseOperation(self: *Host, id: capability.PromiseId, pending: *const Row.PendingOperation, resolved: capability.Ref, err: anyerror) host_pump.RetryError!promise_pressure.Refusal {
    const end = capability_promise.chainEnd(self, resolved);
    const target = if (end) |held| self.capabilities.resolve(held.ref) else null;
    const home = if (target) |live| live.peerHandle() else null;
    return promise_pressure.settleRefusal(self, id, home orelse pending.source.peer(), switch (pending.action) {
        .send, .tell => |*message| message.values,
        .listen => &.{},
    }, err);
}

/// A queued operation either went out on the capability's home session and
/// awaits that session, or was a listen the Host settled in place, which
/// consumed its own row entry, or still waits on a full local actor queue.
const Dispatched = enum { dispatched, settled_in_place, local_queue_full };

fn dispatchQueued(self: *Host, id: capability.PromiseId, current: *Row, pending: *Row.PendingOperation, resolved: capability.Ref) !Dispatched {
    const source_peer = switch (pending.source) {
        .session => |session| session.peer,
        .local => |*parked| {
            const message = switch (pending.action) {
                .send, .tell => |*message| message,
                .listen => unreachable,
            };
            return switch (try parked.dispatch(self, resolved, message, pending.finishes_seen)) {
                .delivered => |home| dispatchedOn(self, pending, home),
                .local_queue_full => .local_queue_full,
            };
        },
    };
    const source = self.sessions.get(source_peer) orelse return error.UnknownCapability;
    const routed = try routing.routeQueued(self, source, resolved, pending.finishes_seen);
    try self.checkOutboundAdmission(routed.session);
    if (pending.action == .listen and (routed.target == .local or routed.target.far.kind == .object)) {
        const vow_id = pending.resultVow().?;
        // The resolution belongs to its home session, just as a
        // deferred wire listen does after attachDeferredVow.
        // Moving first keeps completion projection on that
        // session and avoids manufacturing a foreign route only
        // to consume it again inside this Host.
        self.moveDeferredVow(vow_id, routed.session);
        var prepared = try self.prepareCapability(routed.session, resolved);
        defer prepared.deinit();
        pending.deinit(self.allocator);
        current.advanceOperation(self, id);
        const reference = prepared.commit();
        self.fireVow(vow_id, .{ .fulfilled = .{ .reference = reference } });
        return .settled_in_place;
    }
    // Reserve before emitting anything. The carrier owns the operation
    // if releasing its retained values stalls after dispatch.
    const home = routed.session.peer_handle;
    const transfer = source_peer != home and pending.action != .tell;
    if (transfer) try self.promise_queues.add(self.allocator, home, id);
    errdefer if (transfer) self.promise_queues.remove(self.allocator, home, id);
    switch (pending.action) {
        .send => |*message| try dispatchQueuedSend(self, routed, message, pending.resultVow().?),
        .tell => |*message| {
            var arena = message.storage.promote(self.allocator);
            defer message.storage = arena.state;
            try host_delivery.tellRouted(self, routed, message.verb, message.values, arena.allocator());
        },
        .listen => {
            const wire = switch (routed.target) {
                .local => return error.InvalidReference,
                .far => |far| model.Reference{ .far = far },
            };
            const listener = try routed.session.served.port.reserveListener(&self.vat, .far);
            const vow = try routed.session.served.listenTo(wire);
            self.attachDeferredVow(
                pending.resultVow().?,
                routed.session,
                listener,
                vow,
                .owned,
                null,
            );
        },
    }
    if (transfer) self.promise_queues.remove(self.allocator, source_peer, id);
    return dispatchedOn(self, pending, home);
}

/// The delivery left the queue. The session that carries it, if one does,
/// has output for the pump that dispatched it.
fn dispatchedOn(self: *Host, pending: *Row.PendingOperation, home: ?engine.PeerHandle) Dispatched {
    if (home) |peer_handle| {
        self.node.exporterApplicationOwned(peer_handle);
        host_pump.markDirty(self, peer_handle);
    }
    pending.stage = if (home) |peer_handle| .{ .dispatched = peer_handle } else .dispatched_local;
    return .dispatched;
}

/// A queued send goes out with its result vow attached to the home session's
/// listener, and a far target also reserves the observer release the vow's
/// settlement will send.
fn dispatchQueuedSend(self: *Host, routed: Host.RoutedSend, message: *Row.PendingOperation.OwnedMessage, result_vow: u64) !void {
    var arena = message.storage.promote(self.allocator);
    defer message.storage = arena.state;
    var prepared = try self.prepareValues(routed.session, arena.allocator(), message.values);
    defer prepared.deinit();
    try capability_lower.holdForTurn(self, &prepared);
    const location = routed.target.answersIn();
    const listener = try routed.session.served.port.reserveListener(&self.vat, location);
    const observer_release = if (location == .far)
        try vows.reserveDeferredObserverRelease(self, result_vow, routed.session)
    else
        null;
    // Nothing after the send can fail, so this covers the send alone.
    errdefer if (observer_release) |reserved|
        routed.session.served.port.peer.cancelPendingReservation(reserved);
    const vow = try self.servedSendWithStaging(
        routed.session,
        routed.target,
        .{ .verb = message.verb, .args = prepared.values },
        &prepared,
    );
    self.attachDeferredVow(
        result_vow,
        routed.session,
        listener,
        vow,
        if (location == .far) .owned else .none,
        observer_release,
    );
    _ = prepared.commit();
}
