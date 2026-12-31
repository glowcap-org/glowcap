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
const frames = @import("../memory/frames.zig");
const waits = @import("../memory/waits.zig");
const memory_limits = @import("../memory/limits.zig");
const HostFailure = @import("../failure.zig").HostFailure;

const Host = host_mod.Host;
const HostSession = session_wire.HostSession;

/// Feed one inbound frame the embedder read from its own transport (borrowed
/// for the call): dispatch what it surfaces into the vat (the before-serve hook
/// claims withdraw resolves and auto-redeems gives, and settle listeners fire
/// inside this call), then pump the node actions the dispatch queued and encode
/// every touched session's outbound. On a dispatch failure the peer projects a
/// typed `op:abort` onto the outbound queue. The flush action is still queued
/// so the embedder writes it before closing the transport.
pub fn feed(self: *Host, session: *HostSession, frame: foundation.FrameView) !void {
    return waits.noting(session, feedFrame(self, session, frame));
}

fn feedFrame(self: *Host, session: *HostSession, frame: foundation.FrameView) !void {
    try admitFeed(self, session);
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
fn admitFeed(self: *Host, session: *HostSession) !void {
    try checkServesInput(self, session);
    // A sealed session's wire is the sealed byte stream; a whole plaintext
    // frame fed around the channel would bypass what the channel proves, so it
    // is refused rather than admitted unsealed.
    if (session.sealed != null) return error.SealedSessionBytesOnly;
    try self.checkOutboundAdmission(session);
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
    return waits.noting(session, feedStream(self, session, bytes));
}

/// `feedBytes` for the Host's own resume of a sealed session's staged
/// records, which is no try of its caller's.
pub fn feedStream(self: *Host, session: *HostSession, bytes: []const u8) !void {
    try checkServesInput(self, session);
    try self.checkOutboundAdmission(session);
    // A retry can finish gathering this chunk without finishing a frame.
    // An empty poll that moved nothing cannot end a caller's wait.
    const offered = bytes.len != 0 or (session.room.wait.input != .none and session.inboundResumable());
    if (session.sealed) |channel| {
        try feedSealedBytes(self, session, channel, bytes);
    } else {
        try feedPlainBytes(self, session, bytes);
    }
    if (session.room.wait.input != .none and offered and !session.owesInput()) session.bufferMade(.input);
}

fn feedPlainBytes(self: *Host, session: *HostSession, bytes: []const u8) !void {
    if (bytes.len == 0 and !session.feed_tail.isActive()) return;
    const was_open = session.served.port.peer.sessionIsOpen();
    host_pump.dispatchUnderLatch(self, session, struct {
        gpa: std.mem.Allocator,
        c: *HostSession,
        bytes: []const u8,
        was_open: bool,
        pub fn call(s: @This()) !void {
            defer stream_feed.forgetBorrowedFront(s.c);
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
    return waits.noting(session, switch (session.wire.framing) {
        .byte_stream => feedStream(self, session, packet),
        .message => feedMessagePacket(self, session, packet),
    });
}

fn feedMessagePacket(self: *Host, session: *HostSession, packet: []const u8) !void {
    try admitFeed(self, session);
    try dispatchFed(self, session, struct {
        c: *HostSession,
        packet: []const u8,
        pub fn call(s: @This()) !void {
            const peer = s.c.served.port.peer;
            // The Peer owns the refusal when the codec has no frame shape.
            const shape = engine.frameShape(peer.inboundCodec()) orelse return peer.recvPacket(s.packet);
            try frames.receive(s.c, .{ .bytes = s.packet, .shape = shape }, null);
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
    // Even a partial record can leave a plaintext buffer to trim.
    defer if (self.memory_state.wait == .measuring) {
        waits.checkBuffers(session);
    };
    const was_open = session.served.port.peer.sessionIsOpen();
    host_pump.dispatchUnderLatch(self, session, struct {
        host: *Host,
        c: *HostSession,
        channel: *sealed.SealedChannel,
        bytes: []const u8,
        was_open: bool,
        /// Room `call` took to park in, given back by the park that uses it.
        park_room: *[]u8 = undefined,

        /// Own the unread suffix, or retire the session when it cannot be
        /// owned: replaying ciphertext would advance the receive nonce twice.
        fn parkSuffix(s: @This(), consumed: usize) !void {
            const suffix = s.bytes[consumed..];
            if (suffix.len == 0) return;
            // The room kept for this goes back first, and the park takes it.
            s.host.allocator.free(s.park_room.*);
            s.park_room.* = &.{};
            const parked = parked: {
                const freeing = memory_limits.freeingWhileRefusing(s.host);
                defer freeing.end();
                break :parked s.channel.park(s.host.allocator, suffix);
            };
            parked catch |err| {
                host_pump.retireSealedSession(s.host, s.c, err);
                return err;
            };
        }

        pub fn call(s: @This()) !void {
            const gpa = s.host.allocator;
            // A record once opened cannot be given back to the caller, so
            // the bytes behind it must be owned when the session pauses.
            // Near the limit, the room to own them is taken before anything
            // is opened, and a Host without it refuses the whole chunk.
            var park_room: []u8 = &.{};
            defer gpa.free(park_room);
            const to_park = s.channel.parkingBytes(s.bytes.len);
            if (to_park != 0 and memory_limits.mayRefuseWithin(s.host, to_park)) {
                const freeing = memory_limits.freeingWhileRefusing(s.host);
                defer freeing.end();
                park_room = try gpa.alloc(u8, to_park);
            }
            var feeding = s;
            feeding.park_room = &park_room;
            return feeding.feed();
        }

        fn feed(s: @This()) !void {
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
                        // A record held for memory before this call took
                        // none of its bytes, so they stay the caller's to
                        // feed again and the held session keeps no more.
                        if (err == error.OutOfMemory and consumed == 0) return err;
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

                // What a record is shows only once it is open, so while the
                // memory limit refuses new work the channel stages and opens
                // in the room above the hard limit. A release could not be
                // read there otherwise.
                const freeing = memory_limits.freeingWhileRefusing(s.host);
                const ingested = s.channel.ingest(gpa, s.bytes[consumed..]);
                freeing.end();
                const step = ingested catch |err| {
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
