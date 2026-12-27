//! Driver-thread ownership and monotonic Runtime/session shutdown barriers.

const std = @import("std");
const builtin = @import("builtin");

const model = @import("model");
const driver_core = @import("driver_core");

const lifecycle = @import("lifecycle.zig");
const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;
const Internal = runtime.Internal;
const actions = @import("actions.zig");
const resident_shutdown = @import("resident_shutdown.zig");
const Error = driver_core.Error;
const OperationFailure = @import("../operation_failure.zig").OperationFailure;
const PendingWork = HostRuntime.PendingWork;
const CloseOutcome = HostRuntime.CloseOutcome;
const ExternalEffectMode = lifecycle.ExternalEffectMode;

pub const SessionCloseStatus = struct {
    phase: driver_core.HostSession.LifecyclePhase,
    outcome: CloseOutcome,
    /// Why the wire ended, when something other than this side's close ended
    /// it: a refused frame, a lost connection, a peer abort. The wire row is
    /// its one home, and the closed observer receives the same value.
    cause: ?OperationFailure,
};

/// Enter one Zig driver operation. Public only for sibling owning faces.
pub fn enterDriver(self: *HostRuntime) void {
    if (comptime builtin.optimize.runtimeSafety()) self.core.assertOwner();
    self.driver_depth += 1;
}

/// Transfer core ownership only after the outermost call stops dispatching.
pub fn leaveDriver(self: *HostRuntime) void {
    if (self.driver_depth == 0) {
        self.failProviderContract();
        return;
    }
    self.driver_depth -= 1;
    if (self.driver_depth != 0 or self.draining_session_releases) return;
    if (drainDeferredSessionReleases(self)) return;
    // Deferred releases run resident verbs too, so the effects any of them
    // leave are flushed and published once, after the whole outermost turn.
    // A stepped embedder parks outside on the readiness descriptor, so its
    // turn leaves every arm in the kernel. After a provider fail-stop no
    // operational verb reaches a resident (`stepAfterTerminalFailure`).
    if (self.terminal_failure == null) {
        Internal.flushResidents(self, switch (self.drive) {
            .blocking => .caller,
            .stepped => .park,
        });
        Internal.publishResidentRecords(self);
        actions.nudgeYieldedWork(self);
        // A verb outside a step, or a release deferred to this turn's end,
        // can retire the close's last carrier. The step this wake brings
        // asks the residents to shut down.
        if (resident_shutdown.due(self)) self.wakeReadiness() catch |err| self.noteTerminalFailure(err);
    }
    self.core.releaseDriverOwnership();
}

pub fn detachThread(self: *HostRuntime) error{HostNotQuiescent}!void {
    if (self.driver_depth != 0) return error.HostNotQuiescent;
    self.core.releaseDriverOwnership();
}

/// Transfer callback-time implicit Session release to the outermost turn.
pub fn deferSessionRelease(self: *HostRuntime, request: *HostRuntime.DeferredSessionRelease) !void {
    enterDriver(self);
    defer leaveDriver(self);
    std.debug.assert(withinCallback(self));
    std.debug.assert(!request.queued);
    const wire = self.wires.get(request.session.peer_handle) orelse return Error.SessionNotOwned;
    if (wire.session != request.session or !wire.session_handle_claimed) return Error.SessionNotOwned;
    self.core.beginSessionClose(request.session, .cancel, self.nowMs()) catch |err|
        self.noteTerminalFailure(err);
    request.next = self.deferred_session_releases;
    request.queued = true;
    self.deferred_session_releases = request;
}

/// Run the session releases deferred to the outermost turn. True means a
/// release callback destroyed this runtime: the caller returns without
/// touching `self` again.
pub fn drainDeferredSessionReleases(self: *HostRuntime) bool {
    if (self.deferred_session_releases == null) return false;
    self.draining_session_releases = true;
    progressSessionCloses(self) catch |err| self.noteTerminalFailure(err);
    _ = Internal.attempt(self, .operational, .turn) catch |err| self.noteTerminalFailure(err);

    var request = self.deferred_session_releases;
    self.deferred_session_releases = null;
    while (request) |current| {
        const next = current.next;
        const wire = self.wires.get(current.session.peer_handle);
        if (wire == null or wire.?.session != current.session) {
            current.next = null;
            current.queued = false;
            self.failProviderContract();
            if (current.complete(current.ctx)) return true;
            request = next;
            continue;
        }
        if (!wire.?.carrierClosed()) {
            current.next = self.deferred_session_releases;
            self.deferred_session_releases = current;
            request = next;
            continue;
        }
        current.next = null;
        current.queued = false;
        Internal.releaseWireOwned(self, current.session) catch |err| {
            self.noteTerminalFailure(err);
            current.next = self.deferred_session_releases;
            self.deferred_session_releases = current;
            request = next;
            continue;
        };
        if (current.complete(current.ctx)) return true;
        request = next;
    }
    self.draining_session_releases = false;
    if (self.deferred_session_releases != null) Internal.nudgeIfWorkRemains(self);
    return false;
}

pub fn refuseReentry(self: *HostRuntime) error{ ReenteredHost, WrongThread }!void {
    if (self.observer_callback_depth != 0) return error.ReenteredHost;
    try self.core.refuseReentry();
}

/// Admit this runtime's release from any thread. Release is terminal, so the
/// caller's guarantee that no call is in flight or will begin is the whole
/// transfer, and the releasing thread owns the teardown. A finalizer relies on
/// it when the thread that drove the runtime has exited.
pub fn admitRelease(self: *HostRuntime) error{ReenteredHost}!void {
    if (self.driver_depth != 0 or withinCallback(self)) return error.ReenteredHost;
    self.core.transferOwnerForRelease();
}

/// Refuse a caller on a thread other than the claimed one, claiming nothing.
/// For a verb `refuseReentry` cannot admit: one a callback may call, or a
/// reader a setup thread may use before the loop's thread takes the Host.
pub fn checkOwner(self: *const HostRuntime) error{WrongThread}!void {
    try self.core.checkOwnerIfClaimed();
}

pub fn withinCallback(self: *const HostRuntime) bool {
    return self.observer_callback_depth != 0 or self.core.withinCallback();
}

pub fn beginClose(self: *HostRuntime, pending: PendingWork) void {
    enterDriver(self);
    defer leaveDriver(self);
    beginCloseOwned(self, pending);
}

fn beginCloseOwned(self: *HostRuntime, pending: PendingWork) void {
    self.retiring = false;
    self.retirement_effects_pending = false;
    self.close_effects_pending = true;
    self.core.beginClose(pending, self.nowMs());
    self.wakeReadiness() catch |err| self.noteTerminalFailure(err);
}

pub fn beginSessionClose(self: *HostRuntime, session: *driver_core.HostSession, pending: PendingWork) !void {
    enterDriver(self);
    defer leaveDriver(self);
    const wire = self.wires.get(session.peer_handle) orelse return Error.SessionNotOwned;
    if (wire.session != session) return Error.SessionNotOwned;
    try self.core.beginSessionClose(session, pending, self.nowMs());
    self.wakeReadiness() catch |err| self.noteTerminalFailure(err);
}

/// Hold the driver claim across the full session transport barrier. An
/// error is a failure of the close itself: reentry, a session this runtime
/// does not own, a step that failed, or the barrier timing out. A session the
/// peer's bytes already ended closes without error, and its cause stays the
/// session's own fact in `sessionCloseStatus`, so a caller that releases such
/// a session never turns one partner's refused frame into runtime-wide
/// terminal state.
pub fn closeSession(self: *HostRuntime, session: *driver_core.HostSession, pending: PendingWork) !void {
    try refuseReentry(self);
    enterDriver(self);
    defer leaveDriver(self);
    try beginSessionClose(self, session, pending);
    while (sessionCloseOutcome(self, session) == .pending)
        _ = try Internal.stepAnyToward(self, -1, .{ .session_close = session });
    if (sessionCloseOutcome(self, session) == .timed_out) return Error.CloseTimedOut;
}

pub fn sessionCloseOutcome(self: *const HostRuntime, session: *const driver_core.HostSession) CloseOutcome {
    const wire_closed = if (self.wires.get(session.peer_handle)) |wire| wire.carrierClosed() else true;
    return self.core.sessionCloseOutcome(session, wire_closed);
}

pub fn sessionCloseStatus(self: *const HostRuntime, session: *const driver_core.HostSession) Error!SessionCloseStatus {
    const wire = self.wires.get(session.peer_handle) orelse return Error.SessionNotOwned;
    if (wire.session != session) return Error.SessionNotOwned;
    return .{
        .phase = session.lifecyclePhase(),
        .outcome = self.core.sessionCloseOutcome(session, wire.carrierClosed()),
        .cause = wire.close_failure,
    };
}

pub fn freeAction(self: *HostRuntime, action: driver_core.HostAction) void {
    self.core.freeAction(action);
}

pub fn progressSessionCloses(self: *HostRuntime) !void {
    try self.core.progressSessionCloses(self.nowMs());
}

pub fn close(self: *HostRuntime, pending: PendingWork) !void {
    try refuseReentry(self);
    beginClose(self, pending);
    while (closeOutcome(self) == .pending) _ = try Internal.stepAnyToward(self, -1, .host_close);
    if (closeOutcome(self) == .timed_out) return Error.CloseTimedOut;
}

/// Retire listeners now. Close the Host only after every claimed Session leaves.
pub fn beginRetirement(self: *HostRuntime) void {
    enterDriver(self);
    defer leaveDriver(self);
    if (self.core.lifecyclePhase() != .active) return;
    self.retiring = true;
    self.retirement_effects_pending = true;
    self.wakeReadiness() catch |err| self.noteTerminalFailure(err);
}

pub fn progressRetirement(self: *HostRuntime) !void {
    if (!self.retiring) return;
    if (self.retirement_effects_pending) {
        self.retirement_effects_pending = false;
        Internal.closeOwnedListeners(self);
        cancelPendingListenerSetups(self);
    }
    if (self.claimed_session_handles == 0) beginCloseOwned(self, .cancel);
}

pub fn listenerOwnershipRetired(self: *const HostRuntime) bool {
    return self.pending_listeners.items.len == 0 and self.active_listeners.count() == 0;
}

pub fn lifecyclePhase(self: *const HostRuntime) driver_core.Host.LifecyclePhase {
    return self.core.lifecyclePhase();
}

pub fn closeOutcome(self: *const HostRuntime) CloseOutcome {
    if (self.retiring) return .pending;
    return self.core.closeOutcome(resident_shutdown.carriersRetired(self) and !resident_shutdown.owed(self));
}

/// Advance close without waiting. The outer step owns the readiness park.
pub fn progressClose(self: *HostRuntime, effect_mode: ExternalEffectMode) !void {
    try progressRetirement(self);
    if (self.close_effects_pending) {
        self.close_effects_pending = false;
        Internal.closeOwnedListeners(self);
        cancelPendingListenerSetups(self);
    }
    if (self.core.lifecyclePhase() == .active) return;
    if (self.core.lifecyclePhase() != .closed)
        try self.core.progressClose(self.nowMs());
    if (!self.core.lifecyclePhase().serving()) cancelPendingRuntimeWork(self);
    _ = try Internal.attempt(self, effect_mode, .turn);
    if (effect_mode == .operational) try Internal.advancePendingOpens(self);
    if (!self.core.lifecyclePhase().serving()) cancelPendingRuntimeWork(self);
    _ = try Internal.attempt(self, effect_mode, .turn);
    // Asked inside the turn, so the step sees a shutdown that completed
    // within its verb before it decides whether to park.
    if (effect_mode == .operational) resident_shutdown.begin(self);
}

fn cancelPendingRuntimeWork(self: *HostRuntime) void {
    while (self.pending_opens.pop()) |row| {
        const outcome = row.outcome;
        var discarded = Internal.discardPendingOpen(self, row);
        switch (outcome) {
            .operation => |observation| {
                var failure = OperationFailure.fromError(error.Canceled);
                if (discarded.cleanup) |cleanup| failure.noteChain(cleanup);
                Internal.reportObservedOperationFailure(self, observation.observer, observation.tag, failure);
            },
            .listener_accept => |observation| {
                if (discarded.cleanup) |cleanup| Internal.noteTerminalFailureChain(self, cleanup);
                observation.observer.abandoned(observation.observer.ctx, observation.tag);
            },
            .redeem => {},
        }
        discarded.admission.release();
    }
    cancelPendingListenerSetups(self);
}

fn cancelPendingListenerSetups(self: *HostRuntime) void {
    while (self.pending_listeners.items.len != 0)
        Internal.failPendingListener(self, self.pending_listeners.items[self.pending_listeners.items.len - 1], error.Canceled);
}

pub fn deinit(self: *HostRuntime) void {
    _ = deinitOutcome(self);
}

pub fn deinitOutcome(self: *HostRuntime) ?OperationFailure {
    deinitImpl(self, true);
    if (self.release_failure) |failure| {
        if (self.terminal_failure) |*terminal| terminal.noteFailure(failure) else return failure;
    }
    return self.terminal_failure;
}

pub fn deinitAfterFailedAdoption(self: *HostRuntime) void {
    std.debug.assert(!self.owns_core);
    deinitImpl(self, false);
}

fn deinitImpl(self: *HostRuntime, cancel_core: bool) void {
    std.debug.assert(self.driver_depth == 0);
    std.debug.assert(self.deferred_session_releases == null);
    if (cancel_core) beginClose(self, .cancel);
    Internal.closeOwnedListeners(self);
    Internal.detachClosingListeners(self);
    // Reporting a ready failure may invoke an observer. Keep the session
    // and wire tables intact until that call returns.
    @import("carrier.zig").releaseClosingClaims(self);
    for (self.pending_opens.items) |row| switch (row.stage) {
        .resident_dial => |*dial| {
            if (dial.attempt.deinit()) |failure| Internal.noteTerminalFailureChain(self, failure);
            if (Internal.releaseCoreSession(self, dial.session)) |failure| Internal.noteTerminalFailureChain(self, failure);
        },
        // A wired handshake or opened report has its session released by the
        // wire loop below. A failed report retired its resources and owns
        // none. A session kept by a precommit ownership violation stays owned
        // by the core.
        .handshake, .opened_report, .failed_report, .reporting => {},
        // A retrying dial has no wire and no attempt to cancel, but its
        // session still needs the same release the wire loop gives the rest.
        .retry_wait => |wait| {
            if (Internal.releaseCoreSession(self, wait.session)) |failure| Internal.noteTerminalFailureChain(self, failure);
        },
    };
    var wires = self.wires.valueIterator();
    while (wires.next()) |wire_slot| {
        const wire = wire_slot.*;
        const session = wire.session;
        if (wire.session_handle_claimed) {
            std.debug.assert(self.claimed_session_handles != 0);
            self.claimed_session_handles -= 1;
        }
        Internal.forceWireCarrierClose(self, wire);
        // A later wire's close reads the list (`nudgeIfWorkRemains`), so a
        // freed wire must not stay on it.
        self.held_wires.remove(wire);
        Internal.freeWire(self, wire);
        if (Internal.releaseCoreSession(self, session)) |failure| Internal.noteTerminalFailureChain(self, failure);
    }
    while (self.retiring_wires) |wire| Internal.forceWireCarrierClose(self, wire);
    std.debug.assert(self.open_wire_count == 0);
    std.debug.assert(self.claimed_session_handles == 0);
    self.wires.deinit(self.allocator);
    self.closing_claims.deinit(self.allocator);
    self.resident_wires.deinit(self.allocator);
    self.allocator.free(self.resident_read_scratch);
    self.pending_resident_dials.deinit(self.allocator);
    for (self.pending_opens.items) |row| {
        switch (row.outcome) {
            .operation => |observation| observation.observer.release(observation.observer.ctx, observation.tag),
            .listener_accept => |observation| observation.observer.release(observation.observer.ctx, observation.tag),
            .redeem => {},
        }
        if (row.dial_locator) |locator| model.freePeerLocator(self.allocator, locator);
        row.admission.release();
        self.allocator.destroy(row);
    }
    self.pending_opens.deinit(self.allocator);
    std.debug.assert(self.open_admissions == 0);
    for (self.pending_listeners.items) |row| {
        if (row.attempt.deinit()) |failure| Internal.noteTerminalFailureChain(self, failure);
        Internal.releaseListenerProfile(self, row.transport);
        row.observation.observer.abandoned(row.observation.observer.ctx, row.observation.tag);
        self.allocator.destroy(row);
    }
    self.pending_listeners.deinit(self.allocator);
    self.active_listeners.deinit(self.allocator);
    self.listener_profiles.deinit(self.allocator);
    var listeners = self.resident_listeners.valueIterator();
    while (listeners.next()) |listener| if (listener.listener.stopListen()) |failure|
        Internal.noteTerminalFailureChain(self, failure);
    self.resident_listeners.deinit(self.allocator);
    self.residents.deinit(self.allocator);
    self.providers.deinit(self.allocator);
    var package_index = self.provider_packages.items.len;
    while (package_index != 0) {
        package_index -= 1;
        if (self.provider_packages.items[package_index].deinit(self.allocator)) |failure|
            self.noteTerminalOperationFailure(failure);
    }
    self.provider_packages.deinit(self.allocator);
    self.poll_scratch.deinit(self.allocator);
    self.extra_fd_scratch.deinit(self.allocator);
    self.listener_fds.deinit(self.allocator);
    if (self.mailbox) |mailbox| mailbox.deinit();
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| stepped.ready_query.deinit(self.allocator),
    }
    self.drive.deinit();
    if (self.owns_core) {
        if (self.core.deinitOutcome()) |failure| self.noteTerminalFailure(failure);
        self.allocator.destroy(self.core);
    } else {
        // The owner's core outlives this runtime, and no later drain would
        // clear a deadline this runtime armed on it. Releasing one session
        // leaves it, since the runtime keeps serving the rest.
        Internal.clearMemoryDebt(self);
    }
}
