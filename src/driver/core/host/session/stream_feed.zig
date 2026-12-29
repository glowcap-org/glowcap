//! Stream delimiting and retained-tail resumption for a byte-fed Host
//! session: outer Syrup byte strings are cut from each plaintext chunk, an
//! incomplete suffix waits in the session's `feed_tail`, and a paused tail
//! resumes as its own Host drive.
//!
//! A refusal that leaves the session open has committed nothing: it is the
//! frame's own allocation or the tail's.
//!
//! This is an internal owner. Consumers reach these verbs through `host.zig`.

const std = @import("std");

const foundation = @import("foundation");
const engine = @import("engine");

const host_mod = @import("../../host.zig");
const session_wire = @import("../session.zig");
const host_pump = @import("../pump.zig");

const Host = host_mod.Host;
const HostError = host_mod.HostError;
const HostSession = session_wire.HostSession;

/// Retained-capacity bound for a session's `feed_tail` between bursts, the
/// engine's steady-queue posture at the byte-fed tier. A burst that grew the
/// tail past this frees the excess when the tail drains, at the price of one
/// growth re-allocation when the next burst begins.
pub const steady_feed_tail_bytes: usize = 4096;

/// The Peer closes on a refusal after owned dispatch consumed its frame.
/// Only pressure on a live Peer can resume work.
pub fn retryablePressure(session: *const HostSession, err: anyerror) bool {
    return host_pump.retriesLater(err) and !session.sessionClosed();
}

/// Apply one borrowed frame, then drive the event and outbound consequences
/// that frame committed. Only receive/admission errors escape as retryable for
/// the caller's bytes. Once `recvBorrowed` succeeds, local allocator or
/// outbound pressure parks the remaining drive on the Host dirty queue instead
/// of making an applied frame look unconsumed. A drive that the end of the
/// session interrupts is no failure of its Peer.
///
/// Under a memory limit that refuses new work, only a frame that gives memory
/// back is applied, and it and the drive that serves it may allocate above
/// the hard limit. Any other frame is held and returns `error.OutOfMemory`
/// with nothing recorded, the refusal a caller already retries.
pub fn feedBorrowedCommitted(session: *HostSession, frame: foundation.FrameView) !void {
    const peer = session.served.port.peer;
    const memory = refusingMemory(session.host) orelse {
        try peer.recvBorrowed(frame);
        return driveCommitted(session);
    };
    memory.beginFreeing();
    defer memory.endFreeing();
    peer.recvBorrowedAdmitting(frame, .releases) catch |err| switch (err) {
        error.InboundHeld => return error.OutOfMemory,
        else => |refusal| return refusal,
    };
    return driveCommitted(session);
}

/// One whole packet from a message-framed transport, under the same rule.
pub fn recvPacketUnderLimit(session: *HostSession, packet: []const u8) !void {
    const peer = session.served.port.peer;
    const memory = refusingMemory(session.host) orelse return peer.recvPacket(packet);
    memory.beginFreeing();
    defer memory.endFreeing();
    peer.recvPacketAdmitting(packet, .releases) catch |err| switch (err) {
        error.InboundHeld => return error.OutOfMemory,
        else => |refusal| return refusal,
    };
}

/// The Host's memory limit while it refuses new work.
fn refusingMemory(host: *const Host) ?*foundation.pressure.Allocator {
    const memory = host.memory orelse return null;
    return if (memory.refusesNew()) memory else null;
}

fn driveCommitted(session: *HostSession) !void {
    session.served.driveFed(&session.host.vat) catch |err| {
        // tolerant: the dirty row carries the drive to a later drain.
        if (retryablePressure(session, err)) {
            host_pump.markDirty(session.host, session.peer_handle);
            return;
        }
        if (host_pump.interruptedByEnd(session, err)) return;
        if (err == error.EventServeOutOfMemory) return err;
        if (session.lifecyclePhase().condemned())
            return session.served.port.peer.recordSecondaryFailure(err);
        // The frame is authoritative and cannot be replayed, so the Peer
        // fails with the abort the table gives, if any, and closes.
        host_pump.peerFailed(session, err);
        return err;
    };
}

/// Feed one plaintext stream chunk through the tail-and-parse machinery. The
/// tail holds the front of one incomplete frame or, while dispatch is paused
/// (the opening hello, outbound pressure), every byte behind the pause. A
/// chunk arriving behind an incomplete frame gives up only the bytes that
/// complete it. Once the frame dispatches, the tail empties and the rest of the
/// chunk parses in place when nothing pauses. A paused tail absorbs the chunk
/// behind it, so order holds. An `OutOfMemory` before any frame dispatched
/// leaves the tail as it was on entry, so the caller's chunk is retryable. Once
/// a frame has dispatched, pressure retains the unread suffix in the tail and
/// schedules its resume. A suffix the tail cannot retain returns
/// `error.StreamTailOutOfMemory`, which retires the session and is never
/// retryable, because the stream position is lost with the suffix.
/// The one body both `Host.feedBytes` arms share: the unsealed verb hands it
/// the caller's bytes, the sealed arm each opened record's plaintext.
pub fn feedStreamChunk(gpa: std.mem.Allocator, session: *HostSession, bytes: []const u8, was_open: bool) !void {
    const tail = &session.feed_tail;
    if (!tail.isActive()) return feedBorrowed(gpa, session, bytes, was_open, false);
    const peer = session.served.port.peer;
    const mark = tail.len;
    switch (try foundation.stream_framing.completeFirstFrame(tail, gpa, bytes, peer.limits().max_frame_bytes)) {
        .waiting => return,
        .frame => |frame| {
            // The frame's own allocation is the one refusal here that leaves
            // the session open, and it commits nothing.
            dispatchBody(session, frame.body) catch |err| {
                tail.truncate(mark);
                return err;
            };
            tail.consume(gpa, tail.len, steady_feed_tail_bytes);
            return feedBorrowed(gpa, session, bytes[frame.used..], was_open, true);
        },
        .parse => |used| {
            errdefer tail.truncate(mark);
            // Only a complete, paused frame can own more input. Refuse a
            // bad prefix before copying any bytes behind it into the tail.
            if (used < bytes.len) _ = try nextFrame(session, tail.bytes());
            try tail.absorbBytes(gpa, bytes[used..]);
            const parsed = try parseOuterStreamPrefix(session, tail.bytes(), was_open, false);
            tail.consume(gpa, parsed.consumed, steady_feed_tail_bytes);
            if (parsed.needs_resume) host_pump.scheduleFeedResume(session.host, session);
        },
    }
}

/// Parse `bytes` in place and retain only the unread suffix in the tail.
/// `committed` says a frame of this same call already dispatched. A suffix
/// the tail cannot hold is a retryable `OutOfMemory` while nothing dispatched
/// and `StreamTailOutOfMemory` once a frame did, because the stream position
/// is lost with the suffix.
fn feedBorrowed(gpa: std.mem.Allocator, session: *HostSession, bytes: []const u8, was_open: bool, committed: bool) !void {
    const parsed = try parseOuterStreamPrefix(session, bytes, was_open, committed);
    if (parsed.consumed < bytes.len) {
        session.feed_tail.absorbBytes(gpa, bytes[parsed.consumed..]) catch |err| {
            if (!committed and parsed.consumed == 0) return err;
            return error.StreamTailOutOfMemory;
        };
        if (parsed.needs_resume) host_pump.scheduleFeedResume(session.host, session);
    }
}

/// Delimit and dispatch complete outer Syrup byte strings from `bytes`. Each
/// body is exactly one bare codec frame. The opening hello remains the pause
/// boundary, so any following outer frames stay in the caller-owned tail.
const StreamParse = struct {
    consumed: usize,
    /// The suffix starts with a complete frame held only by local pressure,
    /// rather than an incomplete frame or the post-handshake setup boundary.
    needs_resume: bool = false,
};

/// The first outer frame of `bytes`, or null while it is incomplete. A
/// malformed or oversize prefix projects its abort and returns its error.
fn nextFrame(session: *HostSession, bytes: []const u8) !?struct { body: []const u8, consumed: usize } {
    const peer = session.served.port.peer;
    switch (foundation.stream_framing.parsePrefix(bytes, peer.limits().max_frame_bytes)) {
        .incomplete => return null,
        .malformed => return refuse(peer, error.MalformedFrame),
        .too_large => return refuse(peer, error.FrameTooLarge),
        .decoded => |decoded| return .{ .body = decoded.body, .consumed = decoded.consumed },
    }
}

const Refusal = error{ MalformedFrame, FrameTooLarge };

fn refuse(peer: *engine.Peer, err: Refusal) Refusal {
    peer.failClosed(err);
    return err;
}

/// Apply one frame body, then drive what it committed.
fn dispatchBody(session: *HostSession, body: []const u8) !void {
    const peer = session.served.port.peer;
    const shape = engine.frameShape(peer.inboundCodec()) orelse return refuse(peer, error.MalformedFrame);
    try feedBorrowedCommitted(session, .{ .bytes = body, .shape = shape });
}

/// Dispatch whole outer frames from the front of `bytes`. `committed` says a
/// frame of this same call already dispatched, so pressure on the first frame
/// here keeps the unread suffix instead of returning a retryable error. The
/// bytes behind a frame that ended the session are consumed unread, because
/// nothing can resume them.
fn parseOuterStreamPrefix(session: *HostSession, bytes: []const u8, was_open: bool, committed: bool) !StreamParse {
    var consumed: usize = 0;
    while (consumed < bytes.len) {
        const dispatched = committed or consumed != 0;
        if (dispatched and !session.canServeInput()) return .{ .consumed = bytes.len };
        // The opening hello is the pause boundary: later frames wait in the
        // tail until the session's own drive resumes them.
        if (dispatched and !was_open and session.served.port.peer.sessionIsOpen()) break;
        // A prior frame in this same call may have crossed the waterline.
        // Stop before dispatching another frame. The caller retains the suffix
        // in `feed_tail`, so replay is neither required nor permitted.
        if (dispatched and session.outboundAtWaterline())
            return .{ .consumed = consumed, .needs_resume = true };
        const outer = (try nextFrame(session, bytes[consumed..])) orelse break;
        dispatchBody(session, outer.body) catch |err| {
            // A prior frame makes the call committed. If the Peer is still
            // live, the failed allocation left this frame unapplied, so the
            // core keeps the suffix for its next wake.
            if (err == error.OutOfMemory and dispatched and retryablePressure(session, err))
                return .{ .consumed = consumed, .needs_resume = true };
            return err;
        };
        consumed += outer.consumed;
    }
    return .{ .consumed = consumed };
}

/// Resume retained stream input without adding new transport bytes. This is a
/// Host drive: callbacks run under the same latch and unwind pump as an
/// ordinary feed, so bindings need no special retry rule.
pub fn resumeFeedTail(self: *Host, session: *HostSession) HostError!void {
    if (!session.flow.feed_resume_pending and !session.feed_tail.isActive()) return;
    session.flow.feed_resume_pending = false;
    if (!session.canResumeStreamInput()) return;
    const was_open = session.served.port.peer.sessionIsOpen();
    resumeDispatch(self, session, struct {
        gpa: std.mem.Allocator,
        c: *HostSession,
        was_open: bool,
        pub fn call(s: @This()) !void {
            try feedStreamChunk(s.gpa, s.c, &.{}, s.was_open);
        }
    }{ .gpa = self.allocator, .c = session, .was_open = was_open }) catch |err| {
        // Pressure on a live session moved no authority: the owned tail
        // remains the retry source.
        if (host_pump.retriesLater(err) and session.canServeInput()) session.flow.feed_resume_pending = true;
        return err;
    };
}

/// Serve the events `session` accepted before now, up to its outbound
/// waterline, as their own Host drive. An event is taken before it runs, so a
/// refusal leaves only the events behind it.
pub fn resumeEvents(self: *Host, session: *HostSession) HostError!void {
    return resumeDispatch(self, session, struct {
        c: *HostSession,
        pub fn call(s: @This()) !void {
            try s.c.served.driveFed(&s.c.host.vat);
        }
    }{ .c = session });
}

/// Run `body`, a drive of input the session already retained, and project its
/// failure. No caller owns that input, so a cause other than pressure ends the
/// session with the cause recorded. `OutOfMemory` and `OutboundBackpressure` on
/// a session that can still serve input are retryable.
fn resumeDispatch(self: *Host, session: *HostSession, body: anytype) HostError!void {
    host_pump.dispatchUnderLatch(self, session, body) catch |err| {
        // The dispatch ended the session with this cause.
        if (session.sessionClosed() and host_pump.retriesLater(err))
            return if (err == error.OutOfMemory) HostError.OutOfMemory else HostError.SessionCondemned;
        return switch (err) {
            // `dispatchUnderLatch` has already queued the next FLUSH wake.
            error.OutOfMemory => HostError.OutOfMemory,
            // The event was removed before its application turn could be
            // served, so replay would duplicate protocol authority. Fail the
            // session closed and surface the resource cause to the drainer.
            error.EventServeOutOfMemory => committed_oom: {
                host_pump.condemnExhausted(self, session, err, "retained stream dispatch failed under memory pressure");
                break :committed_oom HostError.OutOfMemory;
            },
            // Distinct from allocation pressure so a direct core consumer can
            // drain and retry according to the public Host error contract.
            error.OutboundBackpressure => session.refusePressured(),
            // Retained input has no caller left that can own an arbitrary
            // dispatch error. Preserve the concrete cause in the peer's abort
            // and terminal state. The stream projection reports that state.
            else => terminal: {
                host_pump.endSession(self, session, err);
                break :terminal HostError.SessionCondemned;
            },
        };
    };
}
