//! Which failure a session ends with, for every state its transport can end
//! in and every way it can end. The C report and the driver loop both assert
//! this one table, because one core function decides for both
//! (`HostSession.transportVerdict`).

const driver_core = @import("glowcap").driver.core;

const TransportEnd = driver_core.TransportEnd;
const SessionEnd = driver_core.SessionEnd;

pub const State = enum {
    /// Open, with nothing queued and nothing unread.
    idle,
    /// Open, holding received input the application never saw.
    input_held,
    /// The same, with a message the writer has not taken.
    input_and_output_held,
    /// Open, with a message the writer has not taken.
    output_queued,
    /// Open, with a message the writer took and has not finished.
    output_unwritten,
    /// A FINISH that waits for an answer, with every frame written.
    finishing,
    /// A FINISH that waits for an answer to a call not yet written.
    finishing_unwritten,
    /// A FINISH that ended, with only its `op:abort` unwritten.
    finished,
    /// A FINISH that ended ahead of a message not yet written.
    finished_unwritten,
    /// A CANCEL that abandoned a queued message.
    cancelled,
    /// A FINISH that ran out of its grace, abandoning a queued message.
    expired,
    /// The Host ended the session for its own failure.
    failed,
    /// The same, for a frame refused under a FINISH that waits for an answer.
    failed_finishing,
    /// The same, once that FINISH ran out of its grace.
    failed_expired,
    /// A sealed session whose next frame the Host took and could not seal, so
    /// the failed take ended it.
    take_failed,
    /// The same, for a frame that a FINISH that ended still owed.
    finished_take_failed,
    /// The partner's `op:abort` ended the session.
    partner_aborted,
    /// The Host dropped a session nothing was wrong with: a second one to the
    /// same partner, or one it opened only for a handoff that failed.
    dropped,
    /// The session has not opened, and its hello is unwritten.
    handshake,
    /// Open, with the front of a frame whose rest never arrived.
    cut,
    /// The same, with a message the writer took and has not finished.
    cut_unwritten,
    /// The same, under a FINISH that waits for an answer.
    cut_finishing,
    /// The same FINISH, with its last frame unwritten.
    cut_finishing_unwritten,
    /// The Host ended the session for its own failure, past the same front of a
    /// frame.
    cut_failed,
    /// The partner's hello itself stopped partway.
    cut_handshake,

    /// Whether an application's close put the session here, so that closing its
    /// whole Host reaches the same row.
    pub fn byClose(state: State) bool {
        return switch (state) {
            .finishing, .finishing_unwritten, .finished, .finished_unwritten, .cancelled, .expired, .failed_finishing, .failed_expired, .finished_take_failed, .cut_finishing, .cut_finishing_unwritten => true,
            else => false,
        };
    }

    /// The discard `lastAbort` names once the transport ended `how`, or null
    /// when nothing was discarded. Letting a transport go abandons what the
    /// session held, except the output a FINISH promised to send.
    pub fn discard(state: State, how: TransportEnd) ?anyerror {
        if (how == .abandoned and !state.byClose()) return null;
        return switch (state) {
            .input_held, .input_and_output_held => error.ReceivedInputDiscarded,
            .output_queued, .output_unwritten, .finishing_unwritten, .finished_unwritten, .cut_unwritten, .cut_finishing_unwritten => error.QueuedOutputDiscarded,
            else => null,
        };
    }

    /// What was discarded beside `discard`, its first consequence.
    pub fn alsoDiscarded(state: State, how: TransportEnd) ?anyerror {
        return if (state == .input_and_output_held and how != .abandoned) error.QueuedOutputDiscarded else null;
    }

    /// The failure the Host names itself when the transport ended `how`, or
    /// null when it names none. A stream that ends inside a frame is one the
    /// adapter saw no failure of. Once something closed the session the frame
    /// counts for nothing, so a cut row then matches its uncut one.
    pub fn named(state: State, how: TransportEnd) ?anyerror {
        const cut = switch (state) {
            .cut, .cut_unwritten, .cut_handshake => true,
            else => false,
        };
        return if (cut and how == .ended) error.TruncatedFrame else null;
    }

    /// Whether the Host ended the session for its own failure.
    pub fn hostFailed(state: State) bool {
        return switch (state) {
            .failed, .failed_finishing, .failed_expired, .take_failed, .finished_take_failed, .cut_failed => true,
            else => false,
        };
    }
};

const lost: [3]SessionEnd = .{ .session, .transport_discarded, .transport_discarded };
const over: [3]SessionEnd = .{ .clean, .clean, .transport };
const open: [3]SessionEnd = .{ .clean, .transport, .transport };

/// The session's end, by how its transport ended: `ended`, `read_failed`,
/// `write_failed`.
fn row(state: State) [3]SessionEnd {
    return switch (state) {
        .idle => open,
        .input_held, .input_and_output_held => lost,
        .output_queued => lost,
        .output_unwritten => lost,
        .finishing => over,
        .finishing_unwritten => lost,
        .finished => over,
        .finished_unwritten => lost,
        .cancelled => over,
        .expired => over,
        .failed, .failed_finishing, .failed_expired, .take_failed, .finished_take_failed, .cut_failed => .{ .session, .session, .session },
        .partner_aborted, .dropped => over,
        .handshake => open,
        .cut, .cut_handshake => .{ .session, .transport, .transport },
        .cut_unwritten, .cut_finishing_unwritten => lost,
        .cut_finishing => over,
    };
}

pub fn expected(state: State, how: TransportEnd) SessionEnd {
    if (how == .abandoned) return if (state.hostFailed() or state.discard(how) != null) .session else .clean;
    return row(state)[@backingInt(how)];
}
