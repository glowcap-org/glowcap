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
/// `frames_unwritten` counts the frames the embedder took and has not finished
/// writing, which the session no longer counts. The error that stopped the
/// write is the embedder's to keep, with this verdict as its consequence.
pub fn transportClosed(self: *Host, session: *HostSession, message: []const u8, frames_unwritten: u32) !void {
    try self.refuseReentry();
    try self.checkOwnedSession(session);
    const peer = session.served.port.peer;
    const input = !session.closing() and session.owesInput();
    const output = discardsOutput(session, frames_unwritten);
    if (input) {
        peer.recordFailure(error.ReceivedInputDiscarded);
        if (output) peer.recordSecondaryFailure(error.QueuedOutputDiscarded);
    } else if (output) peer.recordFailure(error.QueuedOutputDiscarded);
    const discarded = recordedDiscard(peer) orelse return retireTransport(self, session, message);
    retireTransport(self, session, message) catch |err| peer.recordSecondaryFailure(err);
    return discarded;
}

/// Whether the end of `session`'s transport discards output it committed to
/// send. `taken` counts the frames the caller took and has not finished
/// writing, which the session no longer counts. A session that has
/// not opened holds only its hello, and one that a cancel or a failure ended
/// abandoned its output there, so neither discards any here. A Host that is
/// cancelling abandoned the output of every session it has not reached yet,
/// and so has one whose finish ran out of its grace. A finish keeps
/// the promise to send what was queued. A frame the partner is not owed, a
/// release or the `op:abort`, is no discard, queued or taken.
pub fn discardsOutput(session: *const HostSession, taken: u32) bool {
    if (!session.flow.finished and (hostAbandonsOutput(session.host) or !session.wireLive())) return false;
    return taken > session.flow.unowed_taken or owesOutput(session);
}

/// Whether the session holds output its partner is owed and has not handed to
/// the transport: encoded frames, messages that are not encoded yet, a
/// settlement, or a Node action the Host holds for it. A release is not such
/// output (`engine/peer/outbound.partnerIsOwed`), and neither is an answer or
/// a promise that has not settled yet. A condemned session owes only the
/// frames already encoded.
pub fn owesOutput(session: *const HostSession) bool {
    const peer = session.served.port.peer;
    if (peer.owesEncoded()) return true;
    return session.wireLive() and (peer.holdsUnencoded() or
        peer.session_state.deferredLocalPromiseSettlement() != null or
        session.owesSettlement() or host_pump.owed.held(session.host, session.peer_handle));
}

/// Whether the Host's next drain has work to run that can still produce
/// output the partner is owed: a slice the last drain left unfinished, a
/// message that is not encoded yet, or a queued Node action bound for it
/// (`pump/owed.zig`). The drain encodes nothing more for a condemned session.
pub fn owesDrive(session: *const HostSession) bool {
    return session.control.flush_pending and !drivesOnlyReleases(session) or session.wireLive() and
        (session.served.port.peer.holdsUnencoded() or host_pump.owed.queued(session.host, session.peer_handle));
}

/// Whether the session's next drive only sends releases. A closing session's
/// drive also moves its close along.
fn drivesOnlyReleases(session: *const HostSession) bool {
    const served = &session.served;
    return !closing(session) and session.flow.enliven == .idle and
        served.port.peer.drivesOnlyReleases() and
        !session.host.vat.hasQueuedTurn(served.port.ingress);
}

/// Whether the Host is ending its sessions for any reason but a finish that
/// ran to its end.
fn hostAbandonsOutput(self: *const Host) bool {
    return switch (self.lifecycle) {
        .active, .finishing, .closed => false,
        .terminating => |terminal| terminal.abort_kind != .graceful_shutdown,
    };
}

/// Whether something other than the transport's end closes `session`: the
/// application asked the session or its Host to close, or the session already
/// ended. Its remaining input then counts for nothing, so a read that fails
/// costs only the output it takes along (`discardsOutput`).
pub fn closing(session: *const HostSession) bool {
    return session.host.lifecyclePhase() != .active or session.lifecyclePhase() != .active;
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
