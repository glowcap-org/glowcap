//! Multiplexed-resident ready-record service for HostRuntime.

const std = @import("std");

const foundation = @import("foundation");
const net = @import("net");
const ReadOwner = @import("pump.zig").ReadOwner;

const carrier = @import("carrier.zig");
const held_input = @import("held_input.zig");
const lifecycle = @import("lifecycle.zig");
const open_verdicts = @import("open_verdicts.zig");
const pending_state = @import("pending.zig");
const resident_state = @import("resident.zig");
const host_runtime = @import("../host_runtime.zig");
const OperationFailure = @import("../operation_failure.zig").OperationFailure;

const HostRuntime = host_runtime.HostRuntime;
const Internal = host_runtime.Internal;
const PendingOpen = pending_state.Open;
const ResidentRequestKey = resident_state.RequestKey;
const SessionAcceptObservation = lifecycle.SessionAcceptObservation;
const Wire = HostRuntime.Wire;

/// Ensure a provider cause is latched for a check a provider answers (a drain
/// or remote-key error): an adapted provider has already latched its exact
/// chain, which a second latch would only pad with a duplicate, and a Zig
/// resident latches nothing of its own. A violation only the runtime sees
/// latches through `failProviderContract` whatever is already held, so it
/// joins the chain as a consequence.
fn ensureProviderCause(self: *HostRuntime) void {
    if (self.terminal_failure == null) self.failProviderContract();
}

/// Drain and answer one resident's ready records: dial completions release their
/// awaiting dials, readable connections feed the core, writable ones resume
/// retained outbound, and closed ones close their wires. `own` carries the
/// calling wait's session so a sibling's dispatch refusal closes the sibling
/// instead of aborting the caller. A probe supplies its current peer when a
/// read refuses, since an earlier feed in this batch can move its vow.
pub fn serviceResident(self: *HostRuntime, resident_index: usize, own: ?ReadOwner) !usize {
    const resident = self.residents.items[resident_index].resident;
    var own_fed: usize = 0;
    const events = resident.drainReady(&self.event_scratch) catch |err| {
        // The provider's own violation: a count past the buffer, or a
        // provider that already failed and reports `ProviderContract` for
        // every later drain. No caller caused it, and no record of the drain
        // survives.
        ensureProviderCause(self);
        return err;
    };
    // `drainReady` already took every record from the resident, so one
    // event's refusal must not abandon the siblings drained behind it: each
    // is served, and the first refusal is reported afterward, as the
    // completion loop's `dispatchBatch` holds.
    const latched_before = self.terminal_failure != null;
    var first_err: ?anyerror = null;
    for (events) |event| {
        own_fed += handleResidentEvent(self, resident_index, event, own) catch |err| blk: {
            if (first_err == null) first_err = err;
            break :blk 0;
        };
    }
    if (first_err) |err| return err;
    // A refused arrival is local. A provider violation can latch terminal
    // failure inside the batch, which every caller must observe here.
    if (!latched_before) {
        if (self.terminal_failure) |failure| return failure.chain.cause;
    }
    return own_fed;
}

fn handleResidentEvent(
    self: *HostRuntime,
    resident_index: usize,
    event: net.multiplexed_resident.ReadyEvent,
    own: ?ReadOwner,
) !usize {
    const er = net.multiplexed_resident;
    if (event.events & er.ev_shutdown != 0) {
        @import("resident_shutdown.zig").claim(self, resident_index);
        return 0;
    }
    if (event.events & er.ev_listen != 0) {
        if (Internal.pendingResidentListener(self, resident_index, event.subject)) |row| {
            Internal.finishPendingListener(self, row);
        } else if (self.resident_listeners.get(.{
            .resident = resident_index,
            .route = event.subject,
        })) |listener| {
            if (self.active_listeners.get(listener.observation.tag)) |active| {
                if (active.closing) {
                    const outcome = Internal.closeActiveListener(self, listener.observation.tag, true);
                    std.debug.assert(outcome.found and !outcome.pending);
                    return 0;
                }
            }
        } else if (self.residents.items[resident_index].resident.acceptor()) |acceptor| {
            if (acceptor.cancelListen(event.subject)) |failure| Internal.noteTerminalFailureChain(self, failure);
        }
        return 0;
    }
    if (event.events & er.ev_accept != 0) {
        const listener = self.resident_listeners.get(.{
            .resident = resident_index,
            .route = event.subject,
        }) orelse return 0;
        const closing = if (self.active_listeners.get(listener.observation.tag)) |active| active.closing else false;
        var conn = switch (listener.listener.finishAcceptOutcome()) {
            .connection => |conn| conn orelse return 0,
            .arrival_failed => |failure| {
                Internal.reportArrivalFailure(self, listener.observation, .fromAcceptFailure(failure));
                return 0;
            },
            .failed => |failure| {
                if (closing)
                    self.noteTerminalOperationFailure(.fromAcceptFailure(failure))
                else
                    Internal.failActiveListener(self, listener.observation.tag, .fromAcceptFailure(failure));
                return 0;
            },
        };
        defer Internal.retireClaim(self, resident_index, &conn);
        if (closing) return 0;
        // A claim that borrows no connection breaks the accept contract.
        const conn_id = conn.borrow() orelse {
            self.failProviderContract();
            return error.ProviderContract;
        };
        // The provider already removed this connection from its accept queue. An
        // over-limit arrival closes here without a session or retained buffers.
        // Level-shaped readiness brings the next accept through a later step.
        if (self.terminal_failure != null or !Internal.pendingOpenSlotAvailable(self)) return 0;
        if (!listener.observation.observer.can_accept(listener.observation.observer.ctx)) return 0;
        // A listener is ready before its caller can select a location, and a
        // session cannot open without one. An arrival in that window closes,
        // so a peer's timing never fails the step.
        if (self.core.acceptableLocator() == null) return 0;
        // A local failure admitting this arrival retires only the arrival:
        // `conn`'s deferred release closes it, and the listener, its siblings
        // and the runtime carry on.
        var rollback: ArrivalRollback = .{};
        startAcceptedConn(
            self,
            resident_index,
            &conn,
            conn_id,
            listener.transport,
            listener.observation,
            &rollback,
        ) catch |err| {
            if (rollback.provider_latched) {
                if (rollback.cleanup) |cleanup| Internal.noteTerminalFailureChain(self, cleanup);
            } else if (rollback.cleanup) |cleanup| {
                var failure = OperationFailure.fromError(err);
                failure.noteChain(cleanup);
                self.noteTerminalOperationFailure(failure);
            } else {
                Internal.reportArrivalFailure(self, listener.observation, .fromError(err));
            }
        };
        return 0;
    }
    if (event.events & er.ev_connect != 0) {
        const dialer = self.residents.items[resident_index].resident.dialer() orelse {
            self.failProviderContract();
            return error.ProviderContract;
        };
        const request_key = ResidentRequestKey{ .resident = resident_index, .request = event.subject };
        if (self.pending_resident_dials.get(request_key)) |wait| {
            wait.ready = true;
        } else if (Internal.pendingOpenByRequest(self, resident_index, event.subject)) |row| {
            Internal.adoptPendingResidentDial(self, resident_index, row);
        } else {
            // The awaiting frame unwound before the connect completed; release
            // the resident's half.
            if (dialer.cancelDial(event.subject)) |failure| Internal.noteTerminalFailureChain(self, failure);
        }
        return 0;
    }
    const key = resident_state.ConnectionKey{ .resident = resident_index, .conn = event.subject };
    const wire = self.resident_wires.get(key) orelse {
        // CLOSED can predate the close request or outlive its result.
        // Only a pending claim still owns a call into the resident.
        if (event.events & er.ev_closed == 0 or !self.closing_claims.contains(key)) return 0;
        const outcome = self.residents.items[resident_index].resident.connCloseOutcome(event.subject, .no_wait);
        if (outcome == .pending) return 0;
        std.debug.assert(self.closing_claims.remove(key));
        if (outcome == .failed) @import("failures.zig").reportResidentTeardown(self, outcome.failed);
        return 0;
    };
    if (wire.closed) {
        Internal.progressWireCarrierClose(self, wire);
        return 0;
    }
    if (event.events & er.ev_write_failed != 0) {
        carrier.closeWireForFailedWrite(self, wire, error.ConnectionLost);
    } else if (event.events & er.ev_writable != 0) {
        Internal.writeOutbound(self, wire) catch |err| carrier.closeWireForFailedWrite(self, wire, err);
        if (wire.closed) return 0;
    }
    var own_fed: usize = 0;
    if (event.events & er.ev_readable != 0) {
        if (event.events & er.ev_closed != 0) wire.link.resident_closed = true;
        const for_own = if (own) |owner| owner == .fixed and wire.session.peer_handle == owner.fixed else false;
        switch (try Internal.feedReadable(self, wire, own)) {
            .fed => |fed| own_fed = if (for_own) fed else 0,
            .closed => return 0,
        }
    }
    // Clean resident EOF is always READABLE|CLOSED, and the buffered bytes
    // stay readable until the read reaches the end. A read left deferred
    // observes the end itself once the sweep finishes it, so the close waits
    // with it. CLOSED alone is the resident's fault signal.
    const read_left = event.events & er.ev_readable != 0 and wire.link.read_deferred;
    if (event.events & er.ev_closed != 0 and !read_left) carrier.closeWireForFailedRead(self, wire, error.ConnectionLost);
    return own_fed;
}

const ArrivalRollback = struct {
    provider_latched: bool = false,
    cleanup: ?foundation.FailureChain = null,
};

/// Adopt one connection claimed from a resident accept queue and park its
/// CapTP handshake under the same observer path as a stream listener. Every
/// failure rolls back whatever the arrival took, and `conn` keeps the
/// connection until adoption transfers it.
fn startAcceptedConn(
    self: *HostRuntime,
    resident_index: usize,
    conn: *net.multiplexed_resident.ClaimedConnection,
    conn_id: usize,
    transport: []const u8,
    observation: SessionAcceptObservation,
    rollback: *ArrivalRollback,
) !void {
    var admission = Internal.acquireOpenAdmission(self, .application) catch |err| switch (err) {
        error.HostClosing, error.PendingOpenLimitReached => return,
        else => return err,
    };
    errdefer admission.release();
    const observer = observation.observer;
    try observer.reserve(observer.ctx, observation.tag);
    errdefer observer.release(observer.ctx, observation.tag);
    const resident = self.residents.items[resident_index].resident;
    const session = try self.core.openAcceptedAdvertised(transport);
    errdefer {
        Internal.dropWire(self, session.peer_handle);
        rollback.cleanup = Internal.releaseCoreSession(self, session);
    }
    const row = try self.allocator.create(PendingOpen);
    errdefer self.allocator.destroy(row);
    try self.pending_opens.ensureUnusedCapacity(self.allocator, 1);
    const remote_key = resident.connRemoteKey(conn_id) catch |err| {
        ensureProviderCause(self);
        rollback.provider_latched = true;
        return err;
    };
    if (remote_key) |key| {
        session.served.port.peer.bindVerifiedChannelKey(key);
    }
    try Internal.adoptResidentConn(self, session, resident_index, conn);
    row.* = .{
        .admission = admission,
        .stage = .{ .handshake = .{ .session = session, .deadline_ms = Internal.handshakeDeadline(self) } },
        .outcome = .{ .listener_accept = observation },
    };
    self.pending_opens.appendAssumeCapacity(row);
    Internal.startAdoptedWire(self, session);
}

/// Drain a resident connection until the runtime window refuses, feeding each
/// chunk. A drained ready record is consumed, so bytes left unread here would
/// wait for a future readiness transition instead of the next wait. A resident
/// that lends its received bytes feeds the core from the loan. Any other
/// copies into the runtime's one read scratch, which is in place before the
/// read takes anything (`reserveScratch`). A chunk refused for memory stays
/// with the wire until the retry (`held_input.holdForMemory`): a loan is not
/// released, and a scratch becomes the wire's parked input. The loop stops at the chunk
/// that opens the session (`stopAtOpen`) and before a read the session cannot
/// take (`holdRead`). The unread input stays in the resident, which is the
/// flow control the partner sees, and `read_deferred` brings the sweep back
/// to it. Every way a read leaves input held (a deferred read, parked bytes,
/// a core tail) happens inside this call, so its return lists the wire when
/// the sweep can move that input (`held_input.listHeldInput`). The resident's
/// closed edge, after which no writable event is owed, is set just before the
/// read, so the same return lists for it. Returns the bytes fed.
pub fn readAndFeed(self: *HostRuntime, wire: *Wire) !usize {
    if (open_verdicts.closeExpiredRedeemHandshake(self, wire)) return 0;
    const rl = &wire.link;
    defer Internal.listHeldInput(self, wire);
    // A new readiness record may still refer to the chunk we could not
    // take. Keep its retry, including when this record reports stream end.
    if (held_input.waitsForMemory(self, wire)) {
        if (rl.resident_closed) carrier.armEndOfStreamDeadline(self, wire);
        rl.read_deferred = true;
        return 0;
    }
    const resident = self.residents.items[rl.index].resident;
    var total: usize = 0;
    rl.read_deferred = false;
    if (resident.vtable.borrowed_read) |borrowed| {
        while (true) {
            if (holdRead(self, wire)) return total;
            switch (borrowed.lend(resident.ctx, rl.conn)) {
                .would_block => return wouldBlock(wire, total),
                .end_of_stream => return endOfRead(wire, total),
                .dead => return error.ConnectionLost,
                .bytes => |chunk| {
                    var held = false;
                    defer if (!held) borrowed.release(resident.ctx, rl.conn);
                    if (chunk.len == 0) return error.ConnectionLost;
                    const was_open = wire.session.served.port.peer.sessionIsOpen();
                    if (try feedChunk(self, wire, chunk) == .held) {
                        // A resident lends from a pool its other wires read
                        // through, so a chunk that waits for memory moves to
                        // the wire's own buffer and the lent one goes back.
                        // With no memory for that, the wire keeps the loan.
                        // tolerant: the loan holds the same bytes.
                        if (wire.attended) wire.park(self.allocator, chunk) catch {
                            held = true;
                        } else held = true;
                        rl.read_deferred = true;
                        return total;
                    }
                    total += chunk.len;
                    if (stopAtOpen(wire, was_open)) return total;
                },
            }
        }
    }
    while (true) {
        if (holdRead(self, wire)) return total;
        if (!try reserveScratch(self, wire)) return total;
        const framing = wire.session.wire.framing;
        const scratch = self.resident_read_scratch[Wire.Link.chunkOffset(framing)..][0..self.resident_read_bytes];
        const got = resident.tryRead(rl.conn, scratch);
        if (got == net.multiplexed_resident.would_block) return wouldBlock(wire, total);
        if (got == 0) return endOfRead(wire, total);
        if (got < 0) return error.ConnectionLost;
        if (@as(usize, @intCast(got)) > scratch.len) return error.ConnectionLost;
        const chunk = scratch[0..@intCast(got)];
        const was_open = wire.session.served.port.peer.sessionIsOpen();
        if (try feedChunk(self, wire, chunk) == .held) {
            wire.adoptChunk(self.allocator, self.resident_read_scratch, chunk.len);
            self.resident_read_scratch = &.{};
        }
        total += chunk.len;
        if (stopAtOpen(wire, was_open)) return total;
    }
}

/// Put the read scratch back in place when a wire kept the last one. Memory
/// too short for it leaves the read in the resident for the retry.
fn reserveScratch(self: *HostRuntime, wire: *Wire) error{OutOfMemory}!bool {
    // Another wire's read may have made the scratch this one waited for.
    if (self.resident_read_scratch.len != 0) {
        wire.session.bufferMade(.read_buffer);
        return true;
    }
    self.resident_read_scratch = self.allocator.alloc(u8, scratchBytes(self.resident_read_bytes)) catch |err| {
        if (!held_input.holdForMemory(self, wire, err)) return err;
        // The session waits for this buffer as it does for a refused feed.
        wire.session.bufferRefused(.read_buffer);
        wire.link.read_deferred = true;
        return false;
    };
    wire.session.bufferMade(.read_buffer);
    return true;
}

/// The scratch a largest read of `read_bytes` needs, so that it can hold all a
/// wire may keep: one refused read, or everything an unattended wire parks.
pub fn scratchBytes(read_bytes: usize) usize {
    return @max(read_bytes + Wire.Link.read_overhead_bytes, HostRuntime.unattended_parked_cap_bytes);
}

/// The core pauses a chunk at the frame that opens its session so the
/// embedder can publish before the partner's first frames dispatch, but a
/// later chunk would dispatch at once. A stream wire reads one chunk per
/// step, so the open commits in between. A resident read stops here for the
/// same reason and defers the rest, because its drained record will not be
/// reported again.
fn stopAtOpen(wire: *Wire, was_open: bool) bool {
    if (was_open or !wire.session.served.port.peer.sessionIsOpen()) return false;
    wire.link.read_deferred = true;
    return true;
}

/// Whether the next read waits in the resident, which leaves `read_deferred`
/// set for the sweep to finish it. An unattended wire parks what it reads, so
/// it never waits. An attended wire waits while older input is parked ahead
/// of the read, which keeps the reads in order, and while its session is at
/// the outbound waterline (`heldForPressure`), where the core would refuse
/// the read with a retryable `OutboundBackpressure`. The hold can close the
/// wire, so callers read `wire.closed` after it.
fn holdRead(self: *HostRuntime, wire: *Wire) bool {
    if (!wire.attended) return false;
    const parked_ahead = wire.link.parked.items.len != 0;
    const pressured = !parked_ahead and Internal.heldForPressure(self, wire);
    if (wire.closed) return true;
    if (!parked_ahead and !pressured) return false;
    wire.link.read_deferred = true;
    return true;
}

/// A read that answers would-block returns what it fed, unless the resident
/// reported the partner's departure: its buffered bytes were the last, so the
/// end of the stream is here (`endOfRead`).
fn wouldBlock(wire: *Wire, total: usize) error{ TruncatedFrame, EndOfStream }!usize {
    return if (wire.link.resident_closed) endOfRead(wire, total) else total;
}

/// The read reached the end of the stream. The end waits while an attended
/// wire's session owes input to the application (`HostSession.owesInput`).
/// Held bytes would read as a truncated frame, and closing would drop calls
/// the core already accepted. `read_deferred` brings the sweep back to the end
/// once that input has moved, and bounds the wait as it bounds any deferred
/// read (`heldForPressure`). An unattended wire dispatches nothing, so no
/// resume moves that input and the end is final (`endOfStream`).
fn endOfRead(wire: *Wire, total: usize) error{ TruncatedFrame, EndOfStream }!usize {
    if (wire.attended and wire.session.owesInput()) {
        wire.link.read_deferred = true;
        return total;
    }
    return endOfStream(wire);
}

/// How a stream that ended reads. It is truncated when it ended inside a frame
/// the session still wanted (`HostSession.endCutsFrame`), by the core's tail and
/// then the parked input.
/// Whole frames an unattended session never dispatched are dropped with the
/// session and leave the end clean, so the end reads the same however the
/// transport batched what the partner sent. A message-framed wire holds only
/// whole packets.
fn endOfStream(wire: *Wire) error{ TruncatedFrame, EndOfStream } {
    return if (wire.session.endCutsFrame(wire.link.parked.items)) error.TruncatedFrame else error.EndOfStream;
}

const Fed = enum {
    taken,
    /// Memory refused the chunk, and the wire's retry is set. The caller keeps
    /// the bytes for it.
    held,
};

/// Park `chunk` for an unattended wire, or feed it to the core, which keeps
/// no borrow of it past the call. A chunk the core refuses for anything but
/// memory closes the wire here (`closeWireForRefusedFeed`). A chunk past what
/// an unattended wire may park returns its failure and `feedReadable` closes
/// the wire, because the bytes after it would land on a stream with a hole.
fn feedChunk(self: *HostRuntime, wire: *Wire, chunk: []const u8) !Fed {
    if (!wire.attended) {
        wire.park(self.allocator, chunk) catch |err| {
            if (!held_input.holdForMemory(self, wire, err)) return err;
            wire.session.bufferRefused(.read_buffer);
            return .held;
        };
        wire.session.bufferMade(.read_buffer);
    } else self.core.feedTransportPacket(wire.session, chunk) catch |err| {
        if (held_input.holdForMemory(self, wire, err)) return .held;
        try Internal.closeWireForRefusedFeed(self, wire, err);
        return net.classifyApplyError(err);
    };
    wire.memory_retry_due_ms = null;
    return .taken;
}
