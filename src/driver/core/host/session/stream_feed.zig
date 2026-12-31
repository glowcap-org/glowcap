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
const frame_room = @import("../frame_room.zig");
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
///   while another fills the Host.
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
/// (`frame_room.servingFits`). Otherwise it refuses `error.OutOfMemory`
/// with nothing recorded, as a failed copy does, so the call waits and
/// does not end its session by starting. A frame served from bytes the
/// Host keeps behind a pause has no such check, because those bytes stay.
///
/// A session's frames keep their order, so a release behind a held frame
/// waits with it.
fn recvUnderLimit(session: *HostSession, frame: foundation.FrameView, started: bool, frees: ?usize) !enum { applied, held } {
    const sorted = try sortUnderLimit(session, frame, started, frees, .{});
    if (sorted == .held) return .held;
    try applySorted(session, frame, sorted, null);
    return .applied;
}

/// What the limit says of a frame before anything is kept for it.
const Sorted = enum { serve, gives_room_back, held };

/// A caller that lends the bytes being parsed.
const Lender = struct {
    gpa: std.mem.Allocator,
    /// The capacity the empty tail had before this call kept any room.
    idle_capacity: usize,
};

/// Room in the tail for bytes a caller lends behind a frame (`Reservation`).
const Behind = struct {
    /// Kept by an earlier frame of the same call. It is no use of the
    /// Host's yet, so no frame is held as new work for it.
    kept: usize = 0,
    /// Check placement only after reserving a separate suffix.
    reserves: bool = false,
};

/// Sort one frame under the limit and allocate nothing (`recvUnderLimit`
/// holds the rules).
fn sortUnderLimit(session: *const HostSession, frame: foundation.FrameView, started: bool, frees: ?usize, behind: Behind) error{OutOfMemory}!Sorted {
    const peer = session.served.port.peer;
    const memory = session.host.memory orelse return .serve;
    const limits = if (memory.refusesNew()) memory.limitsNow() else null;
    if (limits == null or roomForNew(session, memory, limits.?, behind.kept)) {
        // Reserving the suffix can itself cross soft. A release needs no
        // reply and can still run when the ordinary copy would not fit.
        if (behind.reserves and peer.classifyInbound(frame) == .gives_room_back) return .gives_room_back;
        return .serve;
    }
    const cap = peer.limits().max_frame_bytes;
    const begun = switch (peer.classifyInbound(frame)) {
        .gives_room_back => return .gives_room_back,
        // An answer is started work. Settling it may send as a call does.
        .answer => true,
        .request => started,
    };
    if (!begun and !host_memory.underFloor(session)) return .held;
    if (behind.reserves or (begun and frees == null)) return .serve;
    if (frame_room.servingFits(memory, cap, frame.bytes.len, frees orelse 0)) return .serve;
    if (begun) return error.OutOfMemory;
    return .held;
}

/// Apply a frame the limit sorted as one to read.
fn applySorted(session: *HostSession, frame: foundation.FrameView, sorted: Sorted, suffix: ?Reservation) !void {
    receive(session, frame, sorted, suffix) catch |err| {
        // Rollback can take use back below soft. Preserve the unmet
        // request even when each allocation would fit on its own.
        if (err == error.OutOfMemory) {
            if (suffix) |held| session.host.memory.?.refusePlacement(held.bytes, .of(u8));
        }
        return err;
    };
    // A frame was read, so no input of this session waits for memory. A
    // frame refused behind it is marked by its own refusal.
    host_memory.frameRead(session);
}

fn receive(session: *HostSession, frame: foundation.FrameView, sorted: Sorted, suffix: ?Reservation) !void {
    // A release may cross hard while reserving its suffix or copying
    // the frame itself. Both belong to the same admission.
    const freeing: foundation.pressure.Allocator.Freeing = if (sorted == .gives_room_back) session.host.memory.?.beginFreeing() else .none;
    defer freeing.end();
    if (suffix) |held| try held.reserve(session, sorted, frame.bytes.len);
    try session.served.port.peer.recvBorrowed(frame);
}

/// Whether the next frame of the stream was held as new work and the limit
/// still refuses, so offering it again changes nothing. A feed is then
/// refused before the frame is read again and before any byte is copied.
/// A session under its floor is asked again, because its frame is read as
/// soon as it fits under the hard limit.
/// A closed session's frames are refused by the ordinary path.
pub fn frontStaysHeld(session: *const HostSession) bool {
    if (!session.wire.front_held or session.served.port.peer.sessionIsClosed() or host_memory.underFloor(session)) return false;
    const memory = host_memory.refusing(session.host) orelse return false;
    const limits = memory.limitsNow() orelse return false;
    return !roomForNew(session, memory, limits, 0);
}

/// Whether a Host that refuses new work still serves a frame of it: use is
/// under the soft limit and a frame has a place, so only an allocation
/// refused earlier keeps the Host refusing. `kept` bytes are room an
/// earlier frame of the same call kept, which is no use of the Host's yet.
fn roomForNew(session: *const HostSession, memory: *const foundation.pressure.Allocator, limits: foundation.pressure.Allocator.Limits, kept: usize) bool {
    return memory.inUse() -| kept < limits.soft and memory.places(session.served.port.peer.limits().max_frame_bytes);
}

/// Forget the verdict on a held frame of an unsealed stream when the tail
/// kept none of its bytes. A refusal that kept nothing recorded nothing, so
/// the caller may feed anything next.
pub fn forgetBorrowedFront(session: *HostSession) void {
    if (!session.feed_tail.isActive()) session.wire.front_held = false;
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
    if (!tail.isActive()) return feedBorrowed(gpa, session, bytes, was_open, false, tail.buf.len);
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
            session.wire.front_held = false;
            if (room) session.wire.front_started = true;
        },
        .frame => |frame| {
            const behind = bytes.len - frame.used;
            const keeps = needsRoomBehind(session, behind);
            // The frame's own allocation is the one refusal here that leaves
            // the session open, and it commits nothing. The copy keeps no
            // borrow, so the gathered bytes go before the frame is served
            // and serving never holds them beside its reply, unless their
            // room is kept for the bytes behind the frame. A Host that
            // refuses new work keeps none of the tail's capacity otherwise.
            const frees = if (keeps) 0 else tail.buf.len -| tailRetain(session);
            const sorted = sortBody(session, frame.body, session.wire.front_started or room, frees, .{ .reserves = keeps }) catch |err| {
                tail.truncate(mark);
                return err;
            };
            // A larger suffix gets its own buffer. Moving the live prefix
            // would invalidate frame.body and a failed admission could
            // leave a few prefix bytes pinning the entire reservation.
            var spare: foundation.Spill = .{};
            {
                errdefer {
                    tail.truncate(mark);
                    spare.deinit(gpa);
                }
                const suffix: ?Reservation = if (keeps) .{ .gpa = gpa, .tail = &spare, .bytes = behind } else null;
                try applySorted(session, .{ .bytes = frame.body, .shape = sorted.shape }, sorted.verdict, suffix);
            }
            if (spare.buf.len != 0) {
                tail.deinit(gpa);
                tail.* = spare;
            } else {
                tail.consume(gpa, tail.len, if (keeps) tail.buf.len else tailRetain(session));
            }
            session.wire.front_started = false;
            try driveCommitted(session);
            return feedBorrowed(gpa, session, bytes[frame.used..], was_open, true, if (keeps) 0 else tail.buf.len);
        },
        .parse => |used| {
            errdefer tail.truncate(mark);
            // Only a complete, paused frame can own more input. Refuse a
            // bad prefix before copying any bytes behind it into the tail.
            if (used < bytes.len) _ = try nextFrame(session, tail.bytes());
            try tail.absorbBytes(gpa, bytes[used..]);
            // The frame the tail already held is sorted by the room there
            // was before these bytes were kept behind it.
            const parsed = try parseOuterStreamPrefix(session, tail.bytes(), was_open, false, room, null);
            tail.consume(gpa, parsed.consumed, steady_feed_tail_bytes);
            session.wire.front_started = room and (parsed.cut or isCutFrame(session, tail.bytes()));
            if (parsed.needs_resume) host_pump.scheduleFeedResume(session.host, session);
        },
    }
}

/// Parse `bytes` in place and retain only the unread suffix in the tail.
/// `committed` says a frame of this same call already dispatched. A suffix
/// the tail cannot hold is a retryable `OutOfMemory` while nothing dispatched
/// and `StreamTailOutOfMemory` once a frame did, because the stream position
/// is lost with the suffix.
fn feedBorrowed(gpa: std.mem.Allocator, session: *HostSession, bytes: []const u8, was_open: bool, committed: bool, idle_capacity: usize) !void {
    const tail = &session.feed_tail;
    // A refusal gives back the room a frame kept for the bytes behind it.
    errdefer if (!tail.isActive()) tail.consume(gpa, 0, tailRetain(session));
    const parsed = try parseOuterStreamPrefix(session, bytes, was_open, committed, false, .{ .gpa = gpa, .idle_capacity = idle_capacity });
    if (parsed.consumed == bytes.len) return tail.consume(gpa, 0, tailRetain(session));
    const suffix = bytes[parsed.consumed..];
    // A suffix held behind a pause may begin with whole frames, and
    // then it is no frame being gathered.
    const cut = parsed.cut or isCutFrame(session, suffix);
    const room = hasRoom(session);
    const freeing: foundation.pressure.Allocator.Freeing = if (cut) gatheringRelease(session, &.{suffix}) else .none;
    defer freeing.end();
    const kept_room = tail.buf.len > idle_capacity;
    tail.absorbBytes(gpa, suffix) catch |err| {
        if (!committed and parsed.consumed == 0) return err;
        return error.StreamTailOutOfMemory;
    };
    session.wire.front_started = cut and room;
    // Room kept for a longer suffix than the one that stayed goes back.
    if (kept_room) tail.releaseUnused(gpa);
    if (parsed.needs_resume) host_pump.scheduleFeedResume(session.host, session);
}

/// How much capacity a drained tail keeps. A Host that refuses new work
/// keeps none.
fn tailRetain(session: *const HostSession) usize {
    return if (host_memory.refusing(session.host) == null) steady_feed_tail_bytes else 0;
}

/// Whether the tail must keep room for the `behind` bytes a caller lends
/// after a frame, before that frame is applied. Once a frame is applied the
/// bytes behind it cannot be handed back, so a Host that could not keep
/// them would have to end the session. Room is kept only when the frame, a
/// reply as large as a frame and the bytes behind might not all fit under
/// the hard limit, so a Host with room pays one comparison for each frame.
/// A frame that takes no more than that leaves room to keep the bytes
/// behind the next one.
fn needsRoomBehind(session: *const HostSession, behind: usize) bool {
    if (behind == 0) return false;
    const memory = session.host.memory orelse return false;
    const limits = memory.limitsNow() orelse return false;
    const band = frame_room.memoryBandFor(session.served.port.peer.limits().max_frame_bytes);
    // The hard limit holds the pools a heap has in use, not the bytes in them.
    return memory.inUse() +| band +| behind > limits.hard;
}

/// Keep the lent suffix before committing the frame in front of it.
/// A gathered frame still borrows the old tail, so its replacement
/// must be reserved separately when that tail is too small.
const Reservation = struct {
    gpa: std.mem.Allocator,
    tail: *foundation.Spill,
    bytes: usize,

    fn reserve(self: Reservation, session: *HostSession, sorted: Sorted, body_len: usize) std.mem.Allocator.Error!void {
        if (self.bytes > session.feed_tail.buf.len) try self.tail.ensureUnusedCapacityPrecise(self.gpa, self.bytes);
        // The suffix has its own pool rounding. Check both remaining
        // blocks after reserving it. A release needs no reply.
        if (sorted == .gives_room_back) return;
        const cap = session.served.port.peer.limits().max_frame_bytes;
        if (!frame_room.servingFits(session.host.memory.?, cap, body_len, 0)) return error.OutOfMemory;
    }
};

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

/// Apply one frame body of the stream, then drive what it committed.
/// `lender` and `behind` say a caller lends that many bytes after the
/// frame, and `lender` is null when the bytes behind it are the tail's own.
/// Their room is kept once the frame is sorted and before it is applied
/// (`needsRoomBehind`).
fn dispatchBody(session: *HostSession, body: []const u8, started: bool, lender: ?Lender, behind: usize) !void {
    const lent = lender orelse {
        // The tail's own bytes stay where they are.
        const sorted = try sortBody(session, body, started, null, .{});
        try applySorted(session, .{ .bytes = body, .shape = sorted.shape }, sorted.verdict, null);
        return driveCommitted(session);
    };
    const keeps = needsRoomBehind(session, behind);
    // Lent bytes give nothing back.
    const sorted = try sortBody(session, body, started, 0, .{
        .kept = session.feed_tail.buf.len -| lent.idle_capacity,
        .reserves = keeps,
    });
    const suffix: ?Reservation = if (keeps) .{ .gpa = lent.gpa, .tail = &session.feed_tail, .bytes = behind } else null;
    try applySorted(session, .{ .bytes = body, .shape = sorted.shape }, sorted.verdict, suffix);
    return driveCommitted(session);
}

/// Sort one frame body of the stream. A frame held as new work is
/// remembered (`frontStaysHeld`) and refuses `error.OutOfMemory`. `frees`
/// is what the caller gives back before it drives, when it gives anything
/// back.
fn sortBody(session: *HostSession, body: []const u8, started: bool, frees: ?usize, behind: Behind) !struct { shape: foundation.FrameShape, verdict: Sorted } {
    const peer = session.served.port.peer;
    const shape = engine.frameShape(peer.inboundCodec()) orelse return refuse(peer, error.MalformedFrame);
    session.wire.front_held = false;
    const verdict = try sortUnderLimit(session, .{ .bytes = body, .shape = shape }, started, frees, behind);
    if (verdict == .held) {
        session.wire.front_held = true;
        return error.OutOfMemory;
    }
    return .{ .shape = shape, .verdict = verdict };
}

/// Dispatch whole outer frames from the front of `bytes`. `committed` says a
/// frame of this same call already dispatched, so pressure on the first frame
/// here keeps the unread suffix instead of returning a retryable error. The
/// bytes behind a frame that ended the session are consumed unread, because
/// nothing can resume them. `first_started` reads the first frame as started
/// work. `lender` is the caller that lends `bytes`, and null when they are
/// the tail's own.
fn parseOuterStreamPrefix(session: *HostSession, bytes: []const u8, was_open: bool, committed: bool, first_started: bool, lender: ?Lender) !StreamParse {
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
        dispatchBody(session, outer.body, first_started and consumed == 0, lender, bytes.len - consumed - outer.consumed) catch |err| {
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
