//! How a session ended, and the one writer of that fact (`flow.ended`).
//!
//! Once the Host ended a session for its own failure, that failure is the
//! verdict for good: nothing here leaves `failed`, and a later failure joins
//! the recorded cause as a consequence. A deadline that expires, a shared
//! drive that fails, or a refused seal afterwards changes neither.

const std = @import("std");
const engine = @import("engine");
const HostSession = @import("../../host.zig").HostSession;
const CondemnError = @import("../pump/condemn.zig").CondemnError;

pub const Ended = enum(u3) {
    /// It is open, or ended in a way no verdict asks about: a cancel, the
    /// partner's abort, a duplicate the Host dropped.
    other,
    /// The application's finish ran to its end, so what the queue still
    /// owes the partner is output the finish committed (`discardsOutput`).
    /// The finish's `op:abort` is the last frame there, or is missing when
    /// it could not be encoded.
    finished,
    /// A finish ran out of its grace.
    timed_out,
    /// It ended for a failure the Host names, in `lastAbort`.
    failed,
    /// A read of its transport failed while nothing had closed it.
    read_failed,
};

/// Record how `session` ended. One the Host failed keeps that end.
pub fn mark(session: *HostSession, how: Ended) void {
    if (!failed(session)) session.flow.ended = how;
}

/// Whether the Host ended `session` for its own failure, which `lastAbort`
/// names.
pub fn failed(session: *const HostSession) bool {
    return session.flow.ended == .failed;
}

/// The Host ends `session` for its own failure `err`. The first one is the
/// recorded cause, every later one is a consequence, and so is the failure of
/// a cleanup recorded before it.
pub fn fail(session: *HostSession, err: anyerror) void {
    const peer = session.served.port.peer;
    if (failed(session)) return peer.recordSecondaryFailure(err);
    mark(session, .failed);
    const earlier = earlierFailure(peer);
    peer.recordFailure(err);
    if (earlier) |cleanup| peer.recordSecondaryFailure(cleanup);
}

/// The failure recorded on a session the Host did not end for it: the last
/// `op:abort` could not be encoded, or a cleanup was refused. The record keeps
/// a name, so this finds the error among those a condemn reports.
pub fn earlierFailure(peer: *const engine.Peer) ?CondemnError {
    const recorded = peer.lastAbort() orelse return null;
    inline for (@typeInfo(CondemnError).error_set.error_names.?) |name|
        if (std.mem.eql(u8, recorded.error_name, name)) return @field(CondemnError, name);
    return null;
}
