//! Admit a frame before the Peer sees it. A refusal leaves that frame
//! and every byte after it with the caller. The stream parser supplies
//! the tail it may release or replace. This owner decides what fits.
const std = @import("std");
const foundation = @import("foundation");
const HostSession = @import("../../host.zig").HostSession;
const budget = @import("limits.zig");
const holdings = @import("holdings.zig");
const waits = @import("waits.zig");

const Sorted = enum { serve, gives_room_back, held };

pub const Stream = struct {
    started: bool = false,
    /// Capacity returned before driving the frame. Null for a retained
    /// tail whose bytes stay in place. Lent bytes give back zero.
    frees: ?usize = null,
    /// Capacity reserved earlier in this read is not new work.
    kept: usize = 0,
    suffix: ?Reservation = null,
};

/// Apply one borrowed frame under the Host's memory limit. While the limit
/// refuses new work the frame is sorted where it lies, before any copy:
///
/// - A frame that gives memory back is applied, and applying it may allocate
///   above the hard limit.
/// - The answer to one of this Host's own calls is applied as started work,
///   up to the hard limit.
/// - A call from a session that holds no more than its floor
///   (`holdings.underFloor`) is read when its copy and a reply as large
///   as a frame fit under the hard limit, so a quiet session is served
///   while another fills the Host.
/// - Any other frame is `.held` with nothing recorded, and its caller
///   refuses `error.OutOfMemory`, the refusal a feed already retries.
pub fn receive(session: *HostSession, frame: foundation.FrameView, stream: ?Stream) !void {
    if (stream != null) session.wire.front_held = false;
    const input = stream orelse Stream{};
    const sorted = try sortUnderLimit(session, frame, input);
    if (sorted == .held) {
        if (stream != null) session.wire.front_held = true;
        return error.OutOfMemory;
    }
    const suffix = input.suffix;
    receiveAdmitted(session, frame, sorted, suffix) catch |err| {
        // Rollback can take use back below soft. Preserve the unmet
        // request even when each allocation would fit on its own.
        if (err == error.OutOfMemory) {
            if (suffix) |held| session.host.memory.?.refusePlacement(held.bytes, .of(u8));
        }
        return err;
    };
    // A frame was read, so no input of this session waits for memory. A
    // frame refused behind it is marked by its own refusal.
    waits.frameRead(session);
}

/// `started` says the Host began keeping this frame's bytes while it refused
/// nothing (`HostSession.room`). Such a frame is started work, read up to
/// the hard limit. Without that a frame gathered from pieces could be what
/// holds the Host at its soft limit and so hold itself. A caller that
/// gives the frame's gathered bytes back before it drives passes how many
/// as `frees`. The frame is then read only when its copy and a reply as
/// large as a frame fit under the hard limit with those bytes gone
/// (`budget.servingFits`). Otherwise it refuses `error.OutOfMemory`
/// with nothing recorded, as a failed copy does, so the call waits and
/// does not end its session by starting. A frame served from bytes the
/// Host keeps behind a pause has no such check, because those bytes stay.
///
/// A session's frames keep their order, so a release behind a held frame
/// waits with it.
fn sortUnderLimit(session: *const HostSession, frame: foundation.FrameView, input: Stream) error{OutOfMemory}!Sorted {
    const peer = session.served.port.peer;
    const memory = session.host.memory orelse return .serve;
    const limits = if (memory.refusesNew()) memory.limitsNow() else null;
    if (limits == null or roomForNew(session, memory, limits.?, input.kept)) {
        // Reserving the suffix can itself cross soft. A release needs no
        // reply and can still run when the ordinary copy would not fit.
        if (input.suffix != null and peer.classifyInbound(frame) == .gives_room_back) return .gives_room_back;
        return .serve;
    }
    const cap = peer.limits().max_frame_bytes;
    const begun = switch (peer.classifyInbound(frame)) {
        .gives_room_back => return .gives_room_back,
        // An answer is started work. Settling it may send as a call does.
        .answer => true,
        .request => input.started,
    };
    if (!begun and !holdings.underFloor(session)) return .held;
    if (input.suffix != null or (begun and input.frees == null)) return .serve;
    if (budget.servingFits(memory, cap, frame.bytes.len, input.frees orelse 0)) return .serve;
    if (begun) return error.OutOfMemory;
    return .held;
}

fn receiveAdmitted(session: *HostSession, frame: foundation.FrameView, sorted: Sorted, suffix: ?Reservation) !void {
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
    if (!session.wire.front_held or session.served.port.peer.sessionIsClosed() or holdings.underFloor(session)) return false;
    const memory = budget.refusing(session.host) orelse return false;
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
    const band = budget.memoryBandFor(session.served.port.peer.limits().max_frame_bytes);
    // The hard limit holds the pools a heap has in use, not the bytes in them.
    return memory.inUse() +| band +| behind > limits.hard;
}

/// Keep the lent suffix before committing the frame in front of it.
/// A gathered frame still borrows the old tail, so its replacement
/// must be reserved separately when that tail is too small.
pub const Reservation = struct {
    gpa: std.mem.Allocator,
    tail: *foundation.Spill,
    bytes: usize,

    pub fn forSuffix(session: *const HostSession, gpa: std.mem.Allocator, tail: *foundation.Spill, bytes: usize) ?Reservation {
        if (!needsRoomBehind(session, bytes)) return null;
        return .{ .gpa = gpa, .tail = tail, .bytes = bytes };
    }

    fn reserve(self: Reservation, session: *HostSession, sorted: Sorted, body_len: usize) std.mem.Allocator.Error!void {
        if (self.bytes > session.feed_tail.buf.len) try self.tail.ensureUnusedCapacityPrecise(self.gpa, self.bytes);
        // The suffix has its own pool rounding. Check both remaining
        // blocks after reserving it. A release needs no reply.
        if (sorted == .gives_room_back) return;
        const cap = session.served.port.peer.limits().max_frame_bytes;
        if (!budget.servingFits(session.host.memory.?, cap, body_len, 0)) return error.OutOfMemory;
    }
};
