//! Inbound admission and Host-latched dispatch for a byte-fed session.
//!
//! Stream delimiting and retained-tail ownership stay in `stream_feed.zig`.
//! This internal leaf supplies the supported Host ingress verbs
//! through direct aliases in `host.zig`.

const std = @import("std");

const foundation = @import("foundation");
const sealed = @import("sealed");
const engine = @import("engine");

const host_mod = @import("../../host.zig");
const session_wire = @import("../session.zig");
const stream_feed = @import("stream_feed.zig");
const host_pump = @import("../pump.zig");
const HostFailure = @import("../failure.zig").HostFailure;

const Host = host_mod.Host;
const HostError = host_mod.HostError;
const HostSession = session_wire.HostSession;

/// Feed one inbound frame the embedder read from its own transport (borrowed
/// for the call): dispatch what it surfaces into the vat (the before-serve hook
/// claims withdraw resolves and auto-redeems gives, and settle listeners fire
/// inside this call), then pump the node actions the dispatch queued and encode
/// every touched session's outbound. On a dispatch failure the peer projects a
/// typed `op:abort` onto the outbound queue. The flush action is still queued
/// so the embedder writes it before closing the transport.
pub fn feed(self: *Host, session: *HostSession, frame: foundation.FrameView) !void {
    try admitFeed(self, session, frame.bytes.len);
    defer settleInput(self);
    try dispatchFed(self, session, struct {
        c: *HostSession,
        f: foundation.FrameView,
        pub fn call(s: @This()) !void {
            try stream_feed.feedBorrowedCommitted(s.c, s.f);
        }
    }{ .c = session, .f = frame });
}

/// Refuse input for a session that has ended, with `SessionCondemned` however
/// it did. One that refused a frame has ended too, before its embedder reports
/// the transport. The refusal takes no input and records nothing, so the caller
/// drops what it read and the end the session reports stands. A call from the
/// wrong thread or inside a callback is refused before the session is read.
pub fn checkServesInput(self: *Host, session: *HostSession) !void {
    try self.refuseReentry();
    try self.checkSession(session);
    if (session.sessionClosed()) return error.SessionCondemned;
}

/// The preflight every fed frame passes, and the only retryable refusal.
fn admitFeed(self: *Host, session: *HostSession, bytes: usize) !void {
    try checkServesInput(self, session);
    // A sealed session's wire is the sealed byte stream; a whole plaintext
    // frame fed around the channel would bypass what the channel proves, so it
    // is refused rather than admitted unsealed.
    if (session.sealed != null) return error.SealedSessionBytesOnly;
    try self.checkOutboundAdmission(session);
    try reserveInput(self, bytes);
}

/// Ask the Host's memory limit before input is read, which is where a
/// session is held back. The request is the input's size up to one frame,
/// and what the input goes on to allocate draws it down. A byte-fed Host
/// finishes the work it starts inside the call that fed it, so between calls
/// every byte it holds is held at rest. It therefore reports itself drained
/// before it refuses, and input is refused only while the Host holds its soft
/// limit or more. The refusal takes nothing, so the same input feeds again.
fn reserveInput(self: *Host, bytes: usize) error{OutOfMemory}!void {
    const memory = self.opts.memory orelse return;
    const request = @min(bytes, self.opts.limits.max_frame_bytes);
    if (memory.reserve(request) != .yes) {
        memory.limiter.reportDrained();
        if (memory.reserve(request) != .yes) return error.OutOfMemory;
    }
    memory.limiter.reportFreeable();
}

/// Give back what the input reserved and did not allocate.
fn settleInput(self: *Host) void {
    if (self.opts.memory) |memory| memory.settle();
}

/// Dispatch one admitted frame under the latch and settle what dispatch can
/// refuse once it has started.
fn dispatchFed(self: *Host, session: *HostSession, body: anytype) !void {
    host_pump.dispatchUnderLatch(self, session, body) catch |err| return settleStartedDispatch(self, session, err);
}

/// Settle what a dispatch can refuse once it has started. A serve that lost
/// its event under memory pressure condemns the session: `Served` already
/// removed the event, so retrying the frame would replay protocol authority.
/// So does a stream suffix the tail could not retain after a frame of the same
/// call dispatched: the stream position is gone, so a retry would repeat bytes.
/// A capacity refusal reported after dispatch starts is a consumed frame, so it
/// is never the caller's to retry: only preflight answers in the category that
/// says the frame was not taken. Outbound pressure that left the Peer open
/// retained the remaining work. Any other such refusal ends the session with
/// itself as the recorded cause, and its close action follows.
fn settleStartedDispatch(self: *Host, session: *HostSession, err: anytype) @TypeOf(err)!void {
    if (err == error.EventServeOutOfMemory) {
        host_pump.condemnExhausted(self, session, err, "event serve failed under memory pressure");
        return;
    }
    if (err == error.StreamTailOutOfMemory) {
        host_pump.condemnExhausted(self, session, err, "stream input could not be retained under memory pressure");
        return;
    }
    if (HostFailure.classify(err) != .would_block) return err;
    if (err != error.OutboundBackpressure or session.sessionClosed()) host_pump.endSession(self, session, err);
}

/// Feed raw bytes from a byte-stream transport. Each bare codec frame must be
/// wrapped as one canonical Syrup byte string (`length:body`). This method owns
/// split prefixes/bodies, coalesced outer frames, the bounded tail, and the
/// handshake pause. Whole frames parse in place from the borrowed chunk, and
/// the tail keeps the front of an incomplete frame or the bytes behind a pause.
/// A retryable `OutOfMemory` means nothing from the chunk dispatched, so the
/// same chunk feeds again. A suffix the tail cannot retain after a frame
/// dispatched retires the session with a resource-exhausted verdict and returns
/// success. Whole-frame callers continue to use `feed`.
/// Intrinsically message-framed transports do not add this envelope.
pub fn feedBytes(self: *Host, session: *HostSession, bytes: []const u8) !void {
    try checkServesInput(self, session);
    try self.checkOutboundAdmission(session);
    try reserveInput(self, bytes.len);
    defer settleInput(self);
    if (session.sealed) |channel| return feedSealedBytes(self, session, channel, bytes);
    if (bytes.len == 0 and !session.feed_tail.isActive()) return;
    const was_open = session.served.port.peer.sessionIsOpen();
    host_pump.dispatchUnderLatch(self, session, struct {
        gpa: std.mem.Allocator,
        c: *HostSession,
        bytes: []const u8,
        was_open: bool,
        pub fn call(s: @This()) !void {
            try stream_feed.feedStreamChunk(s.gpa, s.c, s.bytes, s.was_open);
        }
    }{ .gpa = self.allocator, .c = session, .bytes = bytes, .was_open = was_open }) catch |err|
        return settleStartedDispatch(self, session, err);
}

/// Feed one packet from the transport shape this session was minted with.
/// Byte-stream packets are arbitrary chunks carrying ADR-0012's outer envelope.
/// Message-framed packets are exactly one bare codec frame. The transport
/// profile, not the binding or adapter language, owns that distinction.
pub fn feedTransportPacket(self: *Host, session: *HostSession, packet: []const u8) !void {
    return switch (session.wire_framing) {
        .byte_stream => self.feedBytes(session, packet),
        .message => feedMessagePacket(self, session, packet),
    };
}

fn feedMessagePacket(self: *Host, session: *HostSession, packet: []const u8) !void {
    try admitFeed(self, session, packet.len);
    defer settleInput(self);
    try dispatchFed(self, session, struct {
        c: *HostSession,
        packet: []const u8,
        pub fn call(s: @This()) !void {
            try s.c.served.port.peer.recvPacket(s.packet);
        }
    }{ .c = session, .packet = packet });
}

/// The sealed arm of `feedBytes` (ADR-0041): stage the wire bytes on the
/// channel, then consume whole handshake messages and records. Handshake
/// completion binds the channel's verified remote before any plaintext is fed,
/// each opened record's plaintext runs the same tail-and-parse the unsealed arm
/// runs, and a produced handshake reply marks the session dirty so the embedder
/// is woken to write it. A channel refusal condemns the session without an
/// abort echo and surfaces to the caller. At the opening hello the pause
/// boundary holds: remaining ciphertext stays staged and
/// `HostSession.resumeFeed` resumes it. Allocation pressure returns the caller's
/// slice only while none of it was consumed. Once a record from it has opened,
/// the receive nonce has moved, so the host owns the unread suffix the same way.
fn feedSealedBytes(self: *Host, session: *HostSession, channel: *sealed.SealedChannel, bytes: []const u8) !void {
    if (bytes.len == 0 and !session.feed_tail.isActive() and !channel.hasStagedInbound()) return;
    const was_open = session.served.port.peer.sessionIsOpen();
    host_pump.dispatchUnderLatch(self, session, struct {
        host: *Host,
        c: *HostSession,
        channel: *sealed.SealedChannel,
        bytes: []const u8,
        was_open: bool,

        /// Own the unread suffix, or retire the session when it cannot be
        /// owned: replaying ciphertext would advance the receive nonce twice.
        fn parkSuffix(s: @This(), consumed: usize) !void {
            s.channel.park(s.host.allocator, s.bytes[consumed..]) catch |err| {
                host_pump.retireSealedSession(s.host, s.c, err);
                return err;
            };
        }

        pub fn call(s: @This()) !void {
            const gpa = s.host.allocator;
            var consumed: usize = 0;
            while (true) {
                if (s.channel.pendingPlaintext()) |plain| {
                    stream_feed.feedStreamChunk(gpa, s.c, plain, s.was_open) catch |err| {
                        if (!stream_feed.retryablePressure(s.c, err)) {
                            // No retry can consume this borrow. End it even
                            // when the embedder keeps the failed session.
                            s.channel.releasePlaintext();
                            return err;
                        }
                        // The Noise record is already authoritative. Keep
                        // its plaintext borrow and own the unread wire
                        // suffix before reporting or retrying upper-layer
                        // pressure.
                        try s.parkSuffix(consumed);
                        host_pump.scheduleFeedResume(s.host, s.c);
                        return;
                    };
                    s.channel.releasePlaintext();
                    // The record ended the session, so the ciphertext behind
                    // it is dropped unopened.
                    if (!s.c.canServeInput()) break;
                    // The opening hello is the pause boundary, as on the
                    // unsealed arm. Own later ciphertext before the caller's
                    // borrowed receive buffer expires.
                    if (!s.was_open and s.c.served.port.peer.sessionIsOpen()) {
                        try s.parkSuffix(consumed);
                        break;
                    }
                    // A record's frames may have brought the session to its
                    // waterline, where the unsealed arm stops between frames.
                    // Stop between records too, and own the ciphertext the
                    // next relief resumes.
                    if (s.c.outboundAtWaterline()) {
                        try s.parkSuffix(consumed);
                        host_pump.scheduleFeedResume(s.host, s.c);
                        break;
                    }
                    continue;
                }

                const step = s.channel.ingest(gpa, s.bytes[consumed..]) catch |err| {
                    // The channel retired itself for anything but
                    // allocation pressure, which consumes none of this
                    // call's bytes. The slice is the caller's to retry only
                    // while no record in it has opened.
                    if (err != error.OutOfMemory) {
                        host_pump.retireSealedSession(s.host, s.c, err);
                        return err;
                    }
                    if (consumed == 0) return err;
                    try s.parkSuffix(consumed);
                    host_pump.scheduleFeedResume(s.host, s.c);
                    return;
                };
                consumed += step.consumed;
                switch (step.event) {
                    .need_input => break,
                    .handshake => continue,
                    .completed => s.c.served.port.peer.bindVerifiedSealedChannel(s.channel.remoteName().?),
                    .plaintext => continue,
                }
            }
            if (s.channel.hasPendingWire()) host_pump.markDirty(s.host, s.c.peer_handle);
        }
    }{ .host = self, .c = session, .channel = channel, .bytes = bytes, .was_open = was_open }) catch |err|
        return settleStartedDispatch(self, session, err);
}

/// Serve one already-polled event under the host. This is the per-event verb
/// for an embedder loop that polls its sessions' peers itself (a completion
/// loop's serve hook). Shares the `feed`/`feedBytes` latch and committed
/// tail: the crossed-hellos hook and the resolve interceptor run, settle
/// listeners fire under the callback latch, and the node pump runs at the
/// unwind.
///
/// The batch subtlety: the unwind's pump (`drainWork`, then
/// `Served.driveFed`) polls and serves every event *still queued* on this
/// session's peer, so a loop's per-event hook typically fires once per inbound
/// batch, and its own `pollEvent` loop then finds null. That loses nothing:
/// every event is served through the one `Served.serveEvent` spine either way.
///
/// This verb, not a raw `session.served.serveEvent`, is the embedder's
/// entry: the raw call would run settle listeners un-latched (a listener's
/// nested verb could re-enter the host mid-dispatch) and would skip the
/// node pump that turns a served reply into a give.
pub fn serveEvent(self: *Host, session: *HostSession, event: *engine.Event) !void {
    // Refused before the event is touched, so the catch below only ever
    // judges a serve that started.
    try self.refuseReentry();
    try self.checkSession(session);
    try self.checkOutboundAdmission(session);
    host_pump.dispatchUnderLatch(self, session, struct {
        c: *HostSession,
        e: *engine.Event,
        pub fn call(s: @This()) !void {
            try s.c.served.serveEvent(&s.c.host.vat, s.e);
        }
    }{ .c = session, .e = event }) catch |err| {
        if (err == error.OutOfMemory) {
            // The caller already transferred this event with `pollEvent`;
            // there is no safe replay after a hook or Port may have
            // committed before allocation failed.
            host_pump.condemnExhausted(self, session, err, "event serve failed under memory pressure");
            return;
        }
        // The caller already removed this event from the Peer. Never make
        // an applied event look retryable merely because its resulting
        // outbound work crossed the waterline.
        if (err == error.OutboundBackpressure) return;
        // The Peer fails as a driven session's does in the drain.
        host_pump.peerFailed(session, err);
        return err;
    };
}
