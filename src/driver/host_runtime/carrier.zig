//! Physical carrier close, retirement, and wire allocation release.

const std = @import("std");

const engine = @import("engine");
const net = @import("net");

const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;
const Internal = runtime.Internal;
const pending_state = @import("pending.zig");
const OperationFailure = @import("../operation_failure.zig").OperationFailure;
const Wire = HostRuntime.Wire;
const transport_close_ms = runtime.transport_close_ms;

/// Report whether a deadline was due and the carrier sweep ran.
pub fn progressCarrierCloseDeadlines(self: *HostRuntime) bool {
    const nearest = self.nearest_carrier_close_ms orelse return false;
    const now_ms = self.nowMs();
    if (now_ms < nearest) return false;
    var next_nearest: ?i64 = null;
    var wires = self.wires.valueIterator();
    while (wires.next()) |wire| {
        const deadline = wire.*.carrier_close_deadline_ms orelse continue;
        if (deadline <= now_ms) {
            if (wire.*.closed) progressWireCarrierClose(self, wire.*) else expireOpenWire(self, wire.*);
        } else {
            next_nearest = @min(next_nearest orelse deadline, deadline);
        }
    }
    var retiring = self.retiring_wires;
    while (retiring) |wire| {
        retiring = wire.retiring_next;
        const deadline = wire.carrier_close_deadline_ms orelse continue;
        // Completing an abort can free this detached wire.
        if (deadline <= now_ms) {
            progressWireCarrierClose(self, wire);
        } else {
            next_nearest = @min(next_nearest orelse deadline, deadline);
        }
    }
    // Exact again after the walk: every deadline still held was just seen.
    self.nearest_carrier_close_ms = if (self.carrier_close_waiters == 0) null else next_nearest;
    return true;
}

/// Bound an open wire's wait at the end of its partner's stream
/// (`pump.finishAtEndOfStream`) by `transport_close_ms` from its first visit
/// here. The same deadline then bounds the carrier close that follows.
pub fn armEndOfStreamDeadline(self: *HostRuntime, wire: *Wire) void {
    std.debug.assert(!wire.closed);
    if (wire.carrier_close_deadline_ms == null) armCarrierCloseDeadline(self, wire, self.nowMs() +| transport_close_ms);
}

/// Bound each session that ended while a drain waits for memory. Its CLOSE is
/// queued behind the action the drain could not finish, so a shortage that
/// lasts would hold its wire open. The deadline runs from the first refused
/// drain that finds the session ended, and a CLOSE that runs sooner keeps it
/// for the carrier.
pub fn boundRetainedCloses(self: *HostRuntime) void {
    var wires = self.wires.valueIterator();
    while (wires.next()) |held| {
        const wire = held.*;
        if (wire.closed or wire.carrier_close_deadline_ms != null) continue;
        if (!wire.session.lifecyclePhase().condemned()) continue;
        armCarrierCloseDeadline(self, wire, self.nowMs() +| transport_close_ms);
    }
}

/// Close an open wire whose wait reached its deadline: the end of its
/// partner's stream (`armEndOfStreamDeadline`), or an ended session's CLOSE
/// that memory held back (`boundRetainedCloses`). The cause is `error.CloseTimedOut`, behind any failure the
/// transport itself holds, and output that did not leave is its consequence.
/// The wait spent the time a close has, so a carrier that does not close at
/// once is ended.
fn expireOpenWire(self: *HostRuntime, wire: *Wire) void {
    var failure: OperationFailure = .fromError(error.CloseTimedOut);
    if (takeWireFailure(self, wire)) |held| {
        failure = held;
        failure.note(error.CloseTimedOut);
    }
    if (wire.session.discardsOutput(@intFromBool(wire.link.pending != null))) failure.note(error.QueuedOutputDiscarded);
    closeWireFailure(self, wire, failure);
    if (!wire.carrierClosed()) endExpiredCarrier(self, wire);
}

/// Arm one wire's carrier-close deadline and fold it into the cached nearest.
fn armCarrierCloseDeadline(self: *HostRuntime, wire: *Wire, deadline_ms: i64) void {
    std.debug.assert(wire.carrier_close_deadline_ms == null);
    wire.carrier_close_deadline_ms = deadline_ms;
    self.carrier_close_waiters += 1;
    self.nearest_carrier_close_ms = @min(self.nearest_carrier_close_ms orelse deadline_ms, deadline_ms);
}

/// Clear one wire's carrier-close deadline. The cached nearest may now be
/// early. It is re-derived by the walk it wakes, and cleared outright once no
/// wire holds a deadline.
fn clearCarrierCloseDeadline(self: *HostRuntime, wire: *Wire) void {
    if (wire.carrier_close_deadline_ms == null) return;
    wire.carrier_close_deadline_ms = null;
    self.carrier_close_waiters -= 1;
    if (self.carrier_close_waiters == 0) self.nearest_carrier_close_ms = null;
}

/// Hold one close publication for a wire the stepped face is adopting. The
/// blocking face publishes no closes and holds nothing. A wire holds its
/// seat from adoption until its carrier completes or it detaches, so the
/// wire keeps no flag of its own: `suppressWireCloseEvent` and
/// `finishWireCarrierClose` are the only two consumers, and each is reached
/// exactly once per wire.
pub fn reserveCloseEvent(self: *HostRuntime) !void {
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| try stepped.close_observer.reserve(stepped.close_observer.ctx),
    }
}

pub fn releaseCloseEvent(self: *HostRuntime) void {
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| stepped.close_observer.release(stepped.close_observer.ctx),
    }
}

/// Free one wire's transport and buffers. The caller owns the `wires` row.
/// The resident routing row leaves here with the link it routes. A freed
/// wire's carrier has completed, so its close seat is already consumed.
pub fn freeWire(self: *HostRuntime, wire: *Wire) void {
    std.debug.assert(wire.carrierClosed());
    const rl = &wire.link;
    std.debug.assert(self.resident_wires.remove(.{ .resident = rl.index, .conn = rl.conn }));
    if (rl.pending) |*pending| pending.frame.deinit();
    rl.parked.deinit(self.allocator);
    self.allocator.destroy(wire);
}

/// Take a wire out of `wires`, the one place a wire leaves it before
/// teardown, so it leaves the held-input list here too.
pub fn dropWire(self: *HostRuntime, peer_handle: engine.PeerHandle) void {
    const wire = self.wires.fetchRemove(peer_handle) orelse return;
    self.held_wires.remove(wire);
    retireConsumedWire(self, wire);
}

/// A session released before its carrier completed reports no close: give the
/// seat back now, before the wire detaches into runtime-owned retirement. A
/// wire whose carrier already completed consumed its seat in
/// `finishWireCarrierClose`.
fn suppressWireCloseEvent(self: *HostRuntime, wire: *Wire) void {
    if (wire.carrierClosed()) return;
    std.debug.assert(!wire.detached);
    releaseCloseEvent(self);
}

fn retireConsumedWire(self: *HostRuntime, wire: *Wire) void {
    suppressWireCloseEvent(self, wire);
    if (wire.carrierClosed()) {
        freeWire(self, wire);
        return;
    }
    wire.detached = true;
    wire.retiring_prev = null;
    wire.retiring_next = self.retiring_wires;
    if (self.retiring_wires) |head| head.retiring_prev = wire;
    self.retiring_wires = wire;
    // A close already waiting on the provider has no recipient left: the
    // resident may hand its result to its sink or return the report here.
    if (wire.closed) progressWireCarrierClose(self, wire) else closeWire(self, wire, null);
}

fn unlinkRetiringWire(self: *HostRuntime, wire: *Wire) void {
    std.debug.assert(wire.detached);
    if (wire.retiring_prev) |previous|
        previous.retiring_next = wire.retiring_next
    else
        self.retiring_wires = wire.retiring_next;
    if (wire.retiring_next) |next| next.retiring_prev = wire.retiring_prev;
    wire.detached = false;
    wire.retiring_prev = null;
    wire.retiring_next = null;
}

/// A resident package stays the asynchronous owner of a carrier close and is
/// joined in the deinit barrier. After fail-stop the runtime drains no actions and polls no resident, so
/// a closing session's carrier would never report. Force each one closed as
/// teardown does, carrying the runtime's terminal cause. A resident's package
/// release joins the physical operation.
pub fn forceClosingCarriers(self: *HostRuntime, cause: OperationFailure) void {
    var wires = self.wires.valueIterator();
    while (wires.next()) |wire| {
        if (wire.*.carrierClosed() or wire.*.session.lifecyclePhase() == .active) continue;
        noteWireCloseFailure(wire.*, cause);
        forceWireCarrierClose(self, wire.*);
    }
    var retiring = self.retiring_wires;
    while (retiring) |wire| {
        const next = wire.retiring_next;
        // The terminal latch already owns this cause. A detached wire keeps
        // only its own failures for the diagnostic observer.
        forceWireCarrierClose(self, wire);
        retiring = next;
    }
}

pub fn forceWireCarrierClose(self: *HostRuntime, wire: *Wire) void {
    if (!wire.closed) closeWire(self, wire, null);
    if (wire.carrierClosed()) return;
    finishWireCarrierClose(self, wire);
}

/// Mark a wire closed and break its session vows without freeing its shell.
/// A failure the transport holds is more exact than `cause` and takes its
/// place, except that discarded output stays as that failure's consequence.
pub fn closeWire(self: *HostRuntime, wire: *Wire, cause: ?anyerror) void {
    if (wire.closed) return;
    var failure = takeWireFailure(self, wire) orelse
        return closeWireFailure(self, wire, if (cause) |err| .fromError(err) else null);
    if (cause == @as(?anyerror, error.QueuedOutputDiscarded)) failure.note(error.QueuedOutputDiscarded);
    closeWireFailure(self, wire, failure);
}

/// Close `wire` because a read of its transport failed with `err`. On a
/// session nothing else is closing, that is the session's error. On one that
/// is closing (`HostSession.closing`) the read matters only for the output it
/// takes along: the read's error with that discard as its consequence, or a
/// clean close. A clean close leaves the read's own report with the resident.
/// A resident that could not send bytes it took reports that from its close
/// (`settleCarrierClose`), and that failure is the session's.
pub fn closeWireForFailedRead(self: *HostRuntime, wire: *Wire, err: anyerror) void {
    if (wire.closed) return;
    if (!wire.session.closing()) return closeWire(self, wire, err);
    if (!wire.session.discardsOutput(@intFromBool(wire.link.pending != null))) return closeWireFailure(self, wire, null);
    var failure = takeWireFailure(self, wire) orelse OperationFailure.fromError(err);
    failure.note(error.QueuedOutputDiscarded);
    closeWireFailure(self, wire, failure);
}

fn takeWireFailure(self: *HostRuntime, wire: *Wire) ?OperationFailure {
    const rl = &wire.link;
    const report = self.residents.items[rl.index].resident.takeFailure(rl.conn) orelse return null;
    return OperationFailure.fromReport(report);
}

fn closeWireFailure(self: *HostRuntime, wire: *Wire, failure: ?OperationFailure) void {
    if (failure) |reported| noteWireCloseFailure(wire, reported);
    if (!wire.closed) {
        wire.closed = true;
        // A closed wire holds nothing the sweep can move (`listable`).
        self.held_wires.remove(wire);
        // A wait that ends in `expireOpenWire` already armed it.
        if (wire.carrier_close_deadline_ms == null) armCarrierCloseDeadline(self, wire, self.nowMs() +| transport_close_ms);
        const reason = if (wire.close_failure) |value| value.chain.primaryName() else "connection closed";
        wire.session.host.retireTransport(wire.session, reason) catch |err|
            closeTailFailed(self, err);
    }
    // The carrier is asked to close even when that wait spent the deadline,
    // which then ends a close that stays pending.
    if (!wire.carrierClosed()) requestCarrierClose(self, wire);
}

/// The core's close tail failed after the wire closed. The tail is host-wide
/// pump work that can belong to any session, so the wire's own close failure
/// records nothing and a clean close stays clean. A shortage of memory leaves
/// that work queued for the next drain, and outbound pressure leaves it for
/// the flush wake the core already published. Any other failure latches as
/// the loop's terminal failure.
pub fn closeTailFailed(self: *HostRuntime, err: anyerror) void {
    switch (err) {
        // tolerant: the next drain reruns the pump (`resumeWorkForActionDrain`),
        // and a shortage that lasts leaves that drain retained behind the
        // deadline, which wakes the step's wait for the rerun.
        error.OutOfMemory => Internal.noteMemoryDebt(self),
        // tolerant: the core published the flush wake that brings the rerun
        // when the session's window opens, so no deadline is owed.
        error.OutboundBackpressure => {},
        else => Internal.noteTerminalFailure(self, err),
    }
}

/// Record `later` on `wire`: its first failure is the close's cause, and each
/// one after it joins that cause as a consequence.
pub fn noteWireCloseFailure(wire: *Wire, later: OperationFailure) void {
    if (wire.close_failure) |*primary|
        primary.noteFailure(later)
    else
        wire.close_failure = later;
}

pub fn progressWireCarrierClose(self: *HostRuntime, wire: *Wire) void {
    if (!wire.closed or wire.carrierClosed()) return;
    const expired = if (wire.carrier_close_deadline_ms) |deadline|
        self.nowMs() >= deadline
    else
        false;
    if (!expired) return requestCarrierClose(self, wire);
    noteWireCloseFailure(wire, .fromError(error.CloseTimedOut));
    endExpiredCarrier(self, wire);
}

/// Ask the resident to close the carrier, or to say how that close went.
/// While it is pending the carrier stays open.
fn requestCarrierClose(self: *HostRuntime, wire: *Wire) void {
    const rl = &wire.link;
    settleCarrierClose(self, wire, self.residents.items[rl.index].resident.connCloseOutcome(rl.conn, closeMode(wire)));
}

/// End a carrier whose requested close is pending past its deadline. A
/// resident that can abort drops the connection now, returning its socket and
/// read buffer to the pool. One that cannot still owns the operation and joins
/// it at release, because a timeout cannot fabricate physical completion.
fn endExpiredCarrier(self: *HostRuntime, wire: *Wire) void {
    clearCarrierCloseDeadline(self, wire);
    const rl = &wire.link;
    if (self.residents.items[rl.index].resident.connAbortOutcome(rl.conn, closeMode(wire))) |outcome|
        return settleCarrierClose(self, wire, outcome);
    if (wire.detached) return;
    const row = Internal.pendingOpenFor(self, wire.session) orelse return;
    updateOpenCloseVerdict(row, wire.close_failure);
    Internal.nudgeIfWorkRemains(self);
}

/// A detached wire has no caller left to receive a close result.
fn closeMode(wire: *const Wire) net.multiplexed_resident.CloseMode {
    return if (wire.detached) .no_wait else .awaited;
}

fn settleCarrierClose(self: *HostRuntime, wire: *Wire, outcome: net.multiplexed_resident.TeardownOutcome) void {
    switch (outcome) {
        .complete => finishWireCarrierClose(self, wire),
        .pending => {},
        .failed => |reported| {
            noteWireCloseFailure(wire, .fromReport(reported));
            finishWireCarrierClose(self, wire);
        },
    }
}

/// Give a staged open its carrier verdict at completion or at its close
/// deadline. A report waiting on memory keeps that wait.
fn updateOpenCloseVerdict(row: *pending_state.Open, cause: ?OperationFailure) void {
    switch (row.stage) {
        .handshake => |*handshake| handshake.close_cause = cause orelse handshake.close_cause,
        .opened_report => |*opened| {
            opened.close_cause = cause orelse opened.close_cause;
            if (opened.wait == .carrier_closing) opened.wait = .ready;
        },
        .resident_dial, .retry_wait, .failed_report, .reporting => {},
    }
}

fn finishWireCarrierClose(self: *HostRuntime, wire: *Wire) void {
    if (wire.carrierClosed()) return;
    wire.carrier_closed = true;
    clearCarrierCloseDeadline(self, wire);
    if (self.open_wire_count == 0)
        self.failProviderContract()
    else
        self.open_wire_count -= 1;
    if (wire.detached) {
        if (wire.close_failure) |failure| self.reportUnhandledFailure(failure);
        unlinkRetiringWire(self, wire);
        freeWire(self, wire);
        Internal.nudgeIfWorkRemains(self);
        return;
    }
    // A staged dial reports through its dial path; it was never visible to the
    // close observer, so its seat goes back unused.
    if (Internal.pendingOpenFor(self, wire.session)) |row| {
        updateOpenCloseVerdict(row, wire.close_failure);
        releaseCloseEvent(self);
        Internal.nudgeIfWorkRemains(self);
        return;
    }
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| {
            const observer = stepped.close_observer;
            self.observer_callback_depth += 1;
            defer self.observer_callback_depth -= 1;
            observer.closed(observer.ctx, wire.session, wire.close_failure);
        },
    }
    Internal.nudgeIfWorkRemains(self);
}
