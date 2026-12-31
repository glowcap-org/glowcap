//! Input a wire holds that no readiness source reports: parked bytes, a read
//! left in the resident, and a tail the core can resume. This file owns which
//! wires the sweep visits (`HostRuntime.held_wires`), the attend and
//! replay that deliver parked input, the sweep that moves it, the retry of
//! input that memory held back, and the park bound that polls while the sweep
//! has work.

const std = @import("std");
const builtin = @import("builtin");

const engine = @import("engine");
const net = @import("net");
const driver_core = @import("driver_core");

const host_runtime = @import("../host_runtime.zig");

const HostRuntime = host_runtime.HostRuntime;
const Internal = host_runtime.Internal;
const actions = @import("actions.zig");
const carrier = @import("carrier.zig");
const Error = driver_core.Error;
const Wire = HostRuntime.Wire;

/// Stop dispatching `session`'s inbound until `attendSession`: the event
/// queue is about to surface it, and the embedder has not run its
/// post-open setup (publish, spawn). The resident parks what arrives in the
/// wire's bounded buffer until then.
pub fn markSessionUnattended(self: *HostRuntime, session: *driver_core.HostSession) void {
    const wire = self.wires.get(session.peer_handle) orelse return;
    if (wire.closed or !wire.attended) return;
    wire.attended = false;
}

/// The embedder announced it is serving `session`: deliver inbound from
/// here on. Bytes that arrived first replay in order: the link's parked
/// input feeds now while the session admits it, and a paused handshake tail
/// resumes through the next step's sweep. A session whose outbound stays at
/// its waterline keeps its parked input, and the sweep replays it once the
/// outbound drains.
/// Idempotent on a session already delivering. A foreign or unknown
/// handle refuses, exactly as release does, because silently ignoring
/// one leaves the real session's inbound held with nothing to say why.
pub fn attendSession(self: *HostRuntime, session: *driver_core.HostSession) !void {
    if (session.host != self.core) return Error.SessionNotOwned;
    const wire = self.wires.get(session.peer_handle) orelse return Error.SessionNotOwned;
    if (wire.session != session) return Error.SessionNotOwned;
    if (wire.closed or wire.attended) return;
    wire.attended = true;
    try replayParked(self, wire);
    listHeldInput(self, wire);
    // A parked embedder must re-poll: the resumable tail is progress its
    // current wait set cannot see.
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| stepped.ready_set.postWake() catch |err| self.noteTerminalFailure(err),
    }
}

/// Feed the wire's parked input to the core, in order, while its session is
/// not pressured. Input the core took leaves the buffer, and the rest stays
/// parked for the sweep. A byte stream feeds as one buffer, and the core
/// keeps a suffix it paused on in its own tail. A message-framed wire feeds
/// one packet at a time and stops at the first pressured one. What the core
/// refuses for memory stays parked for the retry (`holdForMemory`). Any other
/// refusal closes the wire.
fn replayParked(self: *HostRuntime, wire: *Wire) !void {
    const rl = &wire.link;
    if (rl.parked.items.len == 0) return;
    switch (wire.session.wire.framing) {
        .byte_stream => {
            if (heldForPressure(self, wire) or wire.closed) return;
            self.core.feedBytes(wire.session, rl.parked.items) catch |err| switch (err) {
                error.OutboundBackpressure => return,
                else => {
                    if (holdForMemory(self, wire, err)) return;
                    return closeWireForRefusedFeed(self, wire, err);
                },
            };
            wire.dropParked(self.allocator, rl.parked.items.len);
        },
        .message => {
            var packets = rl.parkedPackets();
            var consumed: usize = 0;
            defer wire.dropParked(self.allocator, consumed);
            while (!heldForPressure(self, wire) and !wire.closed) {
                const packet = packets.next() orelse break;
                self.core.feedTransportPacket(wire.session, packet) catch |err| switch (err) {
                    // The refused packet stays parked.
                    error.OutboundBackpressure => return,
                    else => {
                        if (holdForMemory(self, wire, err)) return;
                        return closeWireForRefusedFeed(self, wire, err);
                    },
                };
                consumed = rl.parked.items.len - packets.rest.len;
            }
        },
    }
}

/// Whether `wire` keeps the input `err` refused and moves it again one retry
/// interval from now (`Wire.memory_retry_due_ms`). It does when memory ran
/// short and the session can still serve input, because the core then took
/// nothing. The caller leaves that input where the sweep finds it: parked, in
/// the resident, or in the core's own tail. Each wire keeps its own deadline,
/// so other work that waits for memory never postpones its input. A shortage
/// that lasts holds the input until the Host ends a session to give memory
/// back (`Host.progressMemory`) or this session closes. After the resident's
/// closed edge the hold ends with the wait every ended stream has
/// (`carrier.armEndOfStreamDeadline`), so a partner that has gone does not
/// keep its session's memory while the shortage lasts.
pub fn holdForMemory(self: *HostRuntime, wire: *Wire, err: anyerror) bool {
    if (err != error.OutOfMemory or wire.closed or !wire.session.canServeInput()) return false;
    if (wire.link.resident_closed) carrier.armEndOfStreamDeadline(self, wire);
    wire.memory_retry_due_ms = self.nowMs() +| host_runtime.memory_retry_ms;
    return true;
}

/// Whether `wire` waits for a memory retry that is not due.
pub fn waitsForMemory(self: *const HostRuntime, wire: *const Wire) bool {
    const due = wire.memory_retry_due_ms orelse return false;
    return self.nowMs() < due;
}

/// The nearest retry a held wire waits for, which bounds the runtime's wait.
pub fn nearestMemoryRetry(self: *const HostRuntime) ?i64 {
    var nearest: ?i64 = null;
    var next = self.held_wires.first;
    while (next) |wire| : (next = wire.held_next) {
        const due = wire.memory_retry_due_ms orelse continue;
        nearest = @min(nearest orelse due, due);
    }
    return nearest;
}

/// Whether `wire`'s input waits for its session's outbound pressure, once
/// the window has been offered the queue. The offer is skipped while a
/// write is pending, because the window refused it and its writable event
/// drains the queue. After the resident's closed edge no event comes, so the
/// queue is offered once more, and a session still pressured closes the wire
/// with `error.ConnectionLost`. A failed offer ends the wire's writes
/// (`carrier.closeWireForFailedWrite`). Closing the wire answers false, so the caller finds `wire.closed`
/// set and holds nothing. The listing decision that follows a wait latches
/// the session's relief (`placeHeld`).
pub fn heldForPressure(self: *HostRuntime, wire: *Wire) bool {
    if (!wire.session.outboundPressured()) return false;
    if (wire.link.pending == null or wire.link.resident_closed or wire.link.write_failed) {
        Internal.writeOutbound(self, wire) catch |err| {
            carrier.closeWireForFailedWrite(self, wire, err);
            if (wire.closed) return false;
        };
        if (!wire.session.outboundPressured()) return false;
    }
    if (wire.link.resident_closed) {
        carrier.closeWireForFailedRead(self, wire, error.ConnectionLost);
        return false;
    }
    return true;
}

/// Close `wire` for a feed the core refused, after draining the actions the
/// partial feed committed and offering the wire the output they queued. A
/// host retry deadline that is not due retains the drain, and the offer still
/// runs, because the output is already on the wire's session. The drain's own
/// failure is the caller's and closes the wire with the feed's cause,
/// unoffered. A failed offer closes the wire with its own failure, and the
/// send stays best effort. A refusal for memory that leaves the session
/// serving never comes here (`holdForMemory`).
///
/// A session that no longer serves input answers for its own end, a failure
/// it names or none, and every close of the wire reports that
/// (`carrier.closeWireAs`), the one the drain runs included. Any other refusal
/// belongs to no one but this wire, and is its cause.
pub fn closeWireForRefusedFeed(self: *HostRuntime, wire: *Wire, err: anyerror) !void {
    const cause: ?anyerror = if (wire.session.canServeInput()) net.classifyApplyError(err) else null;
    _ = Internal.attempt(self, .operational, .turn) catch |drain_err| {
        Internal.closeWire(self, wire, cause);
        return drain_err;
    };
    if (!wire.closed) Internal.writeOutbound(self, wire) catch |write_err| {
        Internal.closeWire(self, wire, write_err);
        return;
    };
    Internal.closeWire(self, wire, cause);
}

/// Move the input the runtime and the core hold, wire by wire, and report
/// whether any wire acted, which is progress no source reports.
/// The core stops consuming at the frame that opens a session, so frames
/// that coalesced behind the handshake hello wait in its tail, and no poll
/// will report them, because they already left the kernel. A wire's input
/// moves oldest first. Parked bytes replay first, then the events the core
/// accepted and the bytes it holds resume (`HostSession.resumeFeed`), and
/// then the read a hold left in the resident finishes.
/// A wire whose session is at its outbound waterline moves nothing
/// (`heldForPressure`).
/// Input refused for memory stays held, and the visit after its retry is due
/// moves it (`holdForMemory`). Any other refusal closes that wire like any
/// dispatch refusal. The drain that follows a refused replay or resume is
/// host-wide work, so its failure (`closeWireForRefusedFeed`) ends the sweep.
/// The two `feedReadable` calls pass no owner and never fail, because that
/// function turns every failure into `.closed`.
/// The sweep walks only the listed wires (`HostRuntime.held_wires`), and
/// each visited wire's place is decided again (`placeHeld`): a wire that is
/// not movable leaves the list until an event lists it again. A latch that
/// cannot reserve its seat keeps the wire listed for the memory retry. A sweep that
/// ends early leaves the wires behind it listed for the next.
///
/// A wire that leaves `wires` during a visit leaves the list in `dropWire`,
/// and the walk (`HeldWires.walk`) goes on past it. A visit reads its own
/// wire after each drain, so that wire must outlive its visit. It does: a
/// visit acts only on a wire whose open has committed (`sweepHolds`), and
/// the drains a visit runs retire only sessions a pending open owns.
///
/// The pause at the open exists so the embedder can finish post-open setup
/// (publish, spawn) before the partner's coalesced first frames dispatch, so
/// a session whose open has not yet committed keeps waiting: `skip`, the
/// session a handshake pump is itself opening, and any session a pending
/// open still owns, such as a listener arrival its accept observer has not
/// yet taken. Resuming either would answer a pipelined fetch before the
/// object it names exists. A handshake frame that memory held back moves all
/// the same, because its session is not open (`heldByOpen`). An unattended wire
/// dispatches nothing, so the sweep only finishes a read it owes (`endOwed`)
/// or one that memory held back.
pub fn resumeFeedTails(self: *HostRuntime, skip: ?*driver_core.HostSession) !bool {
    if (self.held_wires.first == null) return false;
    const final = finalOfferDue(self);
    const moved = try self.held_wires.walk(Sweep{ .runtime = self, .skip = skip, .final = final });
    if (final and self.terminal_failure == null) _ = self.core.progressMemory(self.nowMs());
    return moved;
}

// A queued write can make the retained input fit. Give relief the
// same priority as the core's final offer, then sweep before selection.
fn finalOfferDue(self: *HostRuntime) bool {
    if (self.core.memory == null) return false;
    const now = self.nowMs();
    if (self.core.memory_retry_due_ms) |due| if (now < due) return false;
    return self.core.memoryDecisionDue(now) and !self.core.preferMemoryRelief();
}

const Sweep = struct {
    runtime: *HostRuntime,
    skip: ?*driver_core.HostSession,
    final: bool,

    pub fn visit(sweep: Sweep, wire: *Wire) !bool {
        if (waitsForMemory(sweep.runtime, wire) and !(sweep.final and wire.session.room.wait.inputDue())) return false;
        return visitHeld(sweep.runtime, wire, sweep.skip);
    }

    pub fn keeps(sweep: Sweep, wire: *Wire) !bool {
        return placeHeld(sweep.runtime, wire) catch |err| {
            if (holdForMemory(sweep.runtime, wire, err)) return true;
            try closeWireForRefusedFeed(sweep.runtime, wire, err);
            return false;
        };
    }
};

/// One listed wire's turn in the sweep (`resumeFeedTails`): move its held
/// input oldest first, and report whether it acted. A visit that finds and
/// leaves the wire waiting for the memory retry did nothing. A visit that
/// drained may have freed its wire, which is then no longer `visiting`.
fn visitHeld(self: *HostRuntime, wire: *Wire, skip: ?*driver_core.HostSession) !bool {
    if (heldByOpen(wire, wire.session == skip) or !sweepHolds(self, wire)) return false;
    const waited = awaitsMemoryRetry(self, wire);
    wire.memory_retry_due_ms = null;
    if (!try moveHeld(self, wire)) return false;
    if (self.held_wires.visiting != wire or wire.closed) return true;
    if (wire.memory_retry_due_ms != null) return false;
    return !waited or !awaitsMemoryRetry(self, wire);
}

fn moveHeld(self: *HostRuntime, wire: *Wire) !bool {
    if (!wire.attended) {
        _ = try Internal.feedReadable(self, wire, null);
        return true;
    }
    if (heldForPressure(self, wire) or wire.closed) return false;
    try replayParked(self, wire);
    if (wire.closed or wire.link.parked.items.len != 0) return true;
    wire.session.resumeFeed() catch |err| switch (err) {
        // The documented retry: the input stays held.
        error.OutboundBackpressure => {},
        else => {
            if (!holdForMemory(self, wire, err)) try closeWireForRefusedFeed(self, wire, err);
            return true;
        },
    };
    if (wire.link.read_deferred) _ = try Internal.feedReadable(self, wire, null);
    return true;
}

/// Place `wire` after an event that can leave it holding input (`placeHeld`).
/// Each such event calls this before control returns to a pump.
/// A read that leaves input held places it (`readAndFeed`).
/// The resident's closed edge arrives with a read and is placed there.
/// The attend places it.
/// A write places it, and a write runs for a writable event and for every
/// `.flush`, including the one a relieved pressure latch queues.
/// The commit of the wire's open places it (`listOpened`).
/// A latch that cannot reserve its seat lists the wire, because this has no
/// result channel, and the sweep's `keeps` meets the failure and paces its
/// retry.
pub fn listHeldInput(self: *HostRuntime, wire: *Wire) void {
    // tolerant: the sweep's decision meets the latch's failure and retries it.
    if (placeHeld(self, wire) catch true) self.held_wires.add(wire);
}

/// List the wire of a session whose pending open just committed, so the
/// input the open held (`openPending`) moves. The open's observer may have
/// released the session, so its wire is found by `peer_handle`.
pub fn listOpened(self: *HostRuntime, peer_handle: engine.PeerHandle) void {
    const wire = self.wires.get(peer_handle) orelse return;
    listHeldInput(self, wire);
}

/// Whether `wire` belongs on the held list, keeping the list's invariant: a
/// wire the sweep holds work for (`sweepHolds`) is listed, or its session's
/// Peer is latched for relief. A wire the sweep holds nothing for does not
/// belong. A wire whose input can move now (`listable`) belongs. Any other
/// wire holds input only its session's outbound pressure keeps, so this
/// latches the session (`HostSession.refusePressured`), whose relief places
/// the wire again. Fails with `OutOfMemory`, having latched nothing, when the
/// Node cannot reserve the relief's seat. This is the only place the runtime
/// asks for the latch. A latch set anywhere else (core admission, `resumeFeed`,
/// the stream feed's retry) reaches this body through its relief, whose flush
/// writes and then places the wire.
/// Every read and write asks, so the body is inlined to spare those paths a
/// call returning an error union.
inline fn placeHeld(self: *HostRuntime, wire: *Wire) error{OutOfMemory}!bool {
    if (!sweepHolds(self, wire)) return false;
    if (movable(wire)) return true;
    switch (wire.session.refusePressured()) {
        error.OutboundBackpressure => return false,
        error.OutOfMemory => |err| return err,
    }
}

/// Whether the next sweep can act on `wire` now: the sweep holds work for it
/// (`sweepHolds`), and its input can move (`movable`).
pub fn listable(self: *const HostRuntime, wire: *const Wire) bool {
    return sweepHolds(self, wire) and movable(wire);
}

/// Whether `wire`'s held input can move now. An attended wire's session is
/// not pressured, because a pressured session moves nothing. After the
/// resident's closed edge a pressured wire can still move, because the sweep
/// closes it.
fn movable(wire: *const Wire) bool {
    return !wire.attended or wire.link.resident_closed or !wire.session.outboundPressured();
}

/// Whether only the memory retry can move `wire`: a read is all it still
/// holds, and its session either has no frame to offer the window and work
/// the Host's drain must run first (`HostSession.owesDrive`), with that drain
/// waiting for the retry, or has a frame the Host had no memory to give its
/// wire form, which the Host hands back once there is room. This is the wait of a stream's end that met a memory
/// shortage (`pump.finishAtEndOfStream`). The park ends at the retry's
/// deadline or the wire's own close deadline, whichever comes first
/// (`step.pendingDeadline`).
fn awaitsMemoryRetry(self: *const HostRuntime, wire: *const Wire) bool {
    if (!wire.link.read_deferred or wire.link.parked.items.len != 0 or wire.session.owesInput()) return false;
    if (wire.session.room.held()) return true;
    return self.core.memory_retry_due_ms != null and !wire.session.served.hasOutbound() and wire.session.owesDrive();
}

/// Whether an unattended wire still owes the read of its stream's end: a read
/// was left for the sweep and the resident reported the partner's departure,
/// both while the wire was attended.
fn endOwed(wire: *const Wire) bool {
    return wire.link.resident_closed and wire.link.read_deferred;
}

/// Whether an open still holds `wire`'s input back. `opening` says its session
/// belongs to an open that has not committed. A session that is not open yet
/// has nothing to serve, so the handshake frame memory held back may move.
fn heldByOpen(wire: *const Wire, opening: bool) bool {
    return opening and (wire.memory_retry_due_ms == null or wire.session.sessionOpen());
}

/// Whether `wire` holds input no readiness source will report: bytes the
/// runtime kept (parked input or a deferred read) or input the core can
/// resume. The wire's own fields and its session's answer.
pub fn holdsInput(wire: *const Wire) bool {
    return wire.link.read_deferred or wire.link.parked.items.len != 0 or
        wire.session.inboundResumable();
}

/// Whether the sweep has work on `wire`, the one answer the sweep and the
/// park bound share. The wire is live and its open has committed. An attended
/// wire has work while it holds input (`holdsInput`). An unattended wire
/// dispatches nothing, so its only work is the read's end it owes
/// (`endOwed`) or a read memory held back, which the sweep reads and parks
/// without feeding the core.
fn sweepHolds(self: *const HostRuntime, wire: *const Wire) bool {
    const holds = if (wire.attended) holdsInput(wire) else endOwed(wire) or
        wire.link.read_deferred and wire.memory_retry_due_ms != null;
    return holds and !wire.closed and !heldByOpen(wire, openPending(self, wire.session));
}

/// Whether the next sweep would act on some wire other than `skip`'s: input
/// the runtime or the core holds that no readiness source will report. A
/// wait that parks with such work left strands it, so `stepSession`,
/// `stepAnyOwned` and `pumpUntilProbe` read this after the drain and poll
/// instead. `awaitResidentConnect` waits on one connect and does not. The
/// list holds only wires the sweep can move (`listable`), so this reads the
/// list alone. A wire that became stuck after its listing costs one poll,
/// and its visit unlists it. A wire that waits for the memory retry stays
/// listed and does not count, because a deadline ends that park
/// (`nearestMemoryRetry`, or the core's own).
pub fn sweepWorkRemains(self: *const HostRuntime, skip: ?*const driver_core.HostSession) bool {
    var next = self.held_wires.first;
    while (next) |wire| : (next = wire.held_next) {
        if (!heldByOpen(wire, wire.session == skip) and !waitsForMemory(self, wire) and !awaitsMemoryRetry(self, wire)) return true;
    }
    return false;
}

/// The longest a wait may park: zero while the sweep has work for a wire
/// other than `skip`'s or a stepped drain yielded core work, because no
/// source reports either, else `timeout_ms`.
/// A zero timeout is already a poll. Debug builds walk every wire to check
/// that each wire the sweep can move is listed (`expectHeldListed`).
pub fn parkBoundMs(self: *const HostRuntime, timeout_ms: i32, skip: ?*const driver_core.HostSession) i32 {
    if (timeout_ms == 0) return 0;
    if (comptime builtin.optimize == .debug) expectHeldListed(self);
    return if (sweepWorkRemains(self, skip) or actions.yieldedWorkRemains(self)) 0 else timeout_ms;
}

/// The list's invariant (`placeHeld`), checked in Debug builds only: a wire
/// left off the list holds no input the sweep can move now, and a wire the
/// sweep holds work for is listed or its session's Peer is latched. A missed
/// event that places a wire trips this in any test that reaches it.
fn expectHeldListed(self: *const HostRuntime) void {
    var it = self.wires.valueIterator();
    while (it.next()) |wire| {
        if (self.held_wires.contains(wire.*)) continue;
        std.debug.assert(!listable(self, wire.*));
        std.debug.assert(!sweepHolds(self, wire.*) or wire.*.session.served.port.peer.relief_latched);
    }
}

/// Bounded by `Options.max_pending_opens`, and reached only for a wire that
/// holds work the sweep could otherwise move: at a listing or a visit.
fn openPending(self: *const HostRuntime, session: *const driver_core.HostSession) bool {
    for (self.pending_opens.items) |row| if (row.stage.session() == session) return true;
    return false;
}
