//! Host-wide and per-session pump steps, including terminal cleanup progress.

const std = @import("std");

const engine = @import("engine");
const actors = @import("actors");
const net = @import("net");
const driver_core = @import("driver_core");

const actions = @import("actions.zig");
const carrier = @import("carrier.zig");
const descriptor_wait = @import("descriptor_wait.zig");
const held_input = @import("held_input.zig");
const lifecycle = @import("lifecycle.zig");
const listener_setup = @import("listener_setup.zig");
const opens = @import("opens.zig");
const resident_shutdown = @import("resident_shutdown.zig");
const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;
const Internal = runtime.Internal;
const Budget = driver_core.Budget;
const OperationFailure = @import("../operation_failure.zig").OperationFailure;
const StepGoal = lifecycle.StepGoal;

const FlagProbe = struct {
    runtime: *HostRuntime,
    handle: engine.PeerHandle,
    flag: *const bool,

    pub fn done(self: *FlagProbe) bool {
        if (!self.flag.*) return false;
        const wire = self.runtime.wires.get(self.handle) orelse return true;
        if (wire.closed) return true;
        return !wire.link.output.unwritten();
    }

    pub fn resumeSkip(self: *FlagProbe) ?*driver_core.HostSession {
        _ = self;
        return null;
    }

    pub fn peer(self: *FlagProbe) ?engine.PeerHandle {
        return self.handle;
    }
};

/// Pump until `flag` fires under the caller's bounded wait policy.
pub fn pumpUntilFlag(self: *HostRuntime, session: *driver_core.HostSession, flag: *const bool, budget: Budget) !void {
    try self.refuseReentry();
    self.enterDriver();
    defer self.leaveDriver();
    const handle = session.peer_handle;
    if (!self.sessionEventIsLive(handle, session)) return driver_core.Error.SessionNotOwned;
    var probe = FlagProbe{ .runtime = self, .handle = handle, .flag = flag };
    try Internal.pumpUntilProbe(self, &probe, self.budgetDeadline(budget));
}

pub const VowProbe = struct {
    runtime: *HostRuntime,
    id: u64,
    listener: actors.Listener,
    fired: bool = false,
    home: ?engine.PeerHandle = null,

    fn fire(ctx: *anyopaque, home: ?engine.PeerHandle, resolution: actors.Resolution) void {
        const self: *VowProbe = @ptrCast(@alignCast(ctx));
        self.home = home;
        self.fired = true;
        self.listener.func(self.listener.ctx, resolution);
    }

    pub fn peer(self: *VowProbe) ?engine.PeerHandle {
        if (self.fired) return self.home;
        const row = self.runtime.core.vows.get(self.id) orelse return null;
        return row.peer();
    }

    pub fn done(self: *VowProbe) bool {
        if (!self.fired) return false;
        const wire = self.runtime.wires.get(self.home orelse return true) orelse return true;
        return wire.closed or !wire.link.output.unwritten();
    }

    pub fn resumeSkip(_: *VowProbe) ?*driver_core.HostSession {
        return null;
    }

    pub fn attend(self: *VowProbe) !void {
        if (self.fired) return;
        const wire = self.runtime.wires.get(self.peer() orelse return) orelse return;
        if (!wire.attended) try self.runtime.attendSession(wire.session);
    }
};

/// The wait owns its stack observation until it fires or is canceled. A
/// deferred vow can acquire a different home while the pump runs.
pub fn awaitSessionVow(self: *HostRuntime, session: *driver_core.HostSession, wait: driver_core.Host.Wait, listener: actors.Listener) !?engine.PeerHandle {
    try self.refuseReentry();
    self.enterDriver();
    defer self.leaveDriver();
    if (!self.sessionEventIsLive(session.peer_handle, session)) return driver_core.Error.SessionNotOwned;
    var probe = VowProbe{ .runtime = self, .id = undefined, .listener = listener };
    probe.id = try self.core.observeWait(session, wait, .{ .ctx = &probe, .func = VowProbe.fire });
    defer if (!probe.fired) self.core.cancelObservedVow(probe.id, &probe);
    try self.attendSession(session);
    try probe.attend();
    try Internal.pumpUntilProbe(self, &probe, self.budgetDeadline(self.opts.settle));
    return probe.home;
}

/// One bounded pump step for a view's `stepReadable`/`serve` loops: drain
/// actions, wait up to `timeout_ms`, feed one readable wire. Reports progress
/// from `session`'s perspective. Null means the wait ended with nothing to
/// service. The wait polls instead of parking while the sweep has work
/// (`parkBoundMs`).
pub fn stepSession(self: *HostRuntime, session: *driver_core.HostSession, timeout_ms: i32) !?net.Progress {
    try self.refuseReentry();
    if (session.host != self.core) return driver_core.Error.SessionNotOwned;
    self.enterDriver();
    defer self.leaveDriver();
    try progressDueCloses(self);
    if (self.terminal_failure) |failure| return failure.chain.cause;
    // Every wait on this face applies the mailbox first; `serve` runs this one
    // rather than `pumpUntilProbe`, and a settle must not wait for whichever
    // loop the caller happened to pick.
    try Internal.applySettleMailbox(self);
    _ = try Internal.resumeFeedTails(self, null);
    _ = try Internal.attempt(self, .operational, .turn);
    try Internal.advancePendingOpens(self);
    Internal.advancePendingListeners(self);
    const session_wire = self.wires.get(session.peer_handle) orelse return .closed;
    if (session_wire.session != session) return driver_core.Error.SessionNotOwned;
    if (session_wire.closed) return .closed;
    const index = try Internal.waitAnySource(self, Internal.parkBoundMs(self, timeout_ms, null), false) orelse {
        try progressDueCloses(self);
        if (self.terminal_failure) |failure| return failure.chain.cause;
        const wire = self.wires.get(session.peer_handle) orelse return .closed;
        return if (wire.closed) .closed else null;
    };
    const fed = try Internal.serviceResident(self, index, .{ .fixed = session.peer_handle });
    _ = try Internal.attempt(self, .operational, .turn);
    const wire = self.wires.get(session.peer_handle) orelse return .closed;
    if (wire.closed) return .closed;
    return if (fed > 0) .{ .received = fed } else .idle;
}

/// One host-wide pump step (ADR-0024): apply the settle mailbox, drain actions,
/// wait up to `timeout_ms` for any ready source, service it, and drain again.
/// Null means nothing held could resume and the wait ended with nothing to
/// service. `.idle` means a source was serviced, held input resumed, or the
/// drain yielded core work to the embedder's reactor, without a counted frame. A resident feed reports through its
/// sinks, while a wire closure surfaces through the close observer. When work
/// remains only in userland buffers, the step posts the readiness wake so a
/// parked embedder re-enters instead of stranding it. `LoopTerminal` means
/// `terminalFailure()` holds the cause. `Canceled` belongs to this I/O task.
pub fn stepAny(self: *HostRuntime, timeout_ms: i32) error{ ReenteredHost, WrongThread, LoopTerminal, Canceled }!?net.Progress {
    try self.refuseReentry();
    self.enterDriver();
    defer self.leaveDriver();
    if (self.terminal_failure) |failure| {
        // Core close barriers can still advance on mailbox or deadline wakes.
        // Every admitted public step nevertheless reports the retained cause.
        _ = stepAfterTerminalFailure(self, timeout_ms, .none, failure) catch |err| {
            if (err == error.Canceled) return error.Canceled;
        };
        return error.LoopTerminal;
    }
    return stepAnyOwned(self, timeout_ms, .none);
}

/// Drive a loop whose embedder drains published events before pumping again.
/// The loop owns its I/O task. Cancellation therefore ends that loop, while a
/// retained failure takes precedence over queued events and never parks.
pub fn stepEventLoop(self: *HostRuntime, timeout_ms: i32, events_queued: bool) error{ ReenteredHost, WrongThread, LoopTerminal }!?net.Progress {
    if (self.terminal_failure == null and events_queued) {
        try self.refuseReentry();
        return .idle;
    }
    return stepAny(self, if (self.terminal_failure == null) timeout_ms else 0) catch |err| switch (err) {
        error.Canceled => {
            if (self.terminal_failure == null) self.noteTerminalFailure(err);
            return error.LoopTerminal;
        },
        else => |failure| return failure,
    };
}

pub fn stepAnyToward(self: *HostRuntime, timeout_ms: i32, goal: StepGoal) !?net.Progress {
    self.enterDriver();
    defer self.leaveDriver();
    if (self.terminal_failure) |failure| {
        return stepAfterTerminalFailure(self, timeout_ms, goal, failure) catch |err| {
            if (err == error.LoopTerminal) return failure.chain.cause;
            return err;
        };
    }
    return stepAnyOwned(self, timeout_ms, goal) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.LoopTerminal => self.terminal_failure.?.chain.cause,
    };
}

/// A wire failure closes that wire, a claim failure retires the arrival,
/// and the core retains work refused for memory or outbound capacity. The
/// remaining failures prevent the Host from completing the turn. A caller
/// canceling its own I/O task keeps both the loop and its pending actions.
fn stepAnyOwned(self: *HostRuntime, timeout_ms: i32, goal: StepGoal) error{ LoopTerminal, Canceled }!?net.Progress {
    if (self.terminal_failure != null) return error.LoopTerminal;
    const close_was_pending = self.closeOutcome() == .pending;
    const progress = try stepTurn(self, timeout_ms, goal);
    // The step that completes the close answers progress once, wherever in
    // the turn it completed, so an embedder that waits on step activity
    // observes the close without polling for it.
    if (close_was_pending and self.closeOutcome() != .pending) return .idle;
    return progress;
}

fn stepTurn(self: *HostRuntime, timeout_ms: i32, goal: StepGoal) error{ LoopTerminal, Canceled }!?net.Progress {
    self.readTurnClock();
    defer self.turn_ms = null;
    const open_wires = self.open_wire_count;
    progressCloses(self) catch |err| return turnFailure(self, err);
    if (self.terminal_failure != null) return error.LoopTerminal;
    if (self.closeOutcome() != .pending) {
        // No later step reaches the park that reads the wake, so a wake
        // posted before the close completed is consumed here. Left unread it
        // would hold the readiness descriptor raised for good.
        drainReadinessWake(self);
        if (self.terminal_failure != null) return error.LoopTerminal;
        return null;
    }
    Internal.applySettleMailbox(self) catch |err| return turnFailure(self, err);
    // Input the sweep moved is progress no source reports, so a step that
    // services nothing else still answers `.idle` for it.
    const unserviced: ?net.Progress = if (Internal.resumeFeedTails(self, null) catch |err| return turnFailure(self, err)) .idle else null;
    _ = Internal.attempt(self, .operational, .turn) catch |err| return turnFailure(self, err);
    Internal.advancePendingOpens(self) catch |err| return turnFailure(self, err);
    Internal.advancePendingListeners(self);
    if (self.terminal_failure != null) return error.LoopTerminal;
    // Immediate lifecycle work can satisfy a blocking convenience. Check its
    // barrier at the one boundary after which this step may park. A carrier
    // the prelude retired inline (a resident close that completed within its
    // verb) leaves no descriptor to wake a park, so the caller observes the
    // closed session now.
    if (goal.reached(self) or self.open_wire_count < open_wires) {
        return finishTurn(self, unserviced);
    }
    // The prelude can retire the close's last carrier after the opening
    // close work ran. A resident is then due its ask, and no source would
    // end a park to make it.
    if (resident_shutdown.due(self)) {
        progressCloses(self) catch |err| return turnFailure(self, err);
        return finishTurn(self, unserviced);
    }
    const index = (Internal.waitAnySource(self, Internal.parkBoundMs(self, timeout_ms, null), true) catch |err| return turnFailure(self, err)) orelse {
        // The park may have ended on a staged operation's clamped deadline;
        // settle it now rather than a step later.
        self.readTurnClock();
        Internal.advancePendingOpens(self) catch |err| return turnFailure(self, err);
        Internal.advancePendingListeners(self);
        progressCloses(self) catch |err| return turnFailure(self, err);
        return finishTurn(self, unserviced);
    };
    self.readTurnClock();
    _ = Internal.serviceResident(self, index, null) catch |err| return turnFailure(self, err);
    _ = Internal.attempt(self, .operational, .turn) catch |err| return turnFailure(self, err);
    Internal.advancePendingOpens(self) catch |err| return turnFailure(self, err);
    Internal.advancePendingListeners(self);
    progressCloses(self) catch |err| return turnFailure(self, err);
    return finishTurn(self, .idle);
}

/// Deliver work that became due during a blocking turn before the probe can
/// return its own timeout. A new memory refusal keeps its own retry turn.
/// With no deadline armed after the attempt, the pass returns on the turn's
/// existing reading, so a probe deadline that passes during the attempt is
/// seen at the next wait, which the kernel ends at once at that absolute
/// deadline.
pub fn progressProbeWork(self: *HostRuntime, intent: actions.FlushIntent) !void {
    while (self.terminal_failure == null) {
        try progressDueCloses(self);
        if (Internal.progressCarrierCloseDeadlines(self)) self.readTurnClock();
        if (self.terminal_failure != null) return;
        const attempt_ms = self.nowMs();
        const memory_retry = self.core.memory_retry_due_ms;
        const resident_retry = self.resident_retry_due_ms;
        _ = try Internal.attempt(self, .operational, intent);
        if (!passDeadlineArmed(self)) return;
        self.readTurnClock();
        const open_deadline = if (self.pending_opens.items.len != 0) blk: {
            const next = try opens.sweepPendingOpens(self, true);
            self.readTurnClock();
            break :blk next;
        } else null;
        const listener_deadline = if (self.pending_listeners.items.len != 0) blk: {
            const next = listener_setup.sweepPendingListeners(self, true);
            self.readTurnClock();
            break :blk next;
        } else null;
        const now = self.nowMs();
        if (dueBy(self.nearest_carrier_close_ms, now) or dueBy(open_deadline, now) or dueBy(listener_deadline, now)) continue;
        // Closing one session can cross another session's grace period.
        if (self.core.closeWaitMs(now) == 0) continue;
        if (crossedRetry(memory_retry, self.core.memory_retry_due_ms, attempt_ms, now)) continue;
        if (crossedRetry(resident_retry, self.resident_retry_due_ms, attempt_ms, now)) continue;
        return;
    }
}

/// Whether any deadline the checks above evaluate is armed: a carrier close,
/// a pending open or listener, a Host or session close, or a memory or
/// resident retry. The open and listener checks read due times their sweeps
/// return after a fresh reading, so this lists armed state beside the checks
/// rather than sharing one list with them.
fn passDeadlineArmed(self: *const HostRuntime) bool {
    return self.nearest_carrier_close_ms != null or
        self.pending_opens.items.len != 0 or
        self.pending_listeners.items.len != 0 or
        self.core.nearestCloseDeadline() != null or
        self.core.memory_retry_due_ms != null or
        self.resident_retry_due_ms != null;
}

fn progressCloses(self: *HostRuntime) !void {
    try Internal.progressSessionCloses(self);
    try Internal.progressClose(self, .operational);
}

pub fn progressDueCloses(self: *HostRuntime) !void {
    if (self.terminal_failure != null) return;
    if (self.core.closeWaitMs(self.nowMs()) != 0) return;
    try progressCloses(self);
    if (self.turn_ms != null) self.readTurnClock();
}

fn dueBy(deadline: ?i64, now: i64) bool {
    return if (deadline) |bound| bound <= now else false;
}

fn crossedRetry(previous: ?i64, current: ?i64, before: i64, now: i64) bool {
    const deadline = previous orelse return false;
    return current == deadline and before < deadline and deadline <= now;
}

fn finishTurn(self: *HostRuntime, progress: ?net.Progress) error{LoopTerminal}!?net.Progress {
    if (self.terminal_failure == null) nudgeIfWorkRemains(self);
    if (self.terminal_failure != null) return error.LoopTerminal;
    return progress orelse if (actions.yieldedWorkRemains(self)) .idle else null;
}

fn turnFailure(self: *HostRuntime, err: anyerror) error{ LoopTerminal, Canceled } {
    if (self.terminal_failure == null) {
        if (err == error.Canceled) return error.Canceled;
        self.noteTerminalFailure(err);
    }
    return error.LoopTerminal;
}

/// Keep core-owned close barriers executable after a provider violates its
/// contract without making another operational call through that provider.
/// Only mailbox settles, monotonic deadlines, and release callbacks remain
/// live. The wake posted by close initiation is consumed here explicitly.
/// Leaving it unread would turn accidental busy-spinning into liveness.
fn stepAfterTerminalFailure(self: *HostRuntime, timeout_ms: i32, goal: StepGoal, failure: OperationFailure) !?net.Progress {
    if (!terminalCleanupPending(self)) return error.LoopTerminal;
    drainReadinessWake(self);
    carrier.forceClosingCarriers(self, failure);

    try Internal.applySettleMailboxWith(self, .cleanup_only);
    try Internal.progressSessionCloses(self);
    try Internal.progressClose(self, .cleanup_only);
    if (goal.reached(self) or !terminalCleanupPending(self)) return null;

    try waitForTerminalSignal(self, timeout_ms);
    drainReadinessWake(self);
    carrier.forceClosingCarriers(self, failure);
    try Internal.applySettleMailboxWith(self, .cleanup_only);
    try Internal.progressSessionCloses(self);
    try Internal.progressClose(self, .cleanup_only);
    return null;
}

fn drainReadinessWake(self: *HostRuntime) void {
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| stepped.ready_set.drainWake() catch |err| self.noteTerminalFailure(err),
    }
}

/// Park only on sources that remain legal after provider fail-stop. Wire,
/// resident, listener, and staged-open descriptors are deliberately absent.
pub fn waitForTerminalSignal(self: *HostRuntime, timeout_ms: i32) error{ LoopTerminal, Canceled }!void {
    if (timeout_ms == 0) return;
    const now_ms = self.nowMs();
    const limit = descriptor_wait.Wait.forDuration(now_ms, timeout_ms).sooner(pendingDeadline(self, now_ms));
    if (limit.remaining(now_ms) == 0) return;

    self.extra_fd_scratch.clearRetainingCapacity();
    if (self.mailbox) |mailbox|
        self.extra_fd_scratch.appendAssumeCapacity(mailbox.wakeFd());
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| self.extra_fd_scratch.appendAssumeCapacity(stepped.ready_set.wakeFd()),
    }

    // The limit's reading can be a turn's, taken before the cleanup above, so
    // the wait takes its own.
    _ = descriptor_wait.wait(self, .terminal, limit, null) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        // The descriptor failure latched behind the primary.
        else => error.LoopTerminal,
    };
}

pub fn terminalCleanupPending(self: *HostRuntime) bool {
    switch (self.core.lifecyclePhase()) {
        .finishing, .terminating => return true,
        // The core closes first. Each carrier still owes its session the close
        // that names the loop's failure.
        .closed => return self.open_wire_count != 0 or self.closing_claims.count() != 0,
        .active => {},
    }
    var wires = self.wires.valueIterator();
    while (wires.next()) |wire| {
        if (wire.*.session.lifecyclePhase() != .active) return true;
    }
    return false;
}

/// Preserve readiness when work already left the kernel's observable buffers
/// and the next step's sweep can move it (`sweepWorkRemains`). Input that cannot
/// move until more bytes arrive is not such work, because those bytes raise
/// the descriptor themselves. Only a parked embedder can be stranded by such
/// work. The blocking face re-derives its wait set on every entry.
pub fn nudgeIfWorkRemains(self: *HostRuntime) void {
    const rs = switch (self.drive) {
        .blocking => return,
        .stepped => |*stepped| &stepped.ready_set,
    };
    var release = self.deferred_session_releases;
    while (release) |request| : (release = request.next) {
        const wire = self.wires.get(request.session.peer_handle);
        if (wire == null or wire.?.carrierClosed()) {
            rs.postWake() catch |err| self.noteTerminalFailure(err);
            return;
        }
    }
    if (Internal.pendingOpenRunnable(self) or Internal.sweepWorkRemains(self, null))
        rs.postWake() catch |err| self.noteTerminalFailure(err);
}

/// Post the stepped readiness wake for a runnable open or its report.
pub fn nudgeReadyOpens(self: *HostRuntime) void {
    const rs = switch (self.drive) {
        .blocking => return,
        .stepped => |*stepped| &stepped.ready_set,
    };
    if (Internal.pendingOpenRunnable(self)) rs.postWake() catch |err| self.noteTerminalFailure(err);
}

/// The turn is ending: every resident hands its staged sends to the kernel
/// now, in one batch per resident, and before a park its re-armed receives
/// too. A stepped turn ends before the embedder's park.
pub fn flushResidents(self: *HostRuntime, after: net.multiplexed_resident.AfterTurn) void {
    for (self.residents.items) |registered| registered.resident.beforeWait(after);
    // The effects just flushed may have left resident debt behind, or paid it.
    if (self.terminal_failure == null) Internal.reconcileResidentDebt(self);
}

/// The first resident at or after `start` holding a record, or null.
pub fn readyResident(self: *HostRuntime, start: usize) ?usize {
    const residents = self.residents.items.len;
    for (0..residents) |k| {
        const index = (start + k) % residents;
        if (self.residents.items[index].resident.readyPending()) return index;
    }
    return null;
}

/// The least time one spin round takes: reaping every resident through its
/// vtable and issuing a spin hint costs more than a nanosecond on any target.
const spin_round_floor_ns: i64 = 1;

/// Spin for the runtime's busy-poll window, or for `timeout_ms` when that
/// is shorter: reap every resident without a submit and return the first
/// that holds a record, starting the round at `start`. The window reads the runtime's `std.Io` clock, the one its deadlines read.
/// An injected clock may stand still while the thread spins, so the window
/// also caps the rounds at one per `spin_round_floor_ns`. A moving clock
/// always ends the spin first, and a still one ends it after at most
/// `max_busy_poll_ns` rounds.
pub fn spinForRecords(self: *HostRuntime, start: usize, timeout_ms: i32) ?usize {
    const residents = self.residents.items.len;
    // Spin for a short window checking for work before asking the kernel to
    // put this thread to sleep. Waking a sleeping thread costs more than the
    // spin when a reply is expected within microseconds (ADR-0060). The spin
    // is opt-in and keeps a core busy, so it pays off only for quick replies.
    var window_ns: i64 = @intCast(@min(self.opts.busy_poll_ns, std.math.maxInt(i64)));
    if (timeout_ms >= 0) window_ns = @min(window_ns, @as(i64, timeout_ms) * std.time.ns_per_ms);
    const started = net.clock.nowNs(self.io);
    var rounds_left = @divFloor(window_ns, spin_round_floor_ns);
    while (rounds_left > 0 and net.clock.nowNs(self.io) - started < window_ns) : (rounds_left -= 1) {
        for (0..residents) |k| {
            const index = (start + k) % residents;
            const resident = self.residents.items[index].resident;
            resident.reap();
            if (resident.readyPending()) return index;
        }
        std.atomic.spinLoopHint();
    }
    return null;
}

/// A resident that reaped completions inside a verb holds records no
/// descriptor reports. A stepped embedder parks on the readiness descriptor
/// next, so the runtime raises it whenever a resident holds such records as
/// the outermost verb returns. The blocking face asks the same question
/// before its own park (`waitAnySource`).
pub fn publishResidentRecords(self: *HostRuntime) void {
    const rs = switch (self.drive) {
        .blocking => return,
        .stepped => |*stepped| &stepped.ready_set,
    };
    rs.refresh() catch |err| {
        self.noteTerminalFailure(err);
        return;
    };
    for (self.residents.items) |registered| {
        if (!registered.resident.readyPending()) continue;
        rs.postWake() catch |err| self.noteTerminalFailure(err);
        return;
    }
}

/// The longest a nonblocking embedder may park on readiness before its
/// next zero-timeout step: milliseconds until the nearest pending-work
/// deadline (the close grace, a session's close grace, a dial or listener
/// setup budget, the retry of work a refused allocation left, a transport's
/// own timer), clamped at zero, or -1 when no finite deadline is pending and
/// readiness alone advances the loop. The blocking face applies the same
/// bound inside its own park (`boundWait`).
pub fn stepWaitMs(self: *const HostRuntime) i32 {
    const now_ms = self.nowMs();
    return boundWait(self, .forever, now_ms, null).limit.remaining(now_ms);
}

pub const BoundedWait = struct {
    /// For a blocking request, .poll means the rotation head is already
    /// due. Service timed_resident before waiting on descriptors.
    limit: descriptor_wait.Wait,
    /// The resident whose timed work ends the wait, which the runtime
    /// services when it does. Null when another deadline comes first.
    timed_resident: ?usize = null,
};

/// The wait `requested` allows, ended early by the nearest deadline of the
/// runtime or of a resident's timed work, which no descriptor reports. A
/// terminal runtime services no resident, so theirs no longer count.
pub fn boundWait(self: *const HostRuntime, requested: descriptor_wait.Wait, now_ms: i64, priority: ?usize) BoundedWait {
    var bounded: BoundedWait = .{ .limit = requested.sooner(pendingDeadline(self, now_ms)) };
    if (self.terminal_failure != null) return bounded;
    for (self.residents.items, 0..) |registered, index| {
        const remaining_ms = bounded.limit.remaining(now_ms);
        // A zero budget would make even an idle resident report zero. Ask
        // the rotation head for its own deadline so ties cannot hide it.
        const bound = registered.resident.waitBoundMs(if (index == priority) -1 else remaining_ms);
        if (index == priority and bound == 0) return .{ .limit = .poll, .timed_resident = index };
        if (bound < 0 or (remaining_ms >= 0 and bound >= remaining_ms)) continue;
        bounded = .{ .limit = .{ .deadline = now_ms +| bound }, .timed_resident = index };
    }
    return bounded;
}

/// A timer a descriptor poll would miss. The head of the rotation already
/// had its turn before the poll.
pub fn otherDueResident(self: *const HostRuntime, start: usize) ?usize {
    for (self.residents.items, 0..) |registered, index| {
        if (index != start and registered.resident.waitBoundMs(-1) == 0) return index;
    }
    return null;
}

/// The next deadline the runtime itself owns.
fn pendingDeadline(self: *const HostRuntime, now_ms: i64) ?i64 {
    const core_wait = self.core.closeWaitMs(now_ms);
    var nearest: ?i64 = if (core_wait >= 0) now_ms +| core_wait else null;
    // Terminal cleanup advances neither pending opens nor ready reports.
    if (self.terminal_failure == null) {
        for (self.pending_opens.items) |row| {
            const deadline = row.stage.wakeDeadlineMs() orelse continue;
            nearest = @min(nearest orelse deadline, deadline);
        }
        if (Internal.pendingOpenRunnable(self)) nearest = @min(nearest orelse now_ms, now_ms);
    }
    // The Host's own memory work runs in an action drain, which waits for the
    // drain's retry time when one is set, and never runs in terminal cleanup.
    const memory_due: ?i64 = if (self.terminal_failure != null) null else if (self.core.memoryDueMs(now_ms)) |due| @max(due, self.core.memory_retry_due_ms orelse due) else null;
    const clocks = [_]?i64{ self.nearest_carrier_close_ms, self.core.memory_retry_due_ms, memory_due, self.resident_retry_due_ms, held_input.nearestMemoryRetry(self) };
    for (clocks) |clock| if (clock) |deadline| {
        nearest = @min(nearest orelse deadline, deadline);
    };
    for (self.pending_listeners.items) |row| {
        const deadline = row.deadline_ms orelse continue;
        nearest = @min(nearest orelse deadline, deadline);
    }
    return nearest;
}
