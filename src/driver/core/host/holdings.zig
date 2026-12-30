//! What one Host session holds. Admission counts the partner's share.
//! Selection estimates what closing the session can free and gives
//! extra weight to encoded output that has survived a full wait.

const std = @import("std");
const HostSession = @import("../host.zig").HostSession;

/// What `session` keeps for its partner: its Port's and Peer's tables and
/// queues, and a frame its transport has not finished writing.
fn sessionKeptBytes(session: *const HostSession, include_peer: bool) usize {
    const port = &session.served.port;
    const peer_bytes = if (include_peer) port.peer.heldBytes() else 0;
    return port.heldBytes() + peer_bytes + session.transport_held_bytes;
}

/// The heap bytes `session` holds, summed now: what it keeps for its
/// partner, the input it and its transport hold, and a sealed channel's
/// records. Shared rows and the tables and queues of an embedder's
/// pinned Peer survive session release, so they cannot buy room here.
pub fn sessionHeldBytes(session: *const HostSession) usize {
    const sealed_bytes = if (session.sealed) |channel| channel.heldBytes() else 0;
    return sessionKeptBytes(session, session.flow.owns_peer) + session.feed_tail.buf.len + session.transport_input_bytes + sealed_bytes;
}

/// Whether `session` keeps no more than its floor, so its new calls are
/// still read while the Host refuses new work
/// (`Host.Options.memory_session_floor_bytes`). Input that waits to be read
/// is left out, because it is what the floor decides on. It sums the
/// session's tables, and is asked only while the limit refuses.
pub fn underFloor(session: *const HostSession) bool {
    const floor = session.host.opts.memory_session_floor_bytes;
    // Pinned Peers face the same admission limits as every other Peer.
    return floor != 0 and sessionKeptBytes(session, true) <= floor;
}

/// Only output the Host can release and could put on the wire is evidence.
pub fn queuedOutput(session: *const HostSession) usize {
    if (!session.flow.owns_peer or !session.wireLive()) return 0;
    if (session.room.output or session.room.wait.mark(.write_buffer) != .none) return 0;
    return session.served.port.peer.encodedOutboundBytes();
}

// One reduction for both the raw size and the size weighted by how long
// bytes stayed queued. Ties keep the first session in the scan.
const Largest = struct {
    session: ?*HostSession = null,
    bytes: u64 = 0,

    fn consider(self: *Largest, session: *HostSession, bytes: u64) void {
        if (self.session == null or bytes > self.bytes) self.* = .{ .session = session, .bytes = bytes };
    }
};

/// The largest holding wins unless output left in the FIFO through the
/// whole wait covers the refusal. Count those bytes a second time. A new
/// winner must therefore hold more than half as much as the largest.
/// A tie goes to the largest holding, as does a lack of evidence.
pub const Selection = struct {
    needed: u64,
    largest: Largest = .{},
    retained: Largest = .{},

    pub fn consider(self: *Selection, session: *HostSession, live: bool) void {
        if (self.needed == 0) return;
        const held = sessionHeldBytes(session);
        self.largest.consider(session, held);
        const old = session.undrained_bytes;
        if (live and old >= self.needed) {
            // The prefix is already part of the Peer's outbound charge.
            std.debug.assert(old <= held);
            self.retained.consider(session, @as(u64, held) +| old);
        }
    }

    pub fn winner(self: *const Selection) ?*HostSession {
        const largest = self.largest.session orelse return null;
        // A closing session gives its memory back at release. Wait for
        // it even when a smaller live session has retained output.
        if (!largest.canServeInput()) return null;
        return if (self.retained.bytes > self.largest.bytes) self.retained.session else largest;
    }
};
