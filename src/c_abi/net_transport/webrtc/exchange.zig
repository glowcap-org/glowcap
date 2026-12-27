//! One managed signaling exchange, in either direction (ADR-0035).
//!
//! A dial's exchange is the driver's request id, and `dial.zig` runs it. An
//! accept's exchange is an id this netlayer mints, and `accept.zig` runs it.
//! The high bit selects the owner. Both share the application's
//! signaling callbacks, the conversion of a readiness record for an exchanging
//! peer into the driver's record, and the calls made under an exchange id:
//! `provide_answer`, `provide_candidate`, and `fail_exchange`.
//!
//! Every callback runs on the thread that steps the driver, inside
//! `glowcap_driver_dial`, `glowcap_driver_step`, or
//! `glowcap_webrtc_netlayer_provide_offer`, and the `provide_*` and
//! `fail_exchange` calls belong on that thread too. A callback returns at
//! once: it hands the text to whatever carries signaling and never waits for
//! the reply.

const std = @import("std");

const c = @import("c_abi_shared");
const webrtc = @import("webrtc");
const ownership = @import("ownership.zig");
const peer_signaling = @import("peer_signaling.zig");

const NetlayerPayload = ownership.NetlayerPayload;
const PeerPayload = ownership.PeerPayload;
const GlowcapWebrtcNetlayer = ownership.GlowcapWebrtcNetlayer;
const setLastError = c.setLastError;
const GLOWCAP_OK = c.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = c.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INVALID_ARGUMENT = c.GLOWCAP_ERR_INVALID_ARGUMENT;
const GLOWCAP_ERR_CLOSED = c.GLOWCAP_ERR_CLOSED;
const GLOWCAP_ERR_IO = c.GLOWCAP_ERR_IO;

/// Carry one SDP offer to the peer `designator` names, for the dial
/// `exchange`. `introducer` is the designator of the session that handed over
/// the reference this dial follows, so the application can carry the offer
/// through the party that knows the peer. It is null with a zero length for a
/// dial the application started itself or whose introducing session signed no
/// designator. The far peer's answer comes back through
/// `glowcap_webrtc_netlayer_provide_answer`. Return 0 to accept. Any other
/// value refuses the dial, which fails with `GLOWCAP_ERR_IO`.
pub const GlowcapWebrtcSendOfferFn = *const fn (
    ctx: ?*anyopaque,
    exchange: u64,
    designator: ?[*]const u8,
    designator_len: usize,
    introducer: ?[*]const u8,
    introducer_len: usize,
    sdp: ?[*]const u8,
    sdp_len: usize,
) callconv(.c) i32;

/// Carry one SDP answer back to the offerer `designator` names, for the
/// accept `exchange` that `glowcap_webrtc_netlayer_provide_offer` returns.
/// Return 0 to accept. Any other value refuses the accept, which closes the
/// answerer before the offerer ever learns of it.
pub const GlowcapWebrtcSendAnswerFn = *const fn (
    ctx: ?*anyopaque,
    exchange: u64,
    designator: ?[*]const u8,
    designator_len: usize,
    sdp: ?[*]const u8,
    sdp_len: usize,
) callconv(.c) i32;

/// Carry one local ICE candidate, as JSON, to the peer the `exchange` is for.
/// Return 0 to accept. Any other value fails the exchange.
pub const GlowcapWebrtcSendCandidateFn = *const fn (
    ctx: ?*anyopaque,
    exchange: u64,
    ice: ?[*]const u8,
    ice_len: usize,
) callconv(.c) i32;

/// The `exchange` is over: it became a connection, failed, or was cancelled.
/// Nothing more arrives for it, and a `provide_*` call naming it is refused
/// from here on.
pub const GlowcapWebrtcExchangeDoneFn = *const fn (ctx: ?*anyopaque, exchange: u64) callconv(.c) void;

/// How the application carries signaling for the exchanges this netlayer runs.
/// `send_offer` lets it dial: the provider fills the connect verbs. `send_answer`
/// lets it accept: the provider fills the listen verbs. Either needs
/// `send_candidate`. All zero means the netlayer runs no exchange, and the
/// driver refuses a `webrtc` dial or listen as unsupported. `done` is optional.
/// `ctx` is passed back to every callback unread.
///
/// Callbacks return at once on the driving thread. Teardown invokes done
/// on the releasing thread, which must meet the callback's affinity needs.
/// `done` fires once for every exchange whose offer `send_offer` accepted and
/// once for every exchange `glowcap_webrtc_netlayer_provide_offer` returned.
pub const GlowcapWebrtcSignaling = extern struct {
    ctx: ?*anyopaque,
    send_offer: ?GlowcapWebrtcSendOfferFn,
    send_answer: ?GlowcapWebrtcSendAnswerFn,
    send_candidate: ?GlowcapWebrtcSendCandidateFn,
    done: ?GlowcapWebrtcExchangeDoneFn,
};

pub const ConfigError = error{HalfSignaling};

/// Reject a configuration that names an offer or answer callback without the
/// candidate callback, or the candidate callback alone.
pub fn validate(signaling: GlowcapWebrtcSignaling) ConfigError!void {
    const sends = signaling.send_offer != null or signaling.send_answer != null;
    if (sends != (signaling.send_candidate != null)) return error.HalfSignaling;
}

/// Whether this netlayer can run a dial.
pub fn dials(signaling: GlowcapWebrtcSignaling) bool {
    return signaling.send_offer != null;
}

/// Whether this netlayer can answer an offer.
pub fn accepts(signaling: GlowcapWebrtcSignaling) bool {
    return signaling.send_answer != null;
}

/// Whether retiring an exchange tells the application through `done`.
pub const Notice = enum { announced, silent };

fn detach(payload: *NetlayerPayload, peer: *PeerPayload) u64 {
    const id = peer.exchange.?.id;
    const removed = switch (ownership.Exchange.role(id)) {
        .dial => payload.dials.remove(id),
        .accept => payload.accepts.swapRemove(id),
    };
    std.debug.assert(removed);
    peer.exchange = null;
    return id;
}

/// Transfer the exchange's one peer reference to the driver before notifying
/// signaling. The driver releases it through conn_close.
pub fn claim(payload: *NetlayerPayload, peer: *PeerPayload, slot: *u64) void {
    const id = detach(payload, peer);
    peer.provider_claimed = true;
    slot.* = @backingInt(peer.peer.id());
    if (payload.signaling.done) |done| done(payload.signaling.ctx, id);
}

/// End an exchange: forget it, tell the application when it had learned of
/// the exchange, and release the peer. Returns the release outcome, which is
/// clean while the provider lease holds the netlayer.
pub fn retire(payload: *NetlayerPayload, peer: *PeerPayload, notice: Notice) ?anyerror {
    const id = detach(payload, peer);
    std.debug.assert(payload.peers.remove(@backingInt(peer.peer.id())));
    if (notice == .announced) if (payload.signaling.done) |done| done(payload.signaling.ctx, id);
    return ownership.releasePeer(peer);
}

/// Route one readiness record for an exchanging peer, and return the record
/// the driver sees, if any. While signaling, candidates go out, and the
/// channel opening becomes the dial's connect record or the listener's accept
/// record. A dial that fails keeps its cause for `finish_connect`. An accept
/// that fails before opening ends here, with `done`, because the listener has
/// nothing to report for it. A timed out arrival reports a failure through
/// finish_accept without closing the listener. Until claim the peer id is
/// private. The driver's initial read observes buffered input and EOF.
pub fn routeEvent(payload: *NetlayerPayload, peer: *PeerPayload, events: u32) ?c.GlowcapMultiplexedReadyEvent {
    const exchange = &peer.exchange.?;
    switch (exchange.state) {
        .failed, .open => return null,
        .refused, .signaling => {},
    }
    // The sidecar orders expiry against close and open under one gate.
    // It can win before an application refusal reaches this driver turn.
    if (events & webrtc.ev.accept_expired != 0) {
        std.debug.assert(ownership.Exchange.role(exchange.id) == .accept);
        c.transport_provider.setProviderFailure(&peer.failure, c.GLOWCAP_ERR_TIMEOUT, error.TimedOut);
        exchange.state = .failed;
        return readyAccept(payload, peer);
    }
    if (exchange.state == .refused) {
        if (events & webrtc.ev.closed == 0) return null;
        if (peer.failure.result == c.GLOWCAP_ERR_TIMEOUT and ownership.Exchange.role(exchange.id) == .accept) {
            exchange.state = .failed;
            return readyAccept(payload, peer);
        }
        return failExchange(payload, peer, GLOWCAP_ERR_IO, error.SignalingFailed);
    }
    // A terminal record supersedes any candidate queued before it.
    const closed = events & webrtc.ev.closed != 0;
    if (!closed and events & webrtc.ev.candidate != 0) {
        pumpCandidates(payload, peer) catch |err| {
            // Dials can report refusal in this record. Only an accept can
            // race the sidecar's expiry and need its close record to decide.
            if (ownership.Exchange.role(exchange.id) == .dial)
                return failExchange(payload, peer, GLOWCAP_ERR_IO, err);
            refuseSignaling(peer, err);
            return null;
        };
    }
    // Setup failure and clean EOF both publish CLOSED. Read the gate
    // that published the event to distinguish their causes.
    if (closed or events & webrtc.ev.open != 0) {
        peer.peer.checkOpen() catch |err| return switch (err) {
            error.WouldBlock => if (closed)
                failExchange(payload, peer, GLOWCAP_ERR_CLOSED, error.Closed)
            else
                null,
            error.Closed => failExchange(payload, peer, GLOWCAP_ERR_CLOSED, err),
            error.Failed => failExchange(payload, peer, GLOWCAP_ERR_IO, err),
        };
        exchange.state = .open;
        return switch (ownership.Exchange.role(exchange.id)) {
            .dial => .{ .subject = exchange.id, .events = c.multiplexed_transport.GLOWCAP_MULTIPLEXED_EV_CONNECT },
            .accept => readyAccept(payload, peer),
        };
    }
    return null;
}

fn readyAccept(payload: *NetlayerPayload, peer: *PeerPayload) c.GlowcapMultiplexedReadyEvent {
    const listener = &payload.listener.?;
    listener.ready.pushBackAssumeCapacity(peer);
    return .{ .subject = listener.route_id, .events = c.multiplexed_transport.GLOWCAP_MULTIPLEXED_EV_ACCEPT };
}

/// A dial keeps its cause and reports a connect record for `finish_connect`.
/// An accept has no driver record to carry a cause, so it ends at once.
fn failExchange(payload: *NetlayerPayload, peer: *PeerPayload, code: i32, err: anyerror) ?c.GlowcapMultiplexedReadyEvent {
    const exchange = &peer.exchange.?;
    switch (ownership.Exchange.role(exchange.id)) {
        .dial => {
            exchange.state = .failed;
            if (c.transport_provider.providerFailureEmpty(peer.failure))
                c.transport_provider.setProviderFailure(&peer.failure, code, err);
            return .{ .subject = exchange.id, .events = c.multiplexed_transport.GLOWCAP_MULTIPLEXED_EV_CONNECT };
        },
        .accept => {
            // The provider lease pins the netlayer, so this release frees the
            // peer alone and cannot fail.
            std.debug.assert(retire(payload, peer, .announced) == null);
            return null;
        },
    }
}

fn pumpCandidates(payload: *NetlayerPayload, peer: *PeerPayload) (webrtc.SignalError || error{SignalingRefused})!void {
    var buf: [webrtc.max_ice_candidate_bytes]u8 = undefined;
    var len: usize = 0;
    while (try peer.peer.nextLocalCandidate(&buf, &len)) |ice| {
        const signaling = payload.signaling;
        if (signaling.send_candidate.?(signaling.ctx, peer.exchange.?.id, ice.ptr, ice.len) != 0) return error.SignalingRefused;
    }
}

pub fn exchangePeer(payload: *NetlayerPayload, exchange: u64, operation: []const u8) ?*PeerPayload {
    const peer = switch (ownership.Exchange.role(exchange)) {
        .dial => payload.dials.get(exchange),
        .accept => payload.accepts.get(exchange),
    };
    return peer orelse {
        setLastError("webrtc {s}: no exchange {d} is in progress", .{ operation, exchange });
        return null;
    };
}

/// The `exchange` while it still takes signaling: one that was given up or
/// has failed is past it, and a late answer or candidate has no effect.
fn signalingPeer(payload: *NetlayerPayload, exchange: u64, operation: []const u8) ?*PeerPayload {
    const peer = exchangePeer(payload, exchange, operation) orelse return null;
    return switch (peer.exchange.?.state) {
        .signaling, .open => peer,
        .refused, .failed => {
            setLastError("webrtc {s}: exchange {d} is past signaling", .{ operation, exchange });
            return null;
        },
    };
}

// The sidecar already closed the peer and queued its terminal record.
// If the driver already has a connect or accept record, that existing
// record must instead deliver the failure when the driver claims it.
fn signalTimeout(peer: *PeerPayload) i32 {
    const exchange = &peer.exchange.?;
    exchange.state = if (exchange.state == .open) .failed else .refused;
    c.transport_provider.setProviderFailure(&peer.failure, c.GLOWCAP_ERR_TIMEOUT, error.SignalTimeout);
    return peer_signaling.signalTimeout();
}

/// Hand the far peer's SDP answer to the dial `exchange`. Call it on the
/// thread that steps the driver. `GLOWCAP_ERR_INVALID_ARGUMENT` with no
/// effect when no such dial is in progress, which a late answer after `done`
/// or after `fail_exchange` earns too, and when the exchange is an accept,
/// whose answer this netlayer produced itself. `GLOWCAP_ERR_CLOSED` when the
/// peer closed first and `GLOWCAP_ERR_TIMEOUT` when the step expired, each of
/// which ends the exchange through `done`. `GLOWCAP_ERR_IO` when the WebRTC
/// library refuses the text, which leaves the exchange running until
/// `fail_exchange` or its deadline.
pub export fn glowcap_webrtc_netlayer_provide_answer(
    netlayer: ?*GlowcapWebrtcNetlayer,
    exchange: u64,
    sdp: ?[*]const u8,
    sdp_len: usize,
) i32 {
    c.lastErrorClear();
    const payload = ownership.netlayerFromOpaque(netlayer) orelse return GLOWCAP_ERR_NULL_POINTER;
    const peer = signalingPeer(payload, exchange, "provide_answer") orelse return GLOWCAP_ERR_INVALID_ARGUMENT;
    if (ownership.Exchange.role(exchange) == .accept) {
        setLastError("webrtc provide_answer: exchange {d} is an accept, whose answer this netlayer sent", .{exchange});
        return GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    const bytes = peer_signaling.signalInput(sdp, sdp_len) catch |err| return peer_signaling.signalInputError(err, "provide_answer", "SDP answer");
    peer.peer.setRemoteAnswer(bytes) catch |err| return switch (err) {
        error.Closed => peer_signaling.peerClosed(),
        error.SignalTimeout => signalTimeout(peer),
        error.SignalTooLarge => peer_signaling.signalOutputTooLarge("provide_answer", "SDP answer"),
        else => peer_signaling.ioError("provide_answer: the WebRTC library refused the answer"),
    };
    return GLOWCAP_OK;
}

/// Give up on the `exchange` because the application's signaling failed: the
/// far peer is unreachable, refused, or the channel carrying the offer or
/// answer broke. A dial fails with `GLOWCAP_ERR_IO` and the cause
/// `SignalingFailed` at the driver's next step instead of waiting for its
/// handshake deadline, and the driver does not dial again
/// (`provider_failure.zig`). An accept ends quietly with `done`. The real error
/// stays with the application, which saw it first. Same thread as
/// `provide_answer`, and never from inside a signaling callback: a callback
/// that cannot carry its text returns nonzero instead.
/// `GLOWCAP_ERR_INVALID_ARGUMENT` with no effect when no such exchange is in
/// progress, or when its channel has already opened.
pub export fn glowcap_webrtc_netlayer_fail_exchange(netlayer: ?*GlowcapWebrtcNetlayer, exchange: u64) i32 {
    c.lastErrorClear();
    const payload = ownership.netlayerFromOpaque(netlayer) orelse return GLOWCAP_ERR_NULL_POINTER;
    const peer = exchangePeer(payload, exchange, "fail_exchange") orelse return GLOWCAP_ERR_INVALID_ARGUMENT;
    switch (peer.exchange.?.state) {
        .signaling => {},
        .refused, .failed => return GLOWCAP_OK,
        .open => {
            setLastError("webrtc fail_exchange: exchange {d} has already opened its channel", .{exchange});
            return GLOWCAP_ERR_INVALID_ARGUMENT;
        },
    }
    refuseSignaling(peer, error.SignalingFailed);
    return GLOWCAP_OK;
}

fn refuseSignaling(peer: *PeerPayload, cause: anyerror) void {
    peer.exchange.?.state = .refused;
    c.transport_provider.setProviderFailure(&peer.failure, GLOWCAP_ERR_IO, cause);
    // Close publishes a terminal record unless the sidecar already did.
    peer.peer.close();
}

/// Hand one of the far peer's ICE candidates, as the JSON it produced, to
/// the `exchange`. Same thread and same refusals as `provide_answer`, for a
/// dial or an accept. A candidate that arrives before the answer waits and
/// is added with it, and one the WebRTC library refuses then is dropped
/// without failing the answer.
pub export fn glowcap_webrtc_netlayer_provide_candidate(
    netlayer: ?*GlowcapWebrtcNetlayer,
    exchange: u64,
    ice: ?[*]const u8,
    ice_len: usize,
) i32 {
    c.lastErrorClear();
    const payload = ownership.netlayerFromOpaque(netlayer) orelse return GLOWCAP_ERR_NULL_POINTER;
    const peer = signalingPeer(payload, exchange, "provide_candidate") orelse return GLOWCAP_ERR_INVALID_ARGUMENT;
    const bytes = peer_signaling.candidateInput(ice, ice_len) catch |err| return peer_signaling.candidateInputError(err, "provide_candidate", "ICE candidate");
    peer.peer.addRemoteCandidate(bytes) catch |err| return switch (err) {
        error.Closed => peer_signaling.peerClosed(),
        error.SignalTimeout => signalTimeout(peer),
        error.SignalTooLarge => peer_signaling.candidateOutputTooLarge("provide_candidate", "ICE candidate"),
        else => peer_signaling.ioError("provide_candidate: the WebRTC library refused the candidate"),
    };
    return GLOWCAP_OK;
}
