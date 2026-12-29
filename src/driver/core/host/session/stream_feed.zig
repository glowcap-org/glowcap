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
pub fn feedBorrowedCommitted(session: *HostSession, frame: foundation.FrameView) !void {
    try recvUnderLimit(session, frame, .offered);
    return driveCommitted(session);
}

/// One whole packet from a message-framed transport, under the same rule.
pub fn recvPacketUnderLimit(session: *HostSession, packet: []const u8) !void {
    const peer = session.served.port.peer;
    // A codec without a frame shape is the Peer's refusal to project.
    const shape = engine.frameShape(peer.inboundCodec()) orelse return peer.recvPacket(packet);
    return recvUnderLimit(session, .{ .bytes = packet, .shape = shape }, .offered);
}

/// Where a whole frame stands when the Host's memory limit judges it.
const Standing = enum {
    /// Every byte of it is still the feeder's, so holding it costs nothing.
    offered,
    /// The Host kept its front before it was whole (`judgeFront`). It was
    /// judged then, and it is started work.
    gathered,
};

/// Apply one borrowed frame under the Host's memory limit. While the limit
/// refuses new work the frame is classified where it lies, before any copy:
///
/// - A frame that gives memory back is applied, and applying it may allocate
///   above the hard limit.
/// - The answer to one of this Host's own calls is applied as started work,
///   up to the hard limit, and so is a frame the Host gathered.
/// - Any other frame is held: `error.OutOfMemory` with nothing recorded, the
///   refusal a caller already retries.
///
/// A session's frames keep their order, so a release behind a held frame
/// waits with it.
fn recvUnderLimit(session: *HostSession, frame: foundation.FrameView, standing: Standing) !void {
    const peer = session.served.port.peer;
    const memory = refusingMemory(session.host) orelse return peer.recvBorrowed(frame);
    switch (peer.classifyInbound(frame)) {
        .request => return if (standing == .gathered) peer.recvBorrowed(frame) else error.OutOfMemory,
        .answer => return peer.recvBorrowed(frame),
        .release => {
            memory.beginFreeing();
            defer memory.endFreeing();
            return peer.recvBorrowed(frame);
        },
    }
}

/// What keeping the front of a frame may allocate.
const Front = struct {
    /// The limit whose room above the hard limit the bytes may use.
    freeing: ?*foundation.pressure.Allocator = null,
    /// The whole frame's bytes, reserved before any are kept. Zero reserves
    /// nothing, and the tail grows with the bytes it is given.
    whole: usize = 0,
};

/// Judge the frame whose front the Host is about to keep, under its memory
/// limit. A Host judges a frame once, when it first keeps bytes of it, and a
/// frame it gathered is started work when it is whole (`Standing.gathered`).
/// `held` is what the tail has of the frame and `fresh` what the feeder
/// offers.
///
/// - Below the soft limit the frame is taken, and room for all of it is
///   reserved now. The fronts being gathered are then never more than one
///   frame past the soft limit together, so each is whole without asking
///   for more, and no number of partners sending large frames at once can
///   leave the Host at its hard limit with none of them able to finish.
/// - From the soft limit a frame that gives memory back, told from its front
///   (`engine.headGivesRoomBack`), is gathered in the room above the hard
///   limit. Bytes too few to say are kept there unjudged, and they are fewer
///   than `engine.head_bytes` and a length prefix for each session.
/// - Any other frame is refused with nothing kept: `error.OutOfMemory`.
///   `taken` says this feed already applied a frame, so the bytes behind it
///   are the Host's to keep, and the frame they begin is taken with them.
///
/// `HostSession.front_judged` records that the frame in the tail was taken,
/// so a later piece of it is never refused.
fn judgeFront(session: *HostSession, held: []const u8, fresh: []const u8, taken: bool) error{OutOfMemory}!Front {
    const memory = limitedMemory(session.host) orelse return .{};
    const peer = session.served.port.peer;
    const cap = peer.limits().max_frame_bytes;
    if (held.len == 0) session.front_judged = false;
    const whole = foundation.stream_framing.firstFrameBytes(&.{ held, fresh }, cap) orelse 0;
    if (session.front_judged or taken or !memory.refusesNew()) {
        session.front_judged = true;
        return .{ .whole = whole };
    }
    var buffer: [engine.head_bytes]u8 = undefined;
    const head = foundation.stream_framing.firstBodyHead(&.{ held, fresh }, cap, &buffer);
    const gives = engine.headGivesRoomBack(peer.inboundCodec(), head) orelse return .{ .freeing = memory };
    if (!gives) return error.OutOfMemory;
    session.front_judged = true;
    return .{ .freeing = memory, .whole = whole };
}

/// Reserve the whole frame `front` names in `tail`, which holds or is about
/// to hold its first bytes. A frame the coming bytes complete reserves
/// nothing, because its body may never be copied.
fn reserveFront(gpa: std.mem.Allocator, tail: *foundation.Spill, front: Front, coming: usize) error{OutOfMemory}!void {
    if (front.whole <= tail.len + coming) return;
    return tail.ensureUnusedCapacityPrecise(gpa, front.whole - tail.len);
}

/// Hand out again the flush of each session that holds input, once the
/// memory limit some of it waited for has stopped refusing. A session that
/// holds only the front of a frame gets a flush that moves nothing. Each
/// session's flush seat was reserved when it registered, so this allocates
/// nothing.
/// Answers whether there was any to wake.
pub fn wakeMemoryHeld(host: *Host) bool {
    if (!memoryHeldCanResume(host)) return false;
    host.memory_held = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        if (session.*.holdsInput()) host_pump.scheduleFeedResume(host, session.*);
    }
    return true;
}

/// Whether held input waits for the memory limit and the limit has stopped
/// refusing, so the next action drain resumes it.
pub fn memoryHeldCanResume(host: *const Host) bool {
    return host.memory_held and refusingMemory(host) == null;
}

/// Whether the Host's memory limit refuses new work now, which makes an
/// `OutOfMemory` from held input a wait for room.
pub fn memoryRefuses(host: *const Host) bool {
    return refusingMemory(host) != null;
}

/// The Host's memory limit while it refuses new work.
pub fn refusingMemory(host: *const Host) ?*foundation.pressure.Allocator {
    const memory = host.memory orelse return null;
    return if (memory.refusesNew()) memory else null;
}

/// The Host's memory limit, when it has one that can refuse.
pub fn limitedMemory(host: *const Host) ?*foundation.pressure.Allocator {
    const memory = host.memory orelse return null;
    return if (memory.countsOnly()) null else memory;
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
    if (!tail.isActive()) return feedBorrowed(gpa, session, bytes, was_open, false);
    const peer = session.served.port.peer;
    const mark = tail.len;
    const completed = completed: {
        const front = try judgeFront(session, tail.bytes(), bytes, false);
        if (front.freeing) |memory| memory.beginFreeing();
        defer if (front.freeing) |memory| memory.endFreeing();
        try reserveFront(gpa, tail, front, bytes.len);
        break :completed try foundation.stream_framing.completeFirstFrame(tail, gpa, bytes, peer.limits().max_frame_bytes);
    };
    switch (completed) {
        .waiting => return,
        .frame => |frame| {
            // The frame's own allocation is the one refusal here that leaves
            // the session open, and it commits nothing.
            dispatchBody(session, frame.body, if (session.front_judged) .gathered else .offered) catch |err| {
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
        const rest = bytes[parsed.consumed..];
        const taken = committed or parsed.consumed != 0;
        // A suffix held behind a whole frame is no frame being gathered.
        const front: Front = if (parsed.needs_resume) .{} else try judgeFront(session, &.{}, rest, taken);
        if (front.freeing) |memory| memory.beginFreeing();
        defer if (front.freeing) |memory| memory.endFreeing();
        // best-effort: a front the Host must keep grows with its bytes when the whole frame has no room.
        reserveFront(gpa, &session.feed_tail, front, rest.len) catch |err| if (!taken) return err;
        session.feed_tail.absorbBytes(gpa, rest) catch |err| {
            if (!taken) return err;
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
fn dispatchBody(session: *HostSession, body: []const u8, standing: Standing) !void {
    const peer = session.served.port.peer;
    const shape = engine.frameShape(peer.inboundCodec()) orelse return refuse(peer, error.MalformedFrame);
    try recvUnderLimit(session, .{ .bytes = body, .shape = shape }, standing);
    return driveCommitted(session);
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
        dispatchBody(session, outer.body, .offered) catch |err| {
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
