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
const host_memory = @import("../memory.zig");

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
pub fn feedBorrowedCommitted(session: *HostSession, frame: foundation.FrameView) !void {
    if (try recvUnderLimit(session, frame, false, null) == .held) return error.OutOfMemory;
    return driveCommitted(session);
}

/// One whole packet from a message-framed transport, under the same rule.
pub fn recvPacketUnderLimit(session: *HostSession, packet: []const u8) !void {
    const peer = session.served.port.peer;
    // A codec without a frame shape is the Peer's refusal to project.
    const shape = engine.frameShape(peer.inboundCodec()) orelse return peer.recvPacket(packet);
    if (try recvUnderLimit(session, .{ .bytes = packet, .shape = shape }, false, null) == .held) return error.OutOfMemory;
}

/// Apply one borrowed frame under the Host's memory limit. While the limit
/// refuses new work the frame is sorted where it lies, before any copy:
///
/// - A frame that gives memory back is applied, and applying it may allocate
///   above the hard limit.
/// - The answer to one of this Host's own calls is applied as started work,
///   up to the hard limit.
/// - A call from a session that holds no more than its floor
///   (`host_memory.underFloor`) is read when its copy and a reply as large
///   as a frame fit under the hard limit, so a quiet session is served
///   while another fills the Host. Bytes its caller lends behind it have
///   their room already (`reserveBehind`), so they count.
/// - Any other frame is `.held` with nothing recorded, and its caller
///   refuses `error.OutOfMemory`, the refusal a feed already retries.
///
/// `started` says the Host began keeping this frame's bytes while it refused
/// nothing (`HostSession.room`). Such a frame is started work, read up to
/// the hard limit. Without that a frame gathered from pieces could be what
/// holds the Host at its soft limit and so hold itself. A caller that
/// gives the frame's gathered bytes back before it drives passes how many
/// as `frees`. The frame is then read only when its copy and a reply as
/// large as a frame fit under the hard limit with those bytes gone
/// (`host_memory.servingFits`). Otherwise it refuses `error.OutOfMemory`
/// with nothing recorded, as a failed copy does, so the call waits and
/// does not end its session by starting. A frame served from bytes the
/// Host keeps behind a pause has no such check, because those bytes stay.
///
/// A session's frames keep their order, so a release behind a held frame
/// waits with it.
fn recvUnderLimit(session: *HostSession, frame: foundation.FrameView, started: bool, frees: ?usize) !enum { applied, held } {
    const peer = session.served.port.peer;
    const freeing: foundation.pressure.Allocator.Freeing = if (host_memory.refusing(session.host)) |memory| switch (peer.classifyInbound(frame)) {
        .request => request: {
            if (started) {
                const gives = frees orelse break :request .none;
                if (!host_memory.servingFits(memory, peer.limits().max_frame_bytes, frame.bytes.len, gives)) return error.OutOfMemory;
            } else if (!host_memory.underFloor(session) or
                !host_memory.servingFits(memory, peer.limits().max_frame_bytes, frame.bytes.len, frees orelse 0))
            {
                return .held;
            }
            break :request .none;
        },
        .answer => .none,
        .gives_room_back => memory.beginFreeing(),
    } else .none;
    defer freeing.end();
    try peer.recvBorrowed(frame);
    // A frame was read, so no input of this session waits for memory. A
    // frame refused behind it is marked by its own refusal.
    session.room.waited = .no;
    session.room.awaits_room = false;
    return .applied;
}

/// Whether the next frame of the stream was held as new work and the limit
/// still refuses, so offering it again changes nothing. A feed is then
/// refused before the frame is read again and before any byte is copied.
/// A session under its floor is asked again, because its frame is read as
/// soon as it fits under the hard limit.
/// A closed session's frames are refused by the ordinary path.
pub fn frontStaysHeld(session: *const HostSession) bool {
    return session.room.front_held and host_memory.refusing(session.host) != null and
        !session.served.port.peer.sessionIsClosed() and !host_memory.underFloor(session);
}

/// Forget the verdict on a held frame of an unsealed stream when the tail
/// kept none of its bytes. A refusal that kept nothing recorded nothing, so
/// the caller may feed anything next.
pub fn forgetBorrowedFront(session: *HostSession) void {
    if (!session.feed_tail.isActive()) session.room.front_held = false;
}

/// Whether `bytes` are the front of one frame that is not whole yet.
fn isCutFrame(session: *const HostSession, bytes: []const u8) bool {
    return bytes.len != 0 and foundation.stream_framing.parsePrefix(bytes, session.served.port.peer.limits().max_frame_bytes) == .incomplete;
}

/// Whether the limit refuses nothing, read before a feed keeps bytes. A
/// frame the session is gathering alone then is started work, even when the
/// bytes kept are what bring the Host to its soft limit.
fn hasRoom(session: *const HostSession) bool {
    return host_memory.refusing(session.host) == null;
}

/// The stretch of freeing work that keeping these bytes is, when the limit
/// refuses new work and the bytes begin a frame that gives memory back, read
/// from the front of the frame (`engine.headGivesRoomBack`). Keeping them may
/// then allocate above the hard limit, so a release that arrives in pieces is
/// still gathered. Bytes too few to say are kept the same way, and they are
/// fewer than `engine.head_bytes` and a length prefix for each session.
fn gatheringRelease(session: *HostSession, parts: []const []const u8) foundation.pressure.Allocator.Freeing {
    const memory = host_memory.refusing(session.host) orelse return .none;
    const peer = session.served.port.peer;
    var buffer: [engine.head_bytes]u8 = undefined;
    const head = foundation.stream_framing.firstBodyHead(parts, peer.limits().max_frame_bytes, &buffer);
    return if (engine.headGivesRoomBack(peer.inboundCodec(), head) orelse true) memory.beginFreeing() else .none;
}

fn driveCommitted(session: *HostSession) !void {
    // The drive runs started work of any kind, so it never has the room
    // above the hard limit that serving a release was given.
    if (session.host.memory) |memory| std.debug.assert(!memory.freeing);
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
    if (frontStaysHeld(session)) return error.OutOfMemory;
    if (!tail.isActive()) return feedBorrowed(gpa, session, bytes, was_open, false);
    const peer = session.served.port.peer;
    const mark = tail.len;
    const room = hasRoom(session);
    const completed = completed: {
        const freeing = gatheringRelease(session, &.{ tail.bytes(), bytes });
        defer freeing.end();
        break :completed try foundation.stream_framing.completeFirstFrame(tail, gpa, bytes, peer.limits().max_frame_bytes);
    };
    switch (completed) {
        .waiting => {
            // No whole frame is kept, so none is held.
            session.room.front_held = false;
            if (room) session.room.front_started = true;
        },
        .frame => |frame| {
            const held = tail.bytes();
            const offset = @intFromPtr(frame.body.ptr) -% @intFromPtr(held.ptr);
            const kept = reserveBehind(gpa, session, &.{ held, bytes }, bytes.len - frame.used) catch |err| {
                tail.truncate(mark);
                return err;
            };
            // Growing the tail moves a body that lies in it.
            const body = if (offset < held.len) tail.bytes()[offset..][0..frame.body.len] else frame.body;
            // The frame's own allocation is the one refusal here that leaves
            // the session open, and it commits nothing. The copy keeps no
            // borrow, so the gathered bytes go before the frame is served
            // and serving never holds them beside its reply, unless their
            // room is kept for the bytes behind the frame. A Host that
            // refuses new work keeps none of the tail's capacity otherwise.
            const retain = if (kept) tail.buf.len else tailRetain(session);
            recvBody(session, body, session.room.front_started or room, tail.buf.len -| retain) catch |err| {
                tail.truncate(mark);
                return err;
            };
            tail.consume(gpa, tail.len, retain);
            session.room.front_started = false;
            try driveCommitted(session);
            return feedBorrowed(gpa, session, bytes[frame.used..], was_open, true);
        },
        .parse => |used| {
            errdefer tail.truncate(mark);
            // Only a complete, paused frame can own more input. Refuse a
            // bad prefix before copying any bytes behind it into the tail.
            if (used < bytes.len) _ = try nextFrame(session, tail.bytes());
            try tail.absorbBytes(gpa, bytes[used..]);
            // The frame the tail already held is sorted by the room there
            // was before these bytes were kept behind it.
            const parsed = try parseOuterStreamPrefix(session, tail.bytes(), was_open, false, room);
            tail.consume(gpa, parsed.consumed, steady_feed_tail_bytes);
            session.room.front_started = room and (parsed.cut or isCutFrame(session, tail.bytes()));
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
    const tail = &session.feed_tail;
    // A frame applied earlier in this call kept the room for these bytes.
    if (!committed) _ = try reserveBehind(gpa, session, &.{bytes}, behindFirstFrame(session, bytes));
    errdefer if (!tail.isActive()) tail.consume(gpa, 0, tailRetain(session));
    const parsed = try parseOuterStreamPrefix(session, bytes, was_open, committed, false);
    if (parsed.consumed == bytes.len) return tail.consume(gpa, 0, tailRetain(session));
    const suffix = bytes[parsed.consumed..];
    // A suffix held behind a pause may begin with whole frames, and
    // then it is no frame being gathered.
    const cut = parsed.cut or isCutFrame(session, suffix);
    const room = hasRoom(session);
    const freeing: foundation.pressure.Allocator.Freeing = if (cut) gatheringRelease(session, &.{suffix}) else .none;
    defer freeing.end();
    tail.absorbBytes(gpa, suffix) catch |err| {
        if (!committed and parsed.consumed == 0) return err;
        return error.StreamTailOutOfMemory;
    };
    session.room.front_started = cut and room;
    if (parsed.needs_resume) host_pump.scheduleFeedResume(session.host, session);
}

/// How much capacity a drained tail keeps. A Host that refuses new work
/// keeps none.
fn tailRetain(session: *const HostSession) usize {
    return if (host_memory.refusing(session.host) == null) steady_feed_tail_bytes else 0;
}

/// How many of `bytes` lie behind their first whole frame.
fn behindFirstFrame(session: *const HostSession, bytes: []const u8) usize {
    // A Host with no limit set keeps no room, and reads no prefix here.
    const memory = session.host.memory orelse return 0;
    if (memory.limitsNow() == null) return 0;
    return switch (foundation.stream_framing.parsePrefix(bytes, session.served.port.peer.limits().max_frame_bytes)) {
        .decoded => |decoded| bytes.len - decoded.consumed,
        else => 0,
    };
}

/// Keep room in the tail for the `behind` bytes a caller lends after the
/// frame `front` begins, before that frame is applied, and say whether any
/// was kept. Once a frame is applied the bytes behind it cannot be handed
/// back, so a Host that could not keep them would have to end the session.
/// Kept first, a refusal takes nothing and the caller feeds the same bytes
/// again. Room is kept only when the frame, a reply as large as a frame and
/// the bytes behind might not all fit under the hard limit, so a Host with
/// room pays one comparison. Behind a frame that gives memory back the room
/// comes from above the hard limit, so a release is read at any level.
fn reserveBehind(gpa: std.mem.Allocator, session: *HostSession, front: []const []const u8, behind: usize) std.mem.Allocator.Error!bool {
    if (behind == 0) return false;
    const memory = session.host.memory orelse return false;
    const limits = memory.limitsNow() orelse return false;
    const band = host_memory.memoryBandFor(session.served.port.peer.limits().max_frame_bytes);
    if (memory.allocated() +| band +| behind <= limits.hard) return false;
    const freeing = gatheringRelease(session, front);
    defer freeing.end();
    try session.feed_tail.ensureUnusedCapacityPrecise(gpa, behind);
    return true;
}

/// Delimit and dispatch complete outer Syrup byte strings from `bytes`. Each
/// body is exactly one bare codec frame. The opening hello remains the pause
/// boundary, so any following outer frames stay in the caller-owned tail.
const StreamParse = struct {
    consumed: usize,
    /// The suffix starts with a complete frame held only by local pressure,
    /// rather than an incomplete frame or the post-handshake setup boundary.
    needs_resume: bool = false,
    /// The suffix is the front of one frame that is not whole yet.
    cut: bool = false,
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

/// Apply one frame body of the stream, then drive what it committed. A frame
/// held as new work is remembered (`frontStaysHeld`).
fn dispatchBody(session: *HostSession, body: []const u8, started: bool) !void {
    try recvBody(session, body, started, null);
    return driveCommitted(session);
}

/// Apply one frame body and drive nothing. `frees` is what the caller gives
/// back before it drives, when it gives anything back.
fn recvBody(session: *HostSession, body: []const u8, started: bool, frees: ?usize) !void {
    const peer = session.served.port.peer;
    const shape = engine.frameShape(peer.inboundCodec()) orelse return refuse(peer, error.MalformedFrame);
    session.room.front_held = false;
    if (try recvUnderLimit(session, .{ .bytes = body, .shape = shape }, started, frees) == .held) {
        session.room.front_held = true;
        return error.OutOfMemory;
    }
}

/// Dispatch whole outer frames from the front of `bytes`. `committed` says a
/// frame of this same call already dispatched, so pressure on the first frame
/// here keeps the unread suffix instead of returning a retryable error. The
/// bytes behind a frame that ended the session are consumed unread, because
/// nothing can resume them. `first_started` reads the first frame as started
/// work.
fn parseOuterStreamPrefix(session: *HostSession, bytes: []const u8, was_open: bool, committed: bool, first_started: bool) !StreamParse {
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
        const outer = (try nextFrame(session, bytes[consumed..])) orelse return .{ .consumed = consumed, .cut = true };
        dispatchBody(session, outer.body, first_started and consumed == 0) catch |err| {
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
