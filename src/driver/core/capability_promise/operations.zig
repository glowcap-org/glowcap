//! Operations an application queues against a capability promise before it
//! settles: eventual sends, tells, and listens. Each is admitted against the
//! source session, or against the Host for a send with no session
//! (`host/parked.zig`). The row owns it until settlement dispatches it here
//! onto the capability the promise settled to, and its Host vow cancels it.
//! `capability_promise.zig` retires the ones a break leaves.

const std = @import("std");

const actors = @import("actors");
const engine = @import("engine");
const model = @import("model");
const capability = @import("../capability.zig");
const capability_lower = @import("../host/capabilities/lower.zig");
const capability_promise = @import("../capability_promise.zig");
const host_delivery = @import("../host/delivery.zig");
const host_pump = @import("../host/pump.zig");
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
/// There is no synthetic result: if the target later breaks,
/// the send-only message has no protocol recipient, like an ordinary
/// tell to a broken promise.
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
    try prepareOperationSlot(self, id, null);
    const message = try ownMessage(self, verb, values);
    append(self, id, .{
        .source = .{ .local = source },
        .action = switch (source.answer) {
            .row, .forward => .{ .send = message },
            .none => .{ .tell = message },
        },
    });
    source.producer.retain();
}

/// Put an admitted operation on its promise's queue. `prepareOperationSlot`
/// reserved its room there and in the running turn.
fn append(self: *Host, id: capability.PromiseId, operation: Row.PendingOperation) void {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    if (!row.hasOperations()) row.listQueue(self, id);
    const queued = row.operations.addOneAssumeCapacity();
    queued.* = operation;
    if (queued.owner()) |peer|
        self.sessions.get(peer).?.flow.may_own_promise_operations = true;
    queued.standing = staging.note(self, id);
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
        .arena = arena,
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
    try prepareOperationSlot(self, id, source);
    var message = try ownMessage(self, verb, values);
    errdefer {
        promise_values.rollbackRetains(self, message.retained_capabilities);
        message.arena.deinit();
    }
    const result_vow = switch (kind) {
        .send => try self.mintDeferredVow(source, queuedCancel(id)),
        .tell => null,
    };
    if (observer) |recipient| recipient.install(self.vows.get(result_vow.?) orelse unreachable);
    append(self, id, .{
        .source = .{ .session = .{ .peer = source.peer_handle, .vow = result_vow } },
        .action = switch (kind) {
            .send => .{ .send = message },
            .tell => .{ .tell = message },
        },
    });
    if (kind == .tell) self.beginSessionOperation(source);
    return result_vow;
}

pub fn queueListen(self: *Host, id: capability.PromiseId, source: *HostSession) !u64 {
    try prepareOperationSlot(self, id, source);
    const vow_id = try self.mintDeferredVow(source, queuedCancel(id));
    append(self, id, .{
        .source = .{ .session = .{ .peer = source.peer_handle, .vow = vow_id } },
        .action = .listen,
    });
    return vow_id;
}

/// A session's operation is bounded by that session's `queue_cap`. One with
/// no session is bounded by the Host's, and its caller holds the admission.
fn prepareOperationSlot(self: *Host, id: capability.PromiseId, source: ?*HostSession) !void {
    const queue_cap = if (source) |session| cap: {
        try self.admitSessionOperation(session);
        try self.checkSession(session);
        break :cap session.served.port.peer.limits().queue_cap;
    } else self.opts.limits.queue_cap;
    const row = self.capability_promises.getPtr(id) orelse return error.UnknownCapability;
    if (!row.state.isPending()) return error.PromiseNotPending;
    if (row.operations.items.len - row.operation_head >= queue_cap)
        return error.QueueCapExceeded;
    if (!row.hasOperations()) try self.queued_promises.ensureUnusedCapacity(self.allocator, 1);
    try row.operations.ensureUnusedCapacity(self.allocator, 1);
    try staging.reserve(self);
}

// The explicit set breaks an inferred-error dependency loop through the
// promise rows. A cancel's caller hears every refusal, and a settle keeps
// only the retry set (`releaseRetainedForSettle`). The release never pumps,
// so the caller's row and operation stay in place.
pub fn releaseRetainedCapabilities(self: *Host, pending: *Row.PendingOperation) PendingCancel.CancelError!void {
    switch (pending.action) {
        .send, .tell => |*message| while (message.release_head < message.retained_capabilities.len) {
            const retained = message.retained_capabilities[message.release_head];
            try self.releaseCapabilityNested(retained, 1);
            message.release_head += 1;
        },
        .listen => {},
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
    moveQueuedReserved(self, from, to, onward);
}

fn canTransferStorage(from: *const Row, to: *const Row) bool {
    return from.operation_head == 0 and to.operations.items.len == 0;
}

/// Reserve before settlement commits. An empty destination can take the
/// whole list unless the source has already dispatched a prefix.
pub fn reserveMove(self: *Host, from: *const Row, to: *Row) error{OutOfMemory}!void {
    if (canTransferStorage(from, to)) return;
    try to.operations.ensureUnusedCapacity(self.allocator, from.operations.items.len - from.operation_head);
}

pub fn moveQueuedReserved(self: *Host, from: *Row, to: *Row, onward: capability.PromiseId) void {
    const pending = from.operations.items[from.operation_head..];
    if (pending.len == 0) return;
    from.unlistQueue(self);
    if (!to.hasOperations()) to.listQueue(self, onward);
    for (pending) |*operation| {
        if (operation.resultVow()) |vow_id| reown(self, vow_id, onward);
    }
    if (canTransferStorage(from, to)) {
        std.mem.swap(@TypeOf(from.operations), &from.operations, &to.operations);
        return;
    }
    to.operations.appendSliceAssumeCapacity(pending);
    from.operations.clearRetainingCapacity();
    from.operation_head = 0;
}

fn operationForVow(row: *const Row, vow_id: u64) usize {
    var index = row.operation_head;
    while (index < row.operations.items.len) : (index += 1) {
        if (row.operations.items[index].resultVow() == vow_id) return index;
    }
    unreachable;
}

fn cancelQueuedVow(self: *Host, vow_id: u64, owner: u64) PendingCancel.CancelError!void {
    const id: capability.PromiseId = @fromBackingInt(@intCast(owner));
    var row = self.capability_promises.getPtr(id) orelse unreachable;
    var index = operationForVow(row, vow_id);
    const pending = &row.operations.items[index];
    std.debug.assert(pending.stage == .queued);
    try releaseRetainedCapabilities(self, pending);

    row = self.capability_promises.getPtr(id) orelse unreachable;
    index = operationForVow(row, vow_id);
    var owned = row.removeOperation(self, index);
    std.debug.assert(owned.stage == .queued and owned.resultVow() == vow_id);
    owned.deinit();
}

fn cancelQueuedVowTerminal(self: *Host, vow_id: u64, owner: u64) void {
    const id: capability.PromiseId = @fromBackingInt(@intCast(owner));
    const row = self.capability_promises.getPtr(id) orelse return;
    const index = operationForVow(row, vow_id);
    var owned = row.removeOperation(self, index);
    std.debug.assert(owned.stage == .queued and owned.resultVow() == vow_id);
    releaseRetainedCapabilitiesTerminal(self, &owned, owned.source.peer());
    owned.deinit();
}

/// Tell whoever waits on an operation that it will never be delivered. A
/// tell has nobody, and neither does an operation with no session once it is
/// delivered (`Parked.dispatch`).
pub fn failAnswer(self: *Host, pending: *const Row.PendingOperation, reason: engine.Broken) void {
    switch (pending.source) {
        .session => {},
        .local => |parked| parked.failForward(reason),
    }
    if (pending.resultVow()) |vow_id| if (self.vows.contains(vow_id))
        self.fireVow(vow_id, .{ .broken = reason });
}

/// A session's tell has no result vow to end the operation it began there.
pub fn finishTell(self: *Host, pending: *const Row.PendingOperation) void {
    if (pending.action != .tell) return;
    const source = self.sessions.get(pending.source.peer() orelse return) orelse return;
    self.finishSessionOperation(source);
}

/// Terminal callers detach the operation before entering this boundary:
/// releasing arguments or firing a result may invoke callbacks that mutate rows.
pub fn retireOperationTerminal(self: *Host, pending: *Row.PendingOperation, reason: engine.Broken, closing_peer: ?engine.PeerHandle) void {
    releaseRetainedCapabilitiesTerminal(self, pending, closing_peer);
    failAnswer(self, pending, reason);
    finishTell(self, pending);
    pending.deinit();
}

pub fn releaseRetainedCapabilitiesTerminal(self: *Host, pending: *Row.PendingOperation, closing_peer: ?engine.PeerHandle) void {
    switch (pending.action) {
        .send, .tell => |*message| while (message.release_head < message.retained_capabilities.len) {
            const retained = message.retained_capabilities[message.release_head];
            self.releaseCapabilityTerminalNested(retained, closing_peer);
            message.release_head += 1;
        },
        .listen => {},
    }
}

/// Release a settling operation's retained capabilities from the pump, where
/// only a refusal that clears with time keeps the operation at the queue head.
/// Any other refusal retires the rest terminally.
pub fn releaseRetainedForSettle(self: *Host, pending: *Row.PendingOperation) host_pump.RetryError!void {
    releaseRetainedCapabilities(self, pending) catch |err| {
        if (host_pump.retriesLater(err)) return @errorCast(err);
        // tolerant: the refusal's name is lost. The terminal path tries each
        // release again and, for one that still refuses, closes a live home,
        // closes nothing for a home that is gone, and gives back its retain once.
        releaseRetainedCapabilitiesTerminal(self, pending, null);
    };
}

/// Dispatch every operation queued against the promise while it was
/// pending. A directly settled listen may run an in-process vow listener, so
/// the row is refetched after every operation instead of holding a pointer
/// across code that may release this promise or rehash the Host tables.
pub fn dispatchQueuedOperations(self: *Host, id: capability.PromiseId, resolved: capability.Ref) !?host_pump.ActionOutcome {
    // Settled to a promise that is still pending: the work waits there.
    if (capability_promise.pendingEnd(self, resolved)) |onward| {
        try moveQueued(self, id, onward);
        return null;
    }
    while (true) {
        const current = self.capability_promises.getPtr(id) orelse return null;
        if (!current.hasOperations()) return null;
        const pending = &current.operations.items[current.operation_head];
        // The pump runs between turns, never inside one (`staging.zig`).
        std.debug.assert(pending.standing == .kept);
        if (pending.stage == .queued) switch (dispatchQueued(self, current, pending, resolved) catch |err| {
            if (host_pump.retriesLater(err)) return err;
            // The operation cannot reach what the promise settled to, as a
            // send to the capability itself could not. Its vow hears why.
            var owned = current.operations.items[current.operation_head];
            current.advanceOperation(self);
            retireOperationTerminal(self, &owned, engine.Broken.unnamed(@errorName(err)), null);
            continue;
        }) {
            .dispatched => {},
            .settled_in_place => continue,
            .local_queue_full => return .local_queue_full,
        };
        try releaseRetainedForSettle(self, pending);
        finishTell(self, pending);
        pending.deinit();
        current.advanceOperation(self);
    }
}

/// A queued operation either went out on the capability's home session and
/// awaits that session, or was a listen the Host settled in place, which
/// consumed its own row entry, or still waits on a full local actor queue.
const Dispatched = enum { dispatched, settled_in_place, local_queue_full };

fn dispatchQueued(self: *Host, current: *Row, pending: *Row.PendingOperation, resolved: capability.Ref) !Dispatched {
    const source_peer = switch (pending.source) {
        .session => |session| session.peer,
        .local => |*parked| {
            const message = switch (pending.action) {
                .send, .tell => |*message| message,
                .listen => unreachable,
            };
            return switch (try parked.dispatch(self, resolved, message)) {
                .delivered => |home| dispatchedOn(self, pending, home),
                .local_queue_full => .local_queue_full,
            };
        },
    };
    const source = self.sessions.get(source_peer) orelse return error.UnknownCapability;
    const routed = try self.routeCapability(source, resolved, .any_target);
    try self.checkOutboundAdmission(routed.session);
    switch (pending.action) {
        .send => |*message| try dispatchQueuedSend(self, routed, message, pending.resultVow().?),
        .tell => |*message| try host_delivery.tellRouted(self, routed, message.verb, message.values, message.arena.allocator()),
        .listen => {
            if (routed.target == .local or routed.target.far.kind == .object) {
                const vow_id = pending.resultVow().?;
                // The resolution belongs to its home session, just as a
                // deferred wire listen does after attachDeferredVow.
                // Moving first keeps completion projection on that
                // session and avoids manufacturing a foreign route only
                // to consume it again inside this Host.
                self.moveDeferredVow(vow_id, routed.session);
                var prepared = try self.prepareCapability(routed.session, resolved);
                defer prepared.deinit();
                pending.deinit();
                current.advanceOperation(self);
                const reference = prepared.commit();
                self.fireVow(vow_id, .{ .fulfilled = .{ .reference = reference } });
                return .settled_in_place;
            }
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
    return dispatchedOn(self, pending, routed.session.peer_handle);
}

/// The delivery left the queue. The session that carries it, if one does,
/// has output for the pump that dispatched it.
fn dispatchedOn(self: *Host, pending: *Row.PendingOperation, home: ?engine.PeerHandle) Dispatched {
    if (home) |peer_handle| {
        self.sessions.get(peer_handle).?.flow.may_own_promise_operations = true;
        self.node.exporterApplicationOwned(peer_handle);
        host_pump.markDirty(self, peer_handle);
    }
    pending.stage = .{ .dispatched = home };
    return .dispatched;
}

/// A queued send goes out with its result vow attached to the home session's
/// listener, and a far target also reserves the observer release the vow's
/// settlement will send.
fn dispatchQueuedSend(self: *Host, routed: Host.RoutedSend, message: *Row.PendingOperation.OwnedMessage, result_vow: u64) !void {
    var prepared = try self.prepareValues(routed.session, message.arena.allocator(), message.values);
    defer prepared.deinit();
    try capability_lower.holdForTurn(self, &prepared);
    const location: actors.VowLocation = switch (routed.target) {
        .local => .local,
        .far => .far,
    };
    const listener = try routed.session.served.port.reserveListener(&self.vat, location);
    const observer_release = if (location == .far)
        try vows.reserveDeferredObserverRelease(self, result_vow, routed.session)
    else
        null;
    var observer_release_live = observer_release != null;
    errdefer if (observer_release_live)
        routed.session.served.port.peer.cancelPendingReservation(observer_release.?);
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
    observer_release_live = false;
    _ = prepared.commit();
}
