//! Host-wide pump, fair readiness wait, and byte feeding.
//!
//! Every blocking and step-driven face shares this one read-feed-react cycle.
//! A sibling's protocol failure closes only that sibling, while the caller's
//! own failure propagates. A wire that cannot take its input for lack of
//! memory closes with that cause and ends nothing else. The wait rotates
//! which resident it reports first, and each resident drains its ready
//! records in bounded batches.

const std = @import("std");

const engine = @import("engine");
const net = @import("net");
const driver_core = @import("driver_core");

const carrier = @import("carrier.zig");
const descriptor_wait = @import("descriptor_wait.zig");
const held_input = @import("held_input.zig");
const lifecycle = @import("lifecycle.zig");
const resident_pump = @import("resident_pump.zig");
const host_runtime = @import("../host_runtime.zig");
const step = @import("step.zig");
const settle_mailbox = @import("../settle_mailbox.zig");

const HostRuntime = host_runtime.HostRuntime;
const Internal = host_runtime.Internal;
const Budget = driver_core.Budget;
const Error = driver_core.Error;
const ExternalEffectMode = lifecycle.ExternalEffectMode;
const Wire = HostRuntime.Wire;

/// Pump until `session`'s keyed handshake opens, under `budget`.
pub fn pumpHandshake(self: *HostRuntime, session: *driver_core.HostSession, budget: Budget) !void {
    const handle = session.peer_handle;
    if (!self.sessionEventIsLive(handle, session)) return Error.SessionNotOwned;
    var probe = SessionOpenProbe{ .runtime = self, .handle = handle };
    pumpUntilProbe(self, &probe, self.budgetDeadline(budget)) catch |err| switch (err) {
        Error.WaitTimedOut => return Error.HandshakeTimedOut,
        else => |e| return e,
    };
}

const SessionOpenProbe = struct {
    runtime: *HostRuntime,
    handle: engine.PeerHandle,

    fn done(self: *SessionOpenProbe) bool {
        const session = self.resumeSkip() orelse return false;
        return session.sessionOpen();
    }

    fn resumeSkip(self: *SessionOpenProbe) ?*driver_core.HostSession {
        const wire = self.runtime.wires.get(self.handle) orelse return null;
        return wire.session;
    }

    fn peer(self: *SessionOpenProbe) ?engine.PeerHandle {
        return self.handle;
    }
};

/// The blocking pump: drain actions, check `probe.done()`, wait for any
/// live wire's readable progress until `deadline_ms` (null waits without
/// bound), read and feed, repeat. `Error.WaitTimedOut` on deadline.
/// `Error.ConnectionClosed` when the probe's own session closes first.
pub fn pumpUntilProbe(self: *HostRuntime, probe: anytype, deadline_ms: ?i64) !void {
    const moving: ?*step.VowProbe = if (@TypeOf(probe) == *step.VowProbe) probe else null;
    self.readTurnClock();
    defer self.turn_ms = null;
    while (true) {
        try step.progressDueCloses(self);
        if (self.terminal_failure) |failure| return failure.chain.cause;
        // Apply posted settles before feeding more input. The wake fd
        // rides the poll set too, but a poll
        // reports the first ready row and a busy wire always precedes
        // it, so relying on that alone would starve the mailbox exactly
        // under the sustained traffic it exists for. This is one
        // uncontended lock and a count check, next to nothing beside the
        // poll below.
        try applySettleMailbox(self);
        _ = try held_input.resumeFeedTails(self, probe.resumeSkip());
        try step.progressProbeWork(self, .turn);
        if (moving) |vow| try vow.attend();
        if (self.terminal_failure) |failure| return failure.chain.cause;
        if (probe.done()) return;
        if (wireClosed(self, probe)) return Error.ConnectionClosed;
        if (deadline_ms) |deadline| if (self.nowMs() >= deadline) return Error.WaitTimedOut;
        // Later wake posts must reach the wait, including one posted while
        // residents prepare their descriptors.
        try drainReadyWake(self);
        try step.progressProbeWork(self, .park);
        if (moving) |vow| try vow.attend();
        if (self.terminal_failure) |failure| return failure.chain.cause;
        if (probe.done()) return;
        if (wireClosed(self, probe)) return Error.ConnectionClosed;
        if (deadline_ms) |deadline| if (self.nowMs() >= deadline) return Error.WaitTimedOut;
        const limit: descriptor_wait.Wait = if (held_input.parkBoundMs(self, -1, probe.resumeSkip()) == 0)
            .poll
        else if (deadline_ms) |deadline| .{ .deadline = deadline } else .forever;

        const woke = try waitPreparedSource(self, limit, false);
        self.readTurnClock();
        const index = woke orelse continue;
        const owner: ?ReadOwner = if (moving) |vow|
            .{ .vow = vow }
        else if (probe.peer()) |handle| .{ .fixed = handle } else null;
        _ = try resident_pump.serviceResident(self, index, owner);
        // A service is a turn of its own, so the next remaining-budget read
        // at the loop top counts the time it took.
        self.readTurnClock();
    }
}

/// A resident batch can move a deferred vow between sessions. Resolve its
/// owner at the failed read, before closing the wire can settle the vow.
pub const ReadOwner = union(enum) {
    fixed: engine.PeerHandle,
    vow: *step.VowProbe,

    fn peer(self: ReadOwner) ?engine.PeerHandle {
        return switch (self) {
            .fixed => |handle| handle,
            .vow => |probe| probe.peer(),
        };
    }
};

const FeedOutcome = union(enum) { fed: usize, closed };

/// One readable wire's read-feed-react cycle, the one reaction every pump
/// spelling shares so their closure semantics cannot diverge. EOF and
/// transport faults close the wire here (vows break, the release stays
/// with the owner). A fault under a requested close is the session's error
/// only when it costs output (`carrier.closeWireForFailedRead`). A dispatch
/// refusal already closed the offending wire inside the read-and-feed arm. It
/// propagates only when the misbehaving session is `own`, because a sibling's protocol violation is that session's
/// closure, not a reason to abort an innocent caller's wait. A null `own`
/// (a pre-wire resident dial wait) treats every wire as a sibling. A chunk
/// refused for memory is no failure: the wire keeps it for the retry
/// (`held_input.holdForMemory`), and a caller's own deadline bounds how long it
/// waits for memory. Every failure leaves the wire closed,
/// because a read that failed after consuming its bytes must not feed the
/// next.
pub fn feedReadable(self: *HostRuntime, wire: *Wire, own: ?ReadOwner) !FeedOutcome {
    const fed = resident_pump.readAndFeed(self, wire) catch |err| switch (err) {
        error.ConnectionLost, error.TruncatedFrame => |e| {
            carrier.closeWireForFailedRead(self, wire, e);
            return .closed;
        },
        error.EndOfStream => return finishAtEndOfStream(self, wire),
        else => |e| {
            const for_own = if (own) |owner| wire.session.peer_handle == owner.peer() else false;
            Internal.closeWire(self, wire, e);
            if (for_own) return e;
            return .closed;
        },
    };
    return .{ .fed = fed };
}

/// Finish `wire` at the clean end of its partner's stream. The partner ended
/// only its own direction, so what this side queued is offered to the window
/// first. While the window takes all of it and the Host still has work to run
/// for the session (`HostSession.owesDrive`), the end waits as a deferred read:
/// the step's drain runs that work, and the sweep returns here to offer what it
/// queued. The offer never waits for a full window to open. The wait ends at
/// `transport_close_ms`, armed once, and the wire then closes with
/// `error.CloseTimedOut` (`carrier.expireOpenWire`).
///
/// A failed offer closes the wire with its own failure. Output that is left,
/// a frame part written or anything the session still owes, can reach no one
/// after the close. Unless the application cancelled the session, the close is
/// then `error.QueuedOutputDiscarded` (`HostSession.transportVerdict`) instead of
/// clean.
///
/// A session still in its handshake has no such output, and no hello can open
/// it once the partner's direction ended. Its wire closes clean with nothing
/// offered, and the open it belongs to reports the closed connection. A
/// session that already ended reports its own end, and its last frames still
/// get the offer.
fn finishAtEndOfStream(self: *HostRuntime, wire: *Wire) FeedOutcome {
    const session = wire.session;
    if (!session.sessionOpen() and !session.sessionClosed()) {
        Internal.closeWire(self, wire, null);
        return .closed;
    }
    Internal.writeOutbound(self, wire) catch |err| {
        Internal.closeWire(self, wire, err);
        return .closed;
    };
    if (wire.closed) return .closed;
    const open = session.sessionOpen();
    // The sweep returns to a deferred read of an unattended wire only after
    // the resident's closed edge.
    const revisited = wire.attended or wire.link.resident_closed;
    // A frame the Host had no memory to give its wire form is still owed,
    // and waits for room within the time the close has.
    if (revisited and wire.link.pending == null and (open and session.owesDrive() or session.room.awaits_room)) {
        carrier.armEndOfStreamDeadline(self, wire);
        wire.link.read_deferred = true;
        Internal.listHeldInput(self, wire);
        return .{ .fed = 0 };
    }
    Internal.closeWire(self, wire, null);
    return .closed;
}

fn wireClosed(self: *HostRuntime, probe: anytype) bool {
    const peer = probe.peer() orelse return false;
    const wire = self.wires.get(peer) orelse return true;
    return wire.closed;
}

/// The off-turn settle mailbox (ADR-0014 stage 4), minted on the owning
/// thread the first time it is asked for. Hand the returned pointer (and
/// resolver ids) to worker threads. Their `post` calls wake this host's
/// readiness wait and the settles apply here, on the owning thread. The
/// mailbox lives until the host's own teardown.
pub fn settleMailbox(self: *HostRuntime) !*settle_mailbox.SettleMailbox {
    self.enterDriver();
    defer self.leaveDriver();
    if (self.mailbox) |mb| return mb;
    const mb = try settle_mailbox.SettleMailbox.init(self.allocator, settle_mailbox.default_slots);
    errdefer mb.deinit();
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| try stepped.ready_set.add(mb.wakeFd()),
    }
    self.mailbox = mb;
    return mb;
}

/// Apply whatever a worker thread posted, on this owning thread. Cheap
/// and unconditional: the mailbox is empty in the ordinary case, and the
/// check is one lock acquisition.
pub fn applySettleMailbox(self: *HostRuntime) !void {
    try applySettleMailboxWith(self, .operational);
}

/// Operational, a settle refused for lack of memory stays at the mailbox head
/// as memory debt: the step's wait wakes at the retry deadline and the loop
/// top applies it again. While any memory debt's deadline is pending this
/// applies no row, so no resolver verb allocates before the retry the core
/// itself waits for. Cleanup-only consumes it with the other refusals,
/// because a terminal runtime arms no
/// deadline (`noteMemoryDebt`) and its park (`step.waitForTerminalSignal`)
/// would never wake for the row while a finishing session waits on that
/// resolver. Any other failure is terminal.
pub fn applySettleMailboxWith(self: *HostRuntime, effect_mode: ExternalEffectMode) !void {
    const mb = self.mailbox orelse return;
    const pressure: settle_mailbox.Pressure = switch (effect_mode) {
        .operational => .retain,
        .cleanup_only => .consume,
    };
    var first_failure: ?anyerror = null;
    var retained = false;
    mb.drainWake() catch |err| {
        first_failure = err;
    };
    const gated = effect_mode == .operational and self.terminal_failure == null;
    const waiting = if (self.core.memory_retry_due_ms) |deadline| gated and self.nowMs() < deadline else false;
    if (!waiting) mb.apply(self.io, self.core, pressure) catch |err| {
        if (err == error.OutOfMemory and pressure == .retain) {
            retained = true;
        } else if (first_failure == null) first_failure = err;
    };
    _ = Internal.attempt(self, effect_mode, .turn) catch |err| {
        if (first_failure == null) first_failure = err;
    };
    // After `attempt`, which clears the deadline on a complete drain.
    if (retained) Internal.noteMemoryDebt(self);
    if (first_failure) |err| {
        if (err == error.Canceled) return err;
        self.noteTerminalFailure(err);
        return err;
    }
}

/// Wait for the first resident with a record, and return its index. Null on
/// timeout, and on the mailbox or readiness wake (applying is the loop top's
/// job, which runs whether or not the wait happened to select that row). A
/// resident holding records no descriptor reports is returned before any
/// wait, and a resident with timed work bounds the wait and is serviced when
/// the wait ends on its bound.
///
/// When every resident parks, the first one is the park: it watches the
/// mailbox, the stepped ready set's wake, and its siblings' readiness
/// descriptors, and the wait runs inside its kernel queue, so the work the
/// kernel owes this thread for a completion runs inside the one wake.
/// Otherwise the wait polls every readiness descriptor, and so does a wait whose
/// parker could not install a watch or answers `.unavailable`: one blocking
/// wait per call, at the wait left and the timed owner already chosen.
pub fn waitAnySource(self: *HostRuntime, timeout_ms: i32, empty_ok: bool) !?usize {
    const now_ms = if (timeout_ms > 0) net.clock.nowMs(self.io) else 0;
    return waitForSource(self, descriptor_wait.Wait.forDuration(now_ms, timeout_ms), empty_ok);
}

pub fn waitForSource(self: *HostRuntime, limit: descriptor_wait.Wait, empty_ok: bool) !?usize {
    const carrier_deadline_elapsed = Internal.progressCarrierCloseDeadlines(self);
    if (self.terminal_failure) |failure| return failure.chain.cause;
    try drainReadyWake(self);
    try flushBeforePark(self);
    // A close deadline can unblock a standby after the caller's open sweep.
    return waitPreparedSource(self, if (carrier_deadline_elapsed) .poll else limit, empty_ok);
}

fn drainReadyWake(self: *HostRuntime) !void {
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| stepped.ready_set.drainWake() catch |err| {
            self.noteTerminalFailure(err);
            return err;
        },
    }
}

fn flushBeforePark(self: *HostRuntime) !void {
    // The park is where no message of ours will come along for a held
    // answer release to ride: encode them now, and write them with the
    // drain, so the submit below carries them.
    _ = try Internal.attempt(self, .operational, .park);
}

fn waitPreparedSource(self: *HostRuntime, requested: descriptor_wait.Wait, empty_ok: bool) !?usize {
    // A blocking verb with no source left has nothing that can ever wake
    // it; `stepAny` passes `empty_ok` because a step-driven host with no
    // session yet is parked on its own budget, not stranded.
    if (self.residents.items.len == 0 and !empty_ok)
        return Error.ConnectionClosed;
    const residents = self.residents.items.len;
    const start = if (residents > 0) self.wait_cursor % residents else 0;
    self.wait_cursor +%= 1;
    // The watches are optional: a parker that cannot install one declines
    // the park for this call, and the wait below polls every descriptor.
    var parking = Internal.parkingResident(self);
    if (parking) watchWakeSources(self) catch |err| switch (err) {
        error.OutOfMemory => parking = false,
    };
    Internal.flushResidents(self, .park);
    const ready = Internal.readyResident(self, start);
    if (ready == start) return start;
    // Give the resident at the head of the rotation its timer turn before
    // a sibling's held record or readable descriptor can win every wait.
    if (ready != null or requested == .poll) {
        if (residents != 0 and self.residents.items[start].resident.waitBoundMs(-1) == 0) return start;
        if (ready) |index| return index;
    }
    var limit = requested;
    var timed_resident: ?usize = null;
    // The one reading the bounds, the park, and the descriptor wait measure
    // from, taken after the last flush. What runs between it and the wait
    // (deadline and `waitBoundMs` queries, row list, wake descriptor reads)
    // neither blocks nor calls embedder code, and a declined park retires it.
    // A poll takes it only to refresh a busy-polling turn, and every other
    // wait takes it, so a deadline always has it.
    var sampled_ms: ?i64 = null;
    if (limit == .poll and self.opts.busy_poll_ns != 0 and self.turn_ms != null) sampled_ms = sampleWaitTime(self);
    if (limit != .poll) {
        sampled_ms = sampleWaitTime(self);
        var bounded = step.boundWait(self, requested, sampled_ms.?, start);
        if (bounded.limit == .poll) return bounded.timed_resident;
        if (self.opts.busy_poll_ns != 0 and residents > 0) {
            if (Internal.spinForRecords(self, start, bounded.limit.remaining(sampled_ms))) |index| return index;
            _ = sampleWaitTime(self);
            Internal.flushResidents(self, .park);
            if (Internal.readyResident(self, start)) |index| return index;
            // The reaped completions and the submission can each arm or
            // clear a resident's timer or its retry.
            sampled_ms = sampleWaitTime(self);
            bounded = step.boundWait(self, requested, sampled_ms.?, start);
            if (bounded.limit == .poll) return bounded.timed_resident;
        }
        limit = bounded.limit;
        timed_resident = bounded.timed_resident;
    }
    if (parking) park: {
        const timeout_ms = limit.remaining(sampled_ms);
        if (limit == .deadline and timeout_ms == 0) break :park;
        const ended = self.residents.items[0].resident.park(timeout_ms);
        if (ended == .unavailable) {
            // A declined park may have spent time, so the descriptor wait
            // below takes its own reading.
            sampled_ms = null;
            break :park;
        }
        // A sibling's readiness ended the park through the watch on its
        // descriptor: it reaps now, as the descriptor poll would have
        // selected it.
        for (self.residents.items[1..]) |registered| registered.resident.reap();
        if (Internal.readyResident(self, start)) |index| return index;
        return if (ended == .woke) null else timed_resident;
    }
    // A park at zero runs every resident's timers. Descriptors report none.
    if (limit == .poll) timed_resident = step.otherDueResident(self, start);
    self.extra_fd_scratch.clearRetainingCapacity();
    for (0..residents) |k| {
        self.extra_fd_scratch.appendAssumeCapacity(self.residents.items[(start + k) % residents].readiness_fd);
    }
    if (self.mailbox) |mb| self.extra_fd_scratch.appendAssumeCapacity(mb.wakeFd());
    // The readiness wake polls as its own row, so a cross-thread
    // `wakeReadiness` interrupts a blocking wait here, not only an
    // embedder parked outside on the set descriptor.
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| self.extra_fd_scratch.appendAssumeCapacity(stepped.ready_set.wakeFd()),
    }
    return switch (try descriptor_wait.wait(self, .operational, limit, sampled_ms)) {
        .ready => |idx| if (idx < residents) (start + idx) % residents else null,
        // A rest that ran the whole bound reached the timed resident's
        // deadline, and one the refusal's due ended says nothing about it.
        .timeout => timed_resident,
        .paced => null,
    };
}

/// Wait preparation refreshes an open turn. A standalone wait does not
/// leave a clock sample behind for the caller's next operation.
fn sampleWaitTime(self: *HostRuntime) i64 {
    const now_ms = net.clock.nowMs(self.io);
    if (self.turn_ms != null) self.turn_ms = now_ms;
    return now_ms;
}

/// Whether the first resident is the park: every resident offers one, and
/// there is at least one.
pub fn parkingResident(self: *const HostRuntime) bool {
    if (self.residents.items.len == 0) return false;
    for (self.residents.items) |registered| if (!registered.resident.parks()) return false;
    return true;
}

/// Hand the parking resident every wake descriptor it does not watch yet:
/// its siblings' readiness descriptors, the mailbox, and the stepped ready
/// set's wake, in that order. A source minted after the last park is handed
/// over at the next one. Each mark (`HostRuntime.watched_siblings`,
/// `watched_mailbox`, `watched_ready_wake`) advances after its callback
/// returns, so a refusal ends the call and the next one offers that descriptor
/// again. The runtime allocates nothing here. A refusal only declines the park
/// for the call: the descriptors the parker already holds stay watched.
fn watchWakeSources(self: *HostRuntime) error{OutOfMemory}!void {
    const parker = self.residents.items[0].resident;
    const siblings = self.residents.items[1..];
    std.debug.assert(self.watched_siblings <= siblings.len);
    for (siblings[self.watched_siblings..]) |registered| {
        try parker.watch(registered.readiness_fd);
        self.watched_siblings += 1;
    }
    if (!self.watched_mailbox) if (self.mailbox) |mb| {
        try parker.watch(mb.wakeFd());
        self.watched_mailbox = true;
    };
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| if (!self.watched_ready_wake) {
            try parker.watch(stepped.ready_set.wakeFd());
            self.watched_ready_wake = true;
        },
    }
}
