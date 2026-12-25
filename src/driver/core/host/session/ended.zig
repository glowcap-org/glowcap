//! How a session ended, and the one writer of what the Host knows of it.
//!
//! That a failure ended the session is the Peer's record
//! (`Peer.failedSession`), because the Peer can close itself before any Host
//! verb sees it. That failure is the verdict for good: nothing here overrides
//! it, and a later failure joins it as a consequence.

const HostSession = @import("../../host.zig").HostSession;

/// How a session no failure ended came to its end.
pub const Ended = enum(u2) {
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
    /// A read of its transport failed while nothing had closed it.
    read_failed,
};

/// Record how `session` ended.
pub fn mark(session: *HostSession, how: Ended) void {
    session.flow.ended = how;
}

/// Whether `session` ended `how`, and no failure ended it first.
pub fn is(session: *const HostSession, how: Ended) bool {
    return session.flow.ended == how and !failed(session);
}

/// Whether a failure ended `session`, which `lastAbort` names.
pub fn failed(session: *const HostSession) bool {
    return session.served.port.peer.failedSession();
}

/// The Host ends `session` for its own failure `err`. The first cause stands,
/// and `err` joins it.
pub fn fail(session: *HostSession, err: anyerror) void {
    session.served.port.peer.recordSessionEnd(err);
}
