//! How a session ended, and the one writer of that fact (`flow.ended`).
//!
//! Once the Host ended a session for its own failure, that failure is the
//! verdict for good: nothing here leaves `failed`, and a later failure joins
//! the recorded cause as a consequence. A deadline that expires, a shared
//! drive that fails, or a refused seal afterwards changes neither.

const HostSession = @import("../../host.zig").HostSession;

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
/// recorded cause, in place of any cleanup failure recorded before it, and
/// every later one is a consequence.
pub fn fail(session: *HostSession, err: anyerror) void {
    const peer = session.served.port.peer;
    if (failed(session)) return peer.recordSecondaryFailure(err);
    mark(session, .failed);
    peer.recordFailure(err);
}
