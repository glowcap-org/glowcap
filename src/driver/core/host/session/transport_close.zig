//! The transport-loss verbs of a byte-fed Host session: retiring the session
//! when its adapter reports the byte channel gone, and the verdict on the
//! received input and queued output that retirement discards.
//!
//! This is an internal owner. Consumers reach these verbs through `host.zig`.

const std = @import("std");

const foundation = @import("foundation");
const engine = @import("engine");

const host_mod = @import("../../host.zig");
const host_pump = @import("../pump.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

/// Apply the core-owned terminal consequences of an adapter-observed physical
/// transport loss. The adapter reports the fact. The Host seals admission,
/// retires routing authority, breaks pending work, and queues the idempotent
/// close notification here.
///
/// Retirement discards input the session still owes (`HostSession.owesInput`)
/// and output it still holds (`discardsOutput`). `ReceivedInputDiscarded` or
/// `QueuedOutputDiscarded` is then the session's recorded failure and is
/// returned once the session is retired. Input counts only when the
/// application asked for no close. Output counts through a finish, which
/// promised to send it, and not through a cancel.
/// When both are discarded the input is the failure and the output its first
/// consequence, because only the input is unknown to the application. A
/// repeated report returns the same failure, so a caller that lost the first
/// answer learns the same outcome.
///
/// An answer not yet produced is not output, so a partner that ends its stream
/// before a deferred call settles leaves a clean close. Until the session is
/// released a settle of that call succeeds and reaches no one, and the release
/// breaks a call still unsettled.
///
/// Frames the embedder took count as sent. Whether they were written is the
/// embedder's own fact to report.
pub fn transportClosed(self: *Host, session: *HostSession, message: []const u8) !void {
    try self.refuseReentry();
    try self.checkOwnedSession(session);
    const peer = session.served.port.peer;
    const input = closedByTransport(self, session) and session.owesInput();
    const output = discardsOutput(session, false);
    if (input) {
        peer.recordFailure(error.ReceivedInputDiscarded);
        if (output) peer.recordSecondaryFailure(error.QueuedOutputDiscarded);
    } else if (output) peer.recordFailure(error.QueuedOutputDiscarded);
    const discarded = recordedDiscard(peer) orelse return retireTransport(self, session, message);
    retireTransport(self, session, message) catch |err| peer.recordSecondaryFailure(err);
    return discarded;
}

/// Whether the end of `session`'s transport discards output it committed to
/// send. `taken` says whether the caller holds frames it took and has not
/// finished writing, which the session no longer counts. A session that has
/// not opened holds only its hello, and one that a cancel or a failure ended
/// abandoned its output there, so neither discards any here. A finish keeps
/// the promise to send what was queued. Once it closed the session, the last
/// frame left is the `op:abort`, whose loss costs the partner nothing it was
/// owed, and every frame ahead of that is discarded output.
pub fn discardsOutput(session: *const HostSession, taken: bool) bool {
    if (session.flow.finished) return session.served.port.peer.queuedFrames() + @intFromBool(taken) > 1;
    return session.wireLive() and (taken or session.owesOutput());
}

/// Whether the transport's end is what closes `session`, because the
/// application asked neither the session nor the Host to close.
fn closedByTransport(self: *const Host, session: *const HostSession) bool {
    return self.lifecyclePhase() == .active and session.lifecyclePhase() == .active;
}

/// The discard this session's transport close recorded, or null when it
/// discarded nothing. Only `transportClosed` records these causes on a Peer.
fn recordedDiscard(peer: *const engine.Peer) ?error{ ReceivedInputDiscarded, QueuedOutputDiscarded } {
    const recorded = peer.lastAbort() orelse return null;
    inline for (.{ error.ReceivedInputDiscarded, error.QueuedOutputDiscarded }) |cause|
        if (std.mem.eql(u8, recorded.error_name, @errorName(cause))) return cause;
    return null;
}

/// `transportClosed` for the driver, which reports how the stream ended itself.
pub fn retireTransport(self: *Host, session: *HostSession, message: []const u8) !void {
    try self.refuseReentry();
    try self.checkOwnedSession(session);
    const hold = self.callback_latch.hold();
    var first_error: ?(foundation.error_sets.Of(host_pump.retireTransportClosed) ||
        foundation.error_sets.Of(host_pump.finishVerb)) = null;
    host_pump.retireTransportClosed(self, session, session.served.closeReason(message)) catch |err| {
        first_error = err;
    };
    hold.release();
    host_pump.finishVerb(self) catch |err| {
        if (first_error == null) first_error = err;
    };
    if (first_error) |err| return err;
}
