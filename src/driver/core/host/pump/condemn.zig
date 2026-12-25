//! Condemning one session: its typed abort, the retirement of its authority,
//! and the flush and close notifications the embedder sees. A session the Host
//! is done with, or whose own drive failed, ends here.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const actors = @import("actors");
const engine = @import("engine");

const host_mod = @import("../../host.zig");
const host_close = @import("../close.zig");
const pump_schedule = @import("schedule.zig");
const ended = @import("../session/ended.zig");
const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

/// What condemning a session can report after it has already retired the
/// session's authority: the abort frame's encode, or the ingress cancel.
pub const CondemnError = foundation.error_sets.Of(engine.Peer.commitAbortOutbound) ||
    actors.IngressCancellationError;

/// Condemn a session the Host is done with: mark it terminating so every later
/// verb refuses `SessionCondemned`, queue its typed abort (`kind` names which
/// contract it broke) unless its Peer already closed, and retire its
/// authority. The abort rides the ordinary flush path. The embedder drains and
/// writes it, then releases the session. What it reports is the abort's encode
/// or the ingress cancel, after the rest is done.
pub fn condemn(self: *Host, session: *HostSession, kind: model.AbortKind, message: []const u8) CondemnError!void {
    if (session.isTerminating()) return;
    host_close.markSessionTerminating(self, session, session.served.closeReason(message));
    const hold = self.callback_latch.hold();
    defer hold.release();
    // Encode the terminal frame and close the Peer in one operation. If encode
    // fails, close explicitly: authority retirement cannot depend on whether
    // the partner receives the diagnostic. A closed Peer already sent, or was
    // refused, its last word, so no abort follows.
    const peer = session.served.port.peer;
    var first_error: ?CondemnError = null;
    if (!peer.sessionIsClosed()) {
        // The frames ahead of the abort keep their place whether or not it
        // joins them, so the finish owes them either way.
        if (kind == .graceful_shutdown) ended.mark(session, .finished);
        peer.commitAbortOutbound(.{ .kind = kind, .message = message }) catch |err| {
            peer.closeSession();
            first_error = err;
        };
    }
    retireAuthority(self, session, session.served.closeReason(message)) catch |err| if (first_error == null) {
        first_error = err;
    };
    if (session.served.hasOutbound()) pump_schedule.queueUniqueSessionAction(self, .flush, session.peer_handle);
    pump_schedule.queueUniqueSessionAction(self, .close, session.peer_handle);
    if (first_error) |err| return err;
}

/// Mark a session terminating so every later verb refuses `SessionCondemned`,
/// and retire its authority under the callback latch with `reason` for what it
/// breaks. Then queue the flush of what its outbound holds ahead of the
/// embedder's close. It queues no frame of its own.
fn retire(self: *Host, session: *HostSession, reason: []const u8) actors.IngressCancellationError!void {
    if (session.isTerminating()) return;
    host_close.markSessionTerminating(self, session, reason);
    const hold = self.callback_latch.hold();
    defer hold.release();
    const retired = retireAuthority(self, session, reason);
    if (session.served.hasOutbound()) pump_schedule.queueUniqueSessionAction(self, .flush, session.peer_handle);
    pump_schedule.queueUniqueSessionAction(self, .close, session.peer_handle);
    return retired;
}

/// The shared no-abort teardown: everything a terminal verdict owes except an
/// `op:abort` echo, and no flush, since a sealed session must flush no
/// plaintext. Runs under the caller's callback latch. Notification capacity
/// was reserved when the shell was minted.
pub fn retireQuietly(self: *Host, session: *HostSession, reason: []const u8) actors.IngressCancellationError!void {
    if (session.isTerminating()) return;
    host_close.markSessionTerminating(self, session, reason);
    const retired = retireAuthority(self, session, reason);
    pump_schedule.queueUniqueSessionAction(self, .close, session.peer_handle);
    return retired;
}

/// Retire what a terminating session holds, with `reason` for what it breaks.
/// It reports the ingress cancel, after the rest is done.
fn retireAuthority(self: *Host, session: *HostSession, reason: []const u8) actors.IngressCancellationError!void {
    // Drop uniqueness-index rows immediately so a condemned session cannot
    // squat dial / partner-key slots while its abort drains (ADR-0007).
    self.unindexSession(session);
    // Vows and queued turns cannot survive until an embedder observes CLOSE.
    // Break first so every admitted operation settles before close reaches its
    // barrier, including listeners installed while an earlier break fires.
    session.served.port.breakFarVows(reason);
    return self.cancelSessionIngress(session, reason);
}

/// End a session for a local cause `err` that nothing can retry, where it
/// failed, so no verb on another session hears it. Its Peer fails first, as on
/// the fed path (`peerFailed`), which projects the cause unless the engine
/// already did, so the partner hears the abort the table gives `err` and never
/// an error name. Then the session retires, so its flush carries that abort and
/// the embedder can read the recorded cause. A retirement that cannot finish its
/// cleanup is recorded beside the cause. A session already ending keeps its
/// cause and its last word, and `err` is recorded beside that cause.
pub fn endSession(self: *Host, session: *HostSession, err: anyerror) void {
    peerFailed(session, err);
    if (session.lifecyclePhase().condemned()) return;
    retireFailed(self, session);
}

/// Retire a session a failure ended, whose Peer already closed with it. Every
/// such end comes through here: its vows break with the cause, its abort
/// flushes, and the embedder's CLOSE follows. A Peer can also close itself
/// where no verb meets the failure (`Peer.failClosed`), and the visit its
/// close asked for calls this.
pub fn retireFailed(self: *Host, session: *HostSession) void {
    const peer = session.served.port.peer;
    std.debug.assert(peer.sessionIsClosed() and ended.failed(session));
    retire(self, session, session.served.closeReason(peer.lastAbort().?.error_name)) catch |err|
        peer.recordSecondaryFailure(err);
}

/// `session`'s Peer failed with `err`, and it is closed after this. When the
/// engine already projected `err` on its way out, that record becomes the end
/// and nothing is sent again. Otherwise `Peer.failClosed` records the cause,
/// sends the abort the table gives if it gives one, and closes. A session a
/// failure already ended keeps its cause, and one that ended before `err`
/// another way keeps that (`alreadyEnded`).
pub fn peerFailed(session: *HostSession, err: anyerror) void {
    const peer = session.served.port.peer;
    const held = holdsCause(peer, err);
    if (alreadyEnded(session)) {
        if (!held) peer.recordSecondaryFailure(err);
        return;
    }
    if (!held and !peer.sessionIsClosed()) return peer.failClosed(err);
    if (!held or !ended.failed(session)) ended.fail(session, err);
    // A cause the table gives no abort leaves the Peer open.
    if (!peer.sessionIsClosed()) peer.closeSession();
}

/// Whether `session` ended before a failure met now. The partner's abort ends
/// it when it is served, ahead of the retirement that condemns the session.
fn alreadyEnded(session: *const HostSession) bool {
    return session.lifecyclePhase().condemned() or session.served.partnerAbort() != null;
}

/// The Host ends `session` for its own failure `err` (`ended.fail`), and the
/// caller condemns it. False for a session that already ended: it keeps how it
/// ended, `err` is recorded beside that, and nothing is left to condemn.
fn failSession(session: *HostSession, err: anyerror) bool {
    if (alreadyEnded(session)) {
        session.served.port.peer.recordSecondaryFailure(err);
        return false;
    }
    ended.fail(session, err);
    return true;
}

/// Condemn a session for `err`, a shortage or a Host failure that left it
/// unable to go on, and tell its partner `message`.
pub fn condemnExhausted(self: *Host, session: *HostSession, err: anyerror, message: []const u8) void {
    if (!failSession(session, err)) return;
    // The Peer closed itself first, so the partner heard that cause.
    if (session.sessionClosed()) return retireFailed(self, session);
    condemnAndClose(self, session, .resource_exhausted, message);
}

/// Whether the Peer's recorded cause is `err`. An open Peer can carry the
/// record of a failure that did not close it (`Peer.emitFailure`), so only the
/// same error is this failure.
fn holdsCause(peer: *const engine.Peer, err: anyerror) bool {
    const cause = peer.lastAbort() orelse return false;
    return std.mem.eql(u8, cause.error_name, @errorName(err));
}

/// Condemn from inside a Host operation that may hold a row or an operation
/// across the call. The verdict commits here: the session refuses every later
/// verb, and its Peer sends the abort and closes. Retiring its authority fires
/// listeners that can grow or rehash the Host tables, so that part waits for
/// the pump (`finishCancellation`), as a cancel requested inside a callback
/// does. `cause` is recorded for the embedder's close and names what the
/// session's vows break with. An abort that cannot be encoded is recorded
/// beside it.
pub fn condemnDeferred(self: *Host, session: *HostSession, kind: model.AbortKind, message: []const u8, cause: anyerror) void {
    if (!failSession(session, cause)) return;
    const peer = session.served.port.peer;
    if (!peer.sessionIsClosed()) peer.commitAbortOutbound(.{
        .kind = kind,
        .message = message,
    }) catch |err| {
        peer.closeSession();
        peer.recordSecondaryFailure(err);
    };
    host_close.startSessionCancellation(self, session);
}

/// Condemn a sealed session whose taken frame could not be sealed. The frame
/// left the queue and no plaintext may follow it, so the Peer closes with no
/// abort. The rest is deferred as in `condemnDeferred`, because a take runs no
/// listener and no behavior. A session already condemned loses this frame and
/// every one behind it. When a failure ended it, `cause` is a consequence of
/// that one. When a finish owed the partner any of them, that
/// discard is recorded here with `cause` as its consequence, because the frame
/// is in no queue and in no writer's hands for `transportClosed` to count.
pub fn condemnUnsealed(self: *Host, session: *HostSession, cause: anyerror) void {
    const peer = session.served.port.peer;
    if (session.lifecyclePhase().condemned()) {
        if (ended.failed(session)) return peer.recordSecondaryFailure(cause);
        if (!session.discardsOutput(1)) return;
        ended.fail(session, error.QueuedOutputDiscarded);
        return peer.recordSecondaryFailure(cause);
    }
    ended.fail(session, cause);
    if (!peer.sessionIsClosed()) peer.closeSession();
    host_close.startSessionCancellation(self, session);
}

/// Retire a session whose sealed channel refused `cause`, with no abort and no
/// flush, because no plaintext may follow the refusal. One already cancelled
/// stays cancelled.
pub fn retireUnsealed(self: *Host, session: *HostSession, cause: anyerror) void {
    _ = failSession(session, cause);
    const hold = self.callback_latch.hold();
    defer hold.release();
    retireQuietly(self, session, "sealed channel refused") catch |err|
        session.served.port.peer.recordSecondaryFailure(err);
}

/// The pump's half of a cancelled session. One a deferred condemn closed
/// breaks its vows with the cause recorded there, and its abort already left.
pub fn finishCancellation(self: *Host, session: *HostSession) void {
    const peer = session.served.port.peer;
    const cause = if (peer.sessionIsClosed()) peer.lastAbort() else null;
    condemnAndClose(self, session, .normal_shutdown, if (cause) |held| held.error_name else "session closing");
}

/// Condemn where no caller can take a cleanup failure. `condemn` retires the
/// session before it reports, so the failure is a consequence: it is recorded
/// beside the session's first cause, or becomes the cause when none exists.
pub fn condemnAndClose(self: *Host, session: *HostSession, kind: model.AbortKind, message: []const u8) void {
    condemn(self, session, kind, message) catch |err| session.served.port.peer.recordSecondaryFailure(err);
}
