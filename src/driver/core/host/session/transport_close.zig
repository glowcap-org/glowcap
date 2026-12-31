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
const ended = @import("ended.zig");
const waits = @import("../memory/waits.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

/// How a session's transport ended, as its adapter saw it.
pub const TransportEnd = enum(u32) {
    /// The partner ended its stream, and the Host sees whether it stopped
    /// inside a frame. The driver loop also closes a session that ended by
    /// itself this way, which still answers for the output it owes.
    ended,
    /// A read failed.
    read_failed,
    /// A write failed, or output could not leave in the time it had.
    write_failed,
    /// The adapter let go of a transport that had not failed. That abandons
    /// what the session still held, as a cancel does, except the output a
    /// finish promised to send.
    abandoned,
};

/// Which failure a session ended with once its transport is gone.
pub const SessionEnd = enum(u32) {
    /// None. A read's error under a close that lost nothing is no failure.
    clean,
    /// The transport's.
    transport,
    /// The transport's, with the discard `lastAbort` names as its consequence.
    transport_discarded,
    /// The session's own, which `lastAbort` names. A failure of the transport
    /// is its consequence.
    session,
};

pub const Verdict = struct {
    end: SessionEnd,
    /// The stream ended inside a frame, which only the Host can tell its
    /// adapter: `error.TruncatedFrame` is the session's failure.
    truncated: bool = false,
    /// What this end of the transport discards. A repeated report finds
    /// nothing new.
    input: bool = false,
    output: bool = false,
};

/// Decide which failure `session` ends with when its transport ends `how`. The
/// byte-fed report (`transportClosed`) and the driver loop both ask here.
///
/// A failure the Host ended the session for comes first, whatever the
/// transport did. Discarded input or output comes next: the session's own
/// failure when the transport did not fail, and the consequence when it did.
/// An adapter that let the transport go abandoned what the session held, so it
/// discards only the output a finish promised. A failed write is then always
/// the session's error. A failed read is too, unless something had already
/// closed the session (`closing`). A stream whose end cuts a frame
/// (`endCutsFrame`) is a failed read that the adapter did not see, so the
/// session names the failure.
///
/// `frames_unwritten` counts the frames the adapter took and has not finished
/// writing, which the session no longer counts. `unfed` is what it read and
/// has not fed.
pub fn transportVerdict(session: *const HostSession, how: TransportEnd, frames_unwritten: u32, unfed: []const u8) Verdict {
    if (ended.failed(session)) return .{ .end = .session };
    // Only EOF needs the suffix. On a transport failure the first ready
    // frame decides input debt, and accepted work may already decide it.
    const recorded = discardRecorded(session.served.port.peer);
    const abandoned = how == .abandoned;
    const is_closing = closing(session);
    const check_input = !recorded and !abandoned and !is_closing and session.canServeInput();
    const owed = check_input and session.owesInput();
    const stream = if (how == .ended)
        streamEnd(session, unfed, .all)
    else if (check_input and !owed and unfed.len != 0)
        streamEnd(session, unfed, .first)
    else
        foundation.stream_framing.StreamEnd{};
    const truncated = how == .ended and stream.cut;
    const input = owed or (check_input and stream.ready);
    // Of the closes, only a finish still owes output (`discardsOutput`).
    const output = !recorded and (!abandoned or is_closing) and discardsOutput(session, frames_unwritten);
    if (truncated or recorded or input or output)
        return .{
            .end = if (how == .ended or abandoned) .session else .transport_discarded,
            .truncated = truncated,
            .input = input,
            .output = output,
        };
    return .{ .end = switch (how) {
        .ended, .abandoned => .clean,
        .write_failed => .transport,
        .read_failed => if (is_closing and !ended.is(session, .read_failed)) .clean else .transport,
    } };
}

/// Whether the end of `session`'s stream costs it a frame that was still
/// arriving: the bytes in its tail, then those its adapter read and has not
/// fed, stop inside one. Once something closed the session (`closing`) its
/// input counts for nothing, a partial frame included. On a sealed session
/// a Noise message or record is cut the same way. What a sealed unit still
/// unopened holds is unknown, so one leaves the answer no, and the session
/// answers for it as input it owes (`HostSession.owesInput`). A message-framed
/// session receives only whole packets.
pub fn endCutsFrame(session: *const HostSession, unfed: []const u8) bool {
    return streamEnd(session, unfed, .all).cut;
}

fn streamEnd(session: *const HostSession, unfed: []const u8, comptime scope: enum { first, all }) foundation.stream_framing.StreamEnd {
    if (closing(session)) return .{};
    if (session.wire.framing != .byte_stream) return .{ .ready = unfed.len != 0 };
    if (session.sealed) |channel| {
        if (unfed.len != 0 or channel.canMoveInbound()) return .{ .ready = true };
        if (channel.hasStagedInbound()) return .{ .cut = true };
    }
    const parts = [_][]const u8{ session.feed_tail.bytes(), unfed };
    const limit = session.served.port.peer.limits().max_frame_bytes;
    return switch (scope) {
        .first => .{ .ready = foundation.stream_framing.firstFrameReady(&parts, limit) },
        .all => foundation.stream_framing.streamEnd(&parts, limit),
    };
}

/// Apply the core-owned terminal consequences of an adapter-observed physical
/// transport loss. The adapter reports the fact. The Host seals admission,
/// retires routing authority, breaks pending work, and queues the idempotent
/// close notification here.
///
/// Retirement discards input the session still owes (`HostSession.owesInput`)
/// and output it still holds (`discardsOutput`). `ReceivedInputDiscarded` or
/// `QueuedOutputDiscarded` is then the session's recorded failure. Input counts
/// only while nothing has closed the session. Output counts through a finish,
/// which promised to send it, and not through a cancel.
/// When both are discarded the input is the failure and the output its first
/// consequence, because only the input is unknown to the application. A stream
/// whose end cut a frame comes before both, as `TruncatedFrame`. A
/// repeated report of the same end returns the same answer.
///
/// An answer not yet produced is not output, so a partner that ends its stream
/// before a deferred call settles leaves a clean close. Until the session is
/// released a settle of that call succeeds and reaches no one, and the release
/// breaks a call still unsettled.
///
/// An error returned retired nothing. Once the session is retired, a failure of
/// its cleanup is recorded beside its cause, and work that waits for memory
/// stays queued for the next drain.
pub fn transportClosed(self: *Host, session: *HostSession, message: []const u8, how: TransportEnd, frames_unwritten: u32) !SessionEnd {
    try self.refuseReentry();
    try self.checkOwnedSession(session);
    const peer = session.served.port.peer;
    const verdict = transportVerdict(session, how, frames_unwritten, &.{});
    recordDiscard(session, verdict);
    // The retirement below closes the session, which a repeated report must
    // not mistake for a close that came before the read failed.
    if (how == .read_failed and ended.is(session, .other) and !closing(session)) ended.mark(session, .read_failed);
    const hold = self.callback_latch.hold();
    host_pump.retireTransportClosed(self, session, session.served.closeReason(message)) catch |err|
        peer.recordSecondaryFailure(err);
    hold.release();
    host_pump.finishCommittedVerb(self, "transport close cleanup failed");
    return verdict.end;
}

/// Record what this end of the transport cost `session`, least first, so each
/// goes ahead of the ones it outranks. A failure recorded before, which ended
/// nothing, is a consequence of them all.
pub fn recordDiscard(session: *HostSession, verdict: Verdict) void {
    const peer = session.served.port.peer;
    if (verdict.output) peer.recordFailureAhead(error.QueuedOutputDiscarded);
    if (verdict.input) peer.recordFailureAhead(error.ReceivedInputDiscarded);
    if (verdict.truncated) ended.fail(session, error.TruncatedFrame);
}

/// Drop every frame queued for a transport that lost a write. A dropped
/// frame the partner was owed counts as output that did not leave
/// (`discardsOutput`).
pub fn dropQueuedOutput(session: *HostSession) void {
    waits.discardSample(session);
    var owed = false;
    var dropped = false;
    while (session.served.port.peer.takeEncoded()) |taken| : (dropped = true) {
        owed = owed or taken.owed;
        var frame = taken.frame;
        frame.deinit();
    }
    if (owed) session.unowed_taken = 0;
    // No output is left to need a buffer.
    session.bufferMade(.write_buffer);
    // An empty queue relieved nothing, and a wake for it would hand the
    // session this drop again.
    if (dropped) session.wakePressured();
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
    if (!ended.is(session, .finished) and (hostAbandonsOutput(session.host) or !session.wireLive())) return false;
    return taken > session.unowed_taken or owesOutput(session);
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
fn closing(session: *const HostSession) bool {
    return session.host.lifecyclePhase() != .active or session.lifecyclePhase() != .active;
}

/// Whether an earlier report recorded a discard on this session.
fn discardRecorded(peer: *const engine.Peer) bool {
    const recorded = peer.lastAbort() orelse return false;
    inline for (.{ error.ReceivedInputDiscarded, error.QueuedOutputDiscarded }) |cause|
        if (std.mem.eql(u8, recorded.error_name, @errorName(cause))) return true;
    return false;
}

/// The retirement of `transportClosed` for the driver, which asks for the
/// verdict before it closes the wire and keeps the failures itself.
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
