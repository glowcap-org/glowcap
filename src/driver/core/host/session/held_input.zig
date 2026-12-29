//! The input a session holds and how it resumes: the plaintext tail and a
//! sealed channel's staged records, held for outbound room, for the opening
//! hello, or for the Host's memory limit.

const foundation = @import("foundation");

const host_mod = @import("../../host.zig");
const host_pump = @import("../pump.zig");
const host_memory = @import("../memory.zig");
const stream_feed = @import("stream_feed.zig");

const HostSession = host_mod.HostSession;

/// Resume the input this session held for outbound room, when a `.flush`
/// is handed to an embedder that owns the drive. The C ABI's action drain
/// calls it. The driver loop's sweep resumes its own wires, because it
/// knows which opens have committed. Top-level, like every feed: it runs
/// behaviors. A session still at its waterline waits for the next relief.
/// Input the Host's memory limit refuses waits too, whatever kind of
/// frame it is, and the first action drain after the Host has room hands
/// out this session's flush again. The Host measures this wait as it
/// does a refused feed's (`Host.progressMemory`). No caller owns this input and
/// the Host has no clock to retry on, so any other cause, an allocator
/// that fails under no limit included, ends the session with that cause
/// recorded, and its close follows. Other sessions are untouched.
pub fn resumeAtDrain(self: *HostSession) void {
    if (!self.flow.feed_resume_pending or !self.canServeInput()) return;
    resumeHeldInput(self) catch |err| {
        if (!self.canServeInput()) return;
        // tolerant: the refusal latched the relief that wakes this again.
        if (err == error.OutboundBackpressure) return;
        if (err == error.OutOfMemory and host_memory.refusing(self.host) != null) {
            // The failed dispatch queued this session's flush again.
            // With the flag down that flush moves nothing, so the drain
            // ends, and the wake hands the flush out once there is room.
            self.flow.feed_resume_pending = false;
            // A frame refused though the Host holds little enough to serve
            // it failed for another cause, and waits for the soft limit.
            self.room.awaits_room = true;
            self.host.memory_held = true;
            if (host_memory.refusing(self.host)) |memory| _ = host_memory.noteHeldNeeds(self, memory);
            host_memory.refused(self);
            return;
        }
        host_pump.endSession(self.host, self, err);
    };
}

/// Leave held input for the edge that makes room. A taken frame finds the
/// cue (`wakePressured`), and a charge lowered with no frame to take brings
/// a drain through the relief latch, as it does for refused input. A
/// session that stays at its waterline asks for no further drain.
fn awaitRelief(self: *HostSession) error{OutOfMemory}!void {
    self.flow.feed_resume_pending = hasCompleteStreamInput(self);
    if (!self.flow.feed_resume_pending) return;
    self.served.port.peer.latchOutboundRelief() catch return error.OutOfMemory;
}

/// Resume input already retained by a previous feed, without treating an
/// empty transport packet as new input. Accepted events run first, up to
/// the waterline, because they are older than any held bytes. Byte streams
/// may also have a held tail. Message-framed transports never do. A
/// pressured session (`outboundPressured`) that holds bytes a resume could
/// move refuses `error.OutboundBackpressure` before moving any of them, as
/// `feedBytes` does for new bytes, so the caller calls again once the
/// outbound drains below the waterline. A resume that itself brings the
/// session to the waterline succeeds and keeps the rest of its input held
/// for that call.
pub fn resumeFeed(self: *HostSession) !void {
    return host_memory.noting(self, resumeOffered(self));
}

fn resumeOffered(self: *HostSession) !void {
    try @import("ingress.zig").checkServesInput(self.host, self);
    if (holdsAcceptedEvents(self) and !self.outboundAtWaterline())
        try stream_feed.resumeEvents(self.host, self);
    if (!self.canResumeStreamInput()) return;
    if (hasCompleteStreamInput(self) and self.outboundPressured()) return self.refusePressured();
    try resumeHeldInput(self);
}

/// Move the input this session holds: the plaintext tail, then a sealed
/// channel's staged records. It stops at the opening hello and at the
/// waterline, and a session already there moves nothing. `resumeFeed` and
/// `resumeAtDrain` both resume through it.
fn resumeHeldInput(self: *HostSession) !void {
    if (self.outboundPressured()) return awaitRelief(self);
    const was_open = self.served.port.peer.sessionIsOpen();
    if (self.feed_tail.isActive() or self.flow.feed_resume_pending) {
        try stream_feed.resumeFeedTail(self.host, self);
        if (!was_open and self.served.port.peer.sessionIsOpen()) return;
    }
    if (self.sealed) |channel| {
        // The tail's last frame reached the waterline with a record
        // still staged.
        if (self.outboundPressured()) return awaitRelief(self);
        if (channel.hasStagedInbound()) {
            @import("ingress.zig").feedStream(self.host, self, &.{}) catch |err| {
                // Pressure on a live session moved no authority: the
                // staged records remain the retry source.
                if (host_pump.retriesLater(err) and self.canServeInput()) self.flow.feed_resume_pending = true;
                return err;
            };
            if (!was_open and self.served.port.peer.sessionIsOpen()) return;
        }
        if (self.outboundPressured()) return;
        if (was_open and self.feed_tail.isActive())
            try stream_feed.resumeFeedTail(self.host, self);
    }
}

pub fn holdsAcceptedEvents(self: *const HostSession) bool {
    return self.canServeInput() and self.served.port.peer.hasEvent();
}

pub fn hasCompleteStreamInput(self: *const HostSession) bool {
    if (self.feed_tail.isActive()) {
        const max_frame_bytes = self.served.port.peer.limits().max_frame_bytes;
        if (foundation.stream_framing.parsePrefix(self.feed_tail.bytes(), max_frame_bytes) != .incomplete) return true;
    }
    if (self.sealed) |channel| return channel.canMoveInbound();
    return false;
}
