//! Operations an application queues against a capability promise before it
//! settles: eventual sends, tells, and listens. Each is admitted against the
//! source session, owned by the row until settlement dispatches it here onto
//! the capability the promise settled to, and cancellable through the Host
//! vow it minted. `capability_promise.zig` retires the ones a break leaves.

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
const host_mod = @import("../host.zig");
const PendingCancel = @import("../vows/settlement.zig").PendingCancel;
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
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    var retained: std.ArrayList(capability.Ref) = .empty;
    errdefer promise_values.rollbackRetains(self, retained.items);
    const owned_verb = if (verb) |method| try arena.allocator().dupe(u8, method) else null;
    const owned_values = try promise_values.cloneForSend(self, arena.allocator(), values, &retained);
    const result_vow = switch (kind) {
        .send => try self.mintDeferredVow(source, .{
            .owner = @backingInt(id),
            .func = cancelQueuedVow,
            .terminal_func = cancelQueuedVowTerminal,
        }),
        .tell => null,
    };
    const message: Row.PendingOperation.OwnedMessage = .{
        .arena = arena,
        .verb = owned_verb,
        .values = owned_values,
        .retained_capabilities = retained.items,
    };
    if (observer) |recipient| recipient.install(self.vows.get(result_vow.?) orelse unreachable);
    row.operations.appendAssumeCapacity(.{
        .source_peer = source.peer_handle,
        .result_vow = result_vow,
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
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    const vow_id = try self.mintDeferredVow(source, .{
        .owner = @backingInt(id),
        .func = cancelQueuedVow,
        .terminal_func = cancelQueuedVowTerminal,
    });
    row.operations.appendAssumeCapacity(.{
        .source_peer = source.peer_handle,
        .result_vow = vow_id,
        .action = .listen,
    });
    return vow_id;
}

fn prepareOperationSlot(self: *Host, id: capability.PromiseId, source: *HostSession) !void {
    try self.admitSessionOperation(source);
    try self.checkSession(source);
    const row = self.capability_promises.getPtr(id) orelse return error.UnknownCapability;
    if (!row.state.isPending()) return error.PromiseNotPending;
    if (!hasRoom(row, source)) return error.QueueCapExceeded;
    try row.operations.ensureUnusedCapacity(self.allocator, 1);
}

/// Whether `row` may hold one more operation from `source`, whose session
/// carries the bound. No row holds more than `queue_cap` waiting operations.
fn hasRoom(row: *const Row, source: *const HostSession) bool {
    return row.operations.items.len - row.operation_head < source.served.port.peer.limits().queue_cap;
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

/// Hand the operations still queued on `id` to the pending promise `onward`,
/// in order, behind what that promise already holds. Each moved vow cancels
/// against the new row. The onward row keeps its own `queue_cap`: the first
/// operation it has no room for, and every one behind it, fails as its own
/// admission there would have.
pub fn moveQueued(self: *Host, id: capability.PromiseId, onward: capability.PromiseId) error{OutOfMemory}!void {
    const from = self.capability_promises.getPtr(id) orelse return;
    const to = self.capability_promises.getPtr(onward) orelse unreachable;
    try to.operations.ensureUnusedCapacity(self.allocator, from.operations.items.len - from.operation_head);
    moveQueuedReserved(self, from, onward);
    breakUnmoved(self, id);
}

/// The move itself, for a caller that reserved the room on `onward` first
/// and calls `breakUnmoved` once its own row is consistent.
pub fn moveQueuedReserved(self: *Host, from: *Row, onward: capability.PromiseId) void {
    const to = self.capability_promises.getPtr(onward) orelse unreachable;
    while (from.operation_head < from.operations.items.len) : (from.operation_head += 1) {
        const pending = from.operations.items[from.operation_head];
        const source = self.sessions.get(pending.source_peer) orelse break;
        if (!hasRoom(to, source)) break;
        if (pending.result_vow) |vow_id| reown(self, vow_id, onward);
        to.operations.appendAssumeCapacity(pending);
    }
}

/// Fail what `moveQueuedReserved` left on `id`. A vow's listener may grow
/// the promise map, so each turn finds the row again.
pub fn breakUnmoved(self: *Host, id: capability.PromiseId) void {
    while (true) {
        const row = self.capability_promises.getPtr(id) orelse return;
        if (row.operation_head >= row.operations.items.len) return;
        var owned = row.operations.items[row.operation_head];
        row.operation_head += 1;
        retireOperationTerminal(self, &owned, engine.Broken.unnamed(@errorName(error.QueueCapExceeded)), null);
    }
}

fn operationForVow(row: *const Row, vow_id: u64) usize {
    var index = row.operation_head;
    while (index < row.operations.items.len) : (index += 1) {
        if (row.operations.items[index].result_vow == vow_id) return index;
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
    var owned = row.operations.orderedRemove(index);
    std.debug.assert(owned.stage == .queued and owned.result_vow == vow_id);
    owned.deinit();
}

fn cancelQueuedVowTerminal(self: *Host, vow_id: u64, owner: u64) void {
    const id: capability.PromiseId = @fromBackingInt(@intCast(owner));
    const row = self.capability_promises.getPtr(id) orelse return;
    const index = operationForVow(row, vow_id);
    var owned = row.operations.orderedRemove(index);
    std.debug.assert(owned.stage == .queued and owned.result_vow == vow_id);
    releaseRetainedCapabilitiesTerminal(self, &owned, owned.source_peer);
    owned.deinit();
}

/// Terminal callers detach the operation before entering this boundary:
/// releasing arguments or firing a result may invoke callbacks that mutate rows.
/// A tell has no result vow to retire its source-session operation for it.
pub fn retireOperationTerminal(self: *Host, pending: *Row.PendingOperation, reason: engine.Broken, closing_peer: ?engine.PeerHandle) void {
    releaseRetainedCapabilitiesTerminal(self, pending, closing_peer);
    if (pending.result_vow) |vow_id| if (self.vows.contains(vow_id))
        self.fireVow(vow_id, .{ .broken = reason });
    if (pending.action == .tell) if (self.sessions.get(pending.source_peer)) |source|
        self.finishSessionOperation(source);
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
pub fn dispatchQueuedOperations(self: *Host, id: capability.PromiseId, resolved: capability.Ref) !void {
    // Settled to a promise that is still pending: the work waits there.
    if (capability_promise.pendingEnd(self, resolved)) |onward| return moveQueued(self, id, onward);
    while (true) {
        const current = self.capability_promises.getPtr(id) orelse return;
        if (current.operation_head >= current.operations.items.len) return;
        const pending = &current.operations.items[current.operation_head];
        if (pending.stage == .queued) switch (dispatchQueued(self, current, pending, resolved) catch |err| {
            if (host_pump.retriesLater(err)) return err;
            // The operation cannot reach what the promise settled to, as a
            // send to the capability itself could not. Its vow hears why.
            var owned = current.operations.items[current.operation_head];
            current.operation_head += 1;
            retireOperationTerminal(self, &owned, engine.Broken.unnamed(@errorName(err)), null);
            continue;
        }) {
            .dispatched => {},
            .settled_in_place => continue,
        };
        try releaseRetainedForSettle(self, pending);
        if (pending.action == .tell) if (self.sessions.get(pending.source_peer)) |source|
            self.finishSessionOperation(source);
        pending.deinit();
        current.operation_head += 1;
    }
}

/// A queued operation either went out on the capability's home session and
/// awaits that session, or was a listen the Host settled in place, which
/// consumed its own row entry.
const Dispatched = enum { dispatched, settled_in_place };

fn dispatchQueued(self: *Host, current: *Row, pending: *Row.PendingOperation, resolved: capability.Ref) !Dispatched {
    const source = self.sessions.get(pending.source_peer) orelse return error.UnknownCapability;
    const routed = try self.routeCapability(source, resolved, .any_target);
    try self.checkOutboundAdmission(routed.session);
    switch (pending.action) {
        .send => |*message| try dispatchQueuedSend(self, routed, message, pending.result_vow.?),
        .tell => |*message| {
            var prepared = try self.prepareValues(routed.session, message.arena.allocator(), message.values);
            defer prepared.deinit();
            try capability_lower.holdForTurn(self, &prepared);
            try self.servedTellWithStaging(
                routed.session,
                routed.target,
                .{ .verb = message.verb, .args = prepared.values },
                &prepared,
            );
            _ = prepared.commit();
        },
        .listen => {
            if (routed.target == .local or routed.target.far.kind == .object) {
                const vow_id = pending.result_vow.?;
                // The resolution belongs to its home session, just as a
                // deferred wire listen does after attachDeferredVow.
                // Moving first keeps completion projection on that
                // session and avoids manufacturing a foreign route only
                // to consume it again inside this Host.
                self.moveDeferredVow(vow_id, routed.session);
                var prepared = try self.prepareCapability(routed.session, resolved);
                defer prepared.deinit();
                pending.deinit();
                current.operation_head += 1;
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
                pending.result_vow.?,
                routed.session,
                listener,
                vow,
                .owned,
                null,
            );
        },
    }
    self.node.exporterApplicationOwned(routed.session.peer_handle);
    host_pump.markDirty(self, routed.session.peer_handle);
    pending.stage = .{ .dispatched = routed.session.peer_handle };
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
