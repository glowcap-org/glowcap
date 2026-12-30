//! Sticky terminal failure ownership and observer projection.

const foundation = @import("foundation");
const net = @import("net");
const driver_core = @import("driver_core");

const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;
const Internal = runtime.Internal;
const OperationFailure = @import("../operation_failure.zig").OperationFailure;

/// Preserve a failure that crossed a callback or ownership-commit boundary
/// with no direct return channel. The first cause remains authoritative.
pub fn noteTerminalFailure(self: *HostRuntime, cause: anyerror) void {
    latchTerminal(self, .fromError(cause));
}

pub fn noteTerminalFailureChain(self: *HostRuntime, chain: net.netlayer.ListenerCloseFailure) void {
    latchTerminal(self, .fromChain(chain));
}

/// The one latch under every terminal setter: keep the first cause, then
/// retire each deadline an operational drain would clear. After fail-stop
/// no operational drain clears them, `noteMemoryDebt` arms nothing, and no
/// resident is queried again.
fn latchTerminal(self: *HostRuntime, failure: OperationFailure) void {
    // The operational descriptor pacing ends with the operational phase. A
    // later report must not erase the terminal wait's own pacing.
    if (self.terminal_failure == null) self.descriptor_refusal_due_ms = null;
    foundation.latchFailure(&self.terminal_failure, failure);
    Internal.clearMemoryDebt(self);
    // The Host is given the time only while the runtime is operational.
    if (self.core.memory_state.wait == .measuring) self.core.memory_state.wait = .pending;
    self.resident_retry_due_ms = null;
}

/// Retire one Runtime-owned core shell without turning a violated core
/// ownership precondition into process policy.
pub fn releaseCoreSession(self: *HostRuntime, session: *driver_core.HostSession) ?foundation.FailureChain {
    self.core.releaseSession(session) catch |err| return .init(err);
    return null;
}

/// Abandon a session the runtime opened but never handed out: drop its wire
/// and release the core's row, latching a release failure as terminal.
pub fn abandonFreshSession(self: *HostRuntime, session: *driver_core.HostSession) void {
    Internal.dropWire(self, session.peer_handle);
    if (releaseCoreSession(self, session)) |failure| noteTerminalFailureChain(self, failure);
}

pub fn noteTerminalOperationFailure(self: *HostRuntime, later: OperationFailure) void {
    latchTerminal(self, later);
}

/// An unadopted connection has no session to notify, and a resident's
/// shutdown has no caller. Either teardown has the same recipient whether the
/// resident finishes inline or on a later step. Keep a violated provider
/// contract terminal and preserve its consequences.
pub fn reportResidentTeardown(self: *HostRuntime, report: net.carrier_failure.Report) void {
    const failure = OperationFailure.fromReport(report);
    if (self.terminal_failure != null or report.chain.cause == error.ProviderContract)
        self.noteTerminalOperationFailure(failure)
    else
        self.reportUnhandledFailure(failure);
}

/// Publish a callerless failure without changing runtime control flow.
pub fn reportUnhandledFailure(self: *HostRuntime, failure: OperationFailure) void {
    if (self.opts.unhandled_failure) |observer| {
        self.observer_callback_depth += 1;
        defer self.observer_callback_depth -= 1;
        observer.report(observer.ctx, failure);
    } else {
        foundation.latchFailure(&self.release_failure, failure);
    }
}

/// An arrival has no operation handle. Offer its failure to the listener or
/// to the runtime's diagnostic observer when the listener has no recipient.
pub fn reportArrivalFailure(self: *HostRuntime, observation: @import("lifecycle.zig").SessionAcceptObservation, failure: OperationFailure) void {
    const observer = observation.observer;
    if (observer.arrival_failed) |notify| {
        notify(observer.ctx, observation.tag, failure);
    } else {
        self.reportUnhandledFailure(failure);
    }
}

/// Record a provider callback contract violation at the driver boundary.
pub fn failProviderContract(self: *HostRuntime) void {
    noteTerminalFailure(self, error.ProviderContract);
}

pub fn reportObservedFailure(self: *HostRuntime, observer: anytype, tag: u64, cause: anyerror) void {
    if (self.terminal_failure != null) {
        noteTerminalFailure(self, cause);
        observer.abandoned(observer.ctx, tag);
        return;
    }
    observer.failed(observer.ctx, tag, OperationFailure.fromError(cause));
}

pub fn reportObservedOperationFailure(self: *HostRuntime, observer: anytype, tag: u64, failure: OperationFailure) void {
    if (self.terminal_failure != null) {
        noteTerminalOperationFailure(self, failure);
        observer.abandoned(observer.ctx, tag);
        return;
    }
    observer.failed(observer.ctx, tag, failure);
}

pub fn reportObservedFailureChain(
    self: *HostRuntime,
    observer: anytype,
    tag: u64,
    failure: net.netlayer.ListenFailure,
) void {
    if (self.terminal_failure != null) {
        noteTerminalOperationFailure(self, .fromChain(failure));
        observer.abandoned(observer.ctx, tag);
        return;
    }
    observer.failed(observer.ctx, tag, OperationFailure.fromChain(failure));
}

pub fn reportListenAttemptFailure(
    self: *HostRuntime,
    observer: anytype,
    tag: u64,
    attempt: *net.netlayer.ListenAttempt,
    cause: anyerror,
) void {
    var failure = net.netlayer.ListenFailure.init(cause);
    if (attempt.deinit()) |cleanup| failure.noteChain(cleanup);
    reportObservedFailureChain(self, observer, tag, failure);
}

pub fn terminalFailure(self: *const HostRuntime) ?OperationFailure {
    return self.terminal_failure;
}

pub fn operationFailure(self: *const HostRuntime, cause: anyerror) OperationFailure {
    return self.terminal_failure orelse OperationFailure.fromError(cause);
}
