//! What one Host session holds. Admission counts the partner's share.
//! Selection estimates what closing the session can free and gives
//! extra weight to stalled output or to preserving pending operations.

const std = @import("std");
const Allocator = @import("foundation").pressure.Allocator;
const Refusal = Allocator.Refusal;
const Host = @import("../../host.zig").Host;
const HostSession = @import("../../host.zig").HostSession;

/// The partner's share outside the Peer, including an unfinished write.
fn portAndTransport(session: *const HostSession) usize {
    return session.served.port.heldBytes() + session.transport_held_bytes;
}

/// The heap bytes `session` holds, summed now: what it keeps for its
/// partner, the input it and its transport hold, and a sealed channel's
/// records. Shared rows and the tables and queues of an embedder's
/// pinned Peer survive session release, so they cannot buy room here.
pub fn sessionHeldBytes(session: *const HostSession) usize {
    // Match freeSessionShell. The shell owns the dial target and transport
    // name even when the embedder supplied the Peer.
    var held: usize = @sizeOf(HostSession);
    held += session.identity_len;
    held += portAndTransport(session) + session.feed_tail.buf.len + session.transport_input_bytes;
    if (session.flow.owns_peer) {
        const peer = session.served.port.peer;
        held += @sizeOf(@TypeOf(peer.*)) + peer.heldBytes();
    }
    if (session.sealed) |channel| held += @sizeOf(@TypeOf(channel.*)) + channel.heldBytes();
    return held;
}

/// Whether `session` keeps no more than its floor, so its new calls are
/// still read while the Host refuses new work
/// (`Host.Options.memory_session_floor_bytes`). Input that waits to be read
/// is left out, because it is what the floor decides on. It sums the
/// session's tables, and is asked only while the limit refuses.
pub fn underFloor(session: *const HostSession) bool {
    const floor = session.host.opts.memory_session_floor_bytes;
    // Pinned Peers face the same admission limits as every other Peer.
    if (floor == 0) return false;
    const kept = portAndTransport(session);
    return kept <= floor and session.served.port.peer.holdsAtMost(floor - kept);
}

/// Only output the Host can release and could put on the wire is evidence.
pub fn queuedOutput(session: *const HostSession) usize {
    if (!session.flow.owns_peer) return 0;
    if (session.room.output or session.room.wait.mark(.write_buffer) != .none) return 0;
    const bytes = session.served.port.peer.encodedOutboundBytes();
    return if (bytes != 0 and session.wireLive()) bytes else 0;
}

// The Host retires the waits before it acts on the choice. Remember
// which candidate could own the allocation the limit refused.
const Candidate = struct {
    session: *HostSession,
    waited: bool,
};

// One reduction for both the raw size and the size weighted by how long
// bytes stayed queued. Ties keep the first session in the scan.
const Largest = struct {
    session: ?*HostSession = null,
    bytes: u64 = 0,

    fn consider(self: *Largest, session: *HostSession, bytes: u64) void {
        // Even an empty session holds its shell, so zero always loses.
        if (bytes > self.bytes) self.* = .{ .session = session, .bytes = bytes };
    }
};

/// After a close the Host watches for a full patience with room to spare.
/// If pressure returns sooner, measure how much use falls during the
/// next wait. Both samples use existing events, with no wake of their own.
pub const Recovery = union(enum) {
    ready,
    closing: *const HostSession,
    /// Release alone does not show that even one pool became available.
    unrelieved,
    clear_since: i64,
    /// Pressure returned after observed relief. A new wait samples use.
    returning: u64,

    pub fn released(self: *Recovery, session: *const HostSession) void {
        if (self.* == .closing and self.closing == session) self.* = .unrelieved;
    }

    pub fn observe(self: *Recovery, now: i64, patience: u32, refusing: bool) void {
        switch (self.*) {
            .ready, .closing => {},
            .unrelieved, .returning => if (!refusing) {
                self.* = .{ .clear_since = now };
            },
            .clear_since => |since| {
                if (now -| since >= patience) {
                    self.* = .ready;
                } else if (refusing) {
                    self.* = .{ .returning = 0 };
                }
            },
        }
    }
};

/// A quiet session can hold the most memory. Weigh every live session
/// once, without allocating a candidate list or sorting the table.
pub fn select(host: *const Host, refusal: Refusal) ?Candidate {
    if (refusal.bytes == 0) return null;
    var selection = Selection.init(refusal, host.opts.memory_session_floor_bytes, host.memory_state.recovery);
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| selection.consider(session.*);
    const winner = selection.winner() orelse return null;
    return .{ .session = winner, .waited = winner.room.waiting() };
}

const Selection = struct {
    needed: u64,
    reserve: u64,
    gap_limit: u64,
    weigh_output: bool,
    largest: Largest = .{},
    retained: Largest = .{},
    quiet: Largest = .{},

    fn init(refusal: Refusal, floor: u32, recovery: Recovery) Selection {
        // On a quick return to pressure, a smaller close must cost less
        // than the room already won back during this wait. Increasing the
        // soft limit alone cannot buy that preference.
        const gap_limit = if (refusal.hard) 0 else switch (recovery) {
            .ready => refusal.bytes,
            .returning => |start| @min(refusal.bytes, start -| refusal.used),
            .unrelieved, .clear_since, .closing => 0,
        };
        return .{
            .needed = refusal.bytes,
            .reserve = @max(refusal.bytes, floor),
            .gap_limit = gap_limit,
            .weigh_output = recovery == .ready,
        };
    }

    fn consider(self: *Selection, session: *HostSession) void {
        const held = sessionHeldBytes(session);
        self.largest.consider(session, held);
        if (self.gap_limit == 0) return;
        const old = session.undrained_bytes;
        if (self.weigh_output and old >= self.needed and session.canServeInput()) {
            // The prefix is already part of the Peer's outbound charge.
            std.debug.assert(old <= held);
            self.retained.consider(session, @as(u64, held) +| old);
            return;
        }
        // A gap can only grow as we visit more sessions. Check the
        // candidate's work only while it can still change the result.
        if (held <= self.quiet.bytes or self.largest.bytes - held >= self.gap_limit) return;
        if (held -| self.needed < self.reserve or !quietSession(session)) return;
        self.quiet.consider(session, held);
    }

    fn winner(self: *const Selection) ?*HostSession {
        const largest = self.largest.session orelse return null;
        if (!largest.canServeInput()) return null;
        if (self.retained.bytes > self.largest.bytes) return self.retained.session;
        // Spare pending operations only at a cost below one shortage.
        // Both alternatives must hold more than half the largest share.
        if (self.quiet.session) |quiet| {
            if (self.largest.bytes - self.quiet.bytes < self.gap_limit and
                largest.sessionOpen() and hasCommitment(largest) and
                // Check shared and parked actions only for the finalist.
                !quiet.owesOutput()) return quiet;
        }
        return largest;
    }
};

/// A forward protects the Host's send on the destination session.
/// The source holds only a reply, as for a deferred fetch or resolver.
fn hasCommitment(session: *const HostSession) bool {
    return session.pendingOperations() > session.pending_replies;
}

/// Local evidence only. The partner can still have work we cannot see.
fn quietSession(session: *const HostSession) bool {
    const peer = session.served.port.peer;
    if (!session.flow.owns_peer or !session.sessionOpen() or session.lifecyclePhase() != .active) return false;
    if (session.pendingOperations() != 0 or session.promise_head != 0 or session.room.waiting()) return false;
    if (peer.pendingWithdrawCount() != 0 or peer.session_state.hasDeferredAnswerWork()) return false;
    if (peer.hasEvent() or peer.queuedOutboundBytes() != 0) return false;
    if (session.sealed) |channel| if (channel.hasStagedInbound()) return false;
    return session.transport_held_bytes == 0 and session.transport_input_bytes == 0 and !session.feed_tail.isActive();
}

/// What a Host's memory limit has cost since the Host began.
pub const Counts = struct {
    /// Sessions refused as they opened, because the Host refused new work.
    sessions_refused: u64 = 0,
    /// Sessions ended to give memory back (`endSessionIfDue`).
    sessions_ended: u64 = 0,
};

/// Where a Host stands against its memory limit. An application reads it
/// to show, record or act on. The Host logs nothing.
pub const Standing = struct {
    /// The bytes the Host counts now.
    allocated: u64,
    /// The limits, or null for a Host with none.
    limits: ?Allocator.Limits,
    /// The Host holds calls that start new work and refuses new sessions.
    refusing: bool,
    /// Sessions that wait for memory now, with input to read or output to send.
    sessions_held: u32,
    counts: Counts,
};

/// A mark can outlive a wait. Count only live waits and retries.
pub fn standing(host: *const Host) Standing {
    var held: u32 = 0;
    if (host.memory != null) {
        var all = host.sessions.valueIterator();
        var sessions = all.marked(host.memory_state.observed());
        while (sessions.next()) |session| {
            if (session.*.room.waiting() and session.*.canServeInput()) held += 1;
        }
    }
    return .{
        .allocated = if (host.memory) |memory| memory.allocated() else 0,
        .limits = if (host.memory) |memory| memory.limitsNow() else null,
        .refusing = if (host.memory) |memory| memory.refusesNew() else false,
        .sessions_held = held,
        .counts = host.memory_state.counts,
    };
}
