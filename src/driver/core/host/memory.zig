//! The Host's memory limit: the room a frame needs, the limits an embedder
//! sets, and the input that waits for room.
//!
//! A Host built with `Host.initLimited` allocates through one
//! `pressure.Allocator`. This owner sizes its limits against the largest
//! frame a session may send, says when the limit refuses new work, and wakes
//! the sessions whose held input waited for it. When input stays refused it
//! ends the session that holds the most. `session/stream_feed.zig` sorts
//! each frame under the limit.

const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const admission = @import("admission.zig");
const host_pump = @import("pump.zig");

const Host = host_mod.Host;
const Allocator = foundation.pressure.Allocator;

/// The least room a memory limit keeps between its soft and hard limits, and
/// again above its hard limit, for a Host whose frames are at most
/// `max_frame_bytes`. A frame that starts just under the soft limit is
/// gathered in the session's tail and then copied behind its head and
/// argument views, and both must fit below the hard limit. The tail's
/// bytes go before the frame is served, so a reply as large as a frame then
/// fits where they were (`servingFits`). A release read at the hard limit
/// is copied the same way above it. What a handler allocates beyond its
/// reply comes on top, so an embedder sizes the room for its own handlers.
pub fn memoryBandFor(max_frame_bytes: usize) u64 {
    const head = engine.events.inbound_head_budget_bytes + engine.events.head_views_cap * model.view.argument_view_budget_bytes;
    return 2 *| @as(u64, max_frame_bytes) +| head;
}

/// Whether a Host that holds what `memory` counts can copy a frame of
/// `frame_bytes` and then, with `frees` bytes given back, hold that copy
/// beside a reply as large as a frame without passing its hard limit.
pub fn servingFits(memory: *const Allocator, max_frame_bytes: usize, frame_bytes: usize, frees: usize) bool {
    const limits = memory.limitsNow() orelse return true;
    const serving = memoryBandFor(max_frame_bytes) - max_frame_bytes +| frame_bytes;
    return (memory.allocated() -| frees) +| serving <= limits.hard;
}

/// `servingFits` for a frame of `host`, keeping what a refusal needs. A
/// frame refused here is held until the Host holds that much less
/// (`heldCanResume`), so the refusal and the wake ask one question.
pub fn servesNow(host: *Host, memory: *const Allocator, max_frame_bytes: usize, frame_bytes: usize, frees: usize) bool {
    if (servingFits(memory, max_frame_bytes, frame_bytes, frees)) return true;
    const needs = (memoryBandFor(max_frame_bytes) - max_frame_bytes +| frame_bytes) -| frees;
    host.memory_held_needs = @min(host.memory_held_needs, needs);
    return false;
}

/// The limits for a Host that may never allocate more than `limit` bytes,
/// with the least room `memoryBandFor` allows above the hard limit and
/// between the soft and hard limits. A `limit` too small to leave any soft
/// limit refuses `error.InvalidMemoryLimit`.
pub fn memoryLimitsUnder(limit: u64, max_frame_bytes: usize) error{InvalidMemoryLimit}!Allocator.Limits {
    const room = memoryBandFor(max_frame_bytes);
    if (limit <= 2 *| room) return error.InvalidMemoryLimit;
    return .{ .soft = limit - 2 * room, .hard = limit - room, .limit = limit };
}

/// Whether `limits` keep the room this frame cap needs in both places. No
/// limits have room for any frame cap.
pub fn roomFits(limits: ?Allocator.Limits, max_frame_bytes: usize) bool {
    const set = limits orelse return true;
    const room = memoryBandFor(max_frame_bytes);
    return set.hard -| set.soft >= room and set.limit -| set.hard >= room;
}

/// The largest frame any open session may send, or `configured` when that is
/// larger. A session keeps its cap when the Host's changes.
pub fn largestFrameCap(self: *const Host, configured: usize) usize {
    var largest = configured;
    var sessions = self.sessions.valueIterator();
    while (sessions.next()) |session| largest = @max(largest, session.*.served.port.peer.limits().max_frame_bytes);
    return largest;
}

pub const SetError = error{ ReenteredHost, WrongThread, HostClosing, MemoryNotCounted, InvalidMemoryLimit, MemoryLimitBelowUse };

/// Let this Host allocate at most `limit` bytes, or remove its limit with
/// null. The soft and hard limits keep the least room the largest frame of
/// any open session needs (`memoryLimitsUnder`). A `limit` too small for
/// that refuses `error.InvalidMemoryLimit`. A `limit` below what the Host
/// has allocated refuses `error.MemoryLimitBelowUse`. A Host that was not
/// constructed over a counting allocator (`Host.initLimited`) counts nothing
/// to limit and refuses `error.MemoryNotCounted`. A refused call changes
/// nothing.
pub fn setMemoryLimit(self: *Host, limit: ?u64) SetError!void {
    try admission.admitConfigurationMutation(self);
    const memory = self.memory orelse return error.MemoryNotCounted;
    const cap = largestFrameCap(self, self.opts.limits.max_frame_bytes);
    return apply(memory, if (limit) |bytes| try memoryLimitsUnder(bytes, cap) else null);
}

/// Set each limit of this Host's memory limit, for an embedder that sizes
/// the room for its own handlers. Limits out of order, or closer than the
/// largest frame of any open session needs (`memoryBandFor`), refuse
/// `error.InvalidMemoryLimit`. The other refusals are `setMemoryLimit`'s.
/// The embedder changes a live Host's limits only through these two, so the
/// room a frame needs holds.
pub fn setMemoryLimits(self: *Host, limits: Allocator.Limits) SetError!void {
    try admission.admitConfigurationMutation(self);
    const memory = self.memory orelse return error.MemoryNotCounted;
    if (!roomFits(limits, largestFrameCap(self, self.opts.limits.max_frame_bytes))) return error.InvalidMemoryLimit;
    return apply(memory, limits);
}

fn apply(memory: *Allocator, limits: ?Allocator.Limits) error{ InvalidMemoryLimit, MemoryLimitBelowUse }!void {
    memory.setLimits(limits) catch |err| return switch (err) {
        error.MarksOutOfOrder => error.InvalidMemoryLimit,
        error.MarksBelowUse => error.MemoryLimitBelowUse,
    };
}

/// The heap bytes `session` holds, summed now: its Port's and Peer's tables and queues,
/// the input it holds, a sealed channel's records, and a frame its transport has
/// not finished writing. Rows the Host's own
/// tables keep for several sessions belong to none of them and are left out.
pub fn sessionHeldBytes(session: *const host_mod.HostSession) usize {
    const sealed_bytes = if (session.sealed) |channel| channel.heldBytes() else 0;
    const port = &session.served.port;
    return port.heldBytes() + port.peer.heldBytes() + session.feed_tail.buf.len + sealed_bytes + session.transport_held_bytes;
}

/// Whether `session` holds no more than its floor, so its new calls are
/// still read while the Host refuses new work
/// (`Host.Options.memory_session_floor_bytes`). It sums the session's
/// tables, and is asked only while the limit refuses.
pub fn underFloor(session: *const host_mod.HostSession) bool {
    const floor = session.host.opts.memory_session_floor_bytes;
    return floor != 0 and sessionHeldBytes(session) <= floor;
}

/// Keep what `session`'s held input needs when its refusal kept nothing
/// (`servesNow`). An allocation that failed while the frame was gathered
/// says only that the hard limit was reached, so the Host waits for the
/// room a frame of the cap needs once the gathered bytes are given back.
/// A frame that had that room and failed anyway waits for the soft limit.
pub fn noteHeldGather(session: *host_mod.HostSession, memory: *const Allocator) void {
    if (!(session.room.front_started or underFloor(session))) return;
    const limits = memory.limitsNow() orelse return;
    const needs = memoryBandFor(session.served.port.peer.limits().max_frame_bytes) -| session.feed_tail.buf.len;
    const host = session.host;
    if (memory.allocated() +| needs > limits.hard) host.memory_held_needs = @min(host.memory_held_needs, needs);
}

/// A frame was taken from `session`, so it holds less. Input the Host
/// holds for it is offered again at the next action drain when that brings
/// the session to its floor. Without held input this reads one flag.
pub fn noteTaken(session: *host_mod.HostSession) void {
    if (!session.room.awaits_room) return;
    if (refusing(session.host) != null and underFloor(session)) session.host.memory_held_needs = 0;
}

/// Set the floor each session keeps under the memory limit
/// (`Options.memory_session_floor_bytes`). Input the Host holds is offered
/// again at the next action drain, because a higher floor may let it be
/// read.
pub fn setSessionFloor(host: *Host, floor_bytes: u32) void {
    host.opts.memory_session_floor_bytes = floor_bytes;
    if (host.memory_held) host.memory_held_needs = 0;
}

/// Pass on the result of a feed or resume its embedder made for `session`,
/// noting one that was refused for memory.
pub fn noting(session: *host_mod.HostSession, result: anytype) @TypeOf(result) {
    return result catch |err| {
        if (err == error.OutOfMemory) refused(session);
        return err;
    };
}

/// `session`'s input was refused for memory, by the limit's hold or by an
/// allocation that failed. Its wait starts here if it has none, and ends
/// when one of its frames is read.
pub fn refused(session: *host_mod.HostSession) void {
    // A session that ended in this try gives its memory back, and with
    // no limit refusing there is no session to end.
    if (!session.canServeInput() or refusing(session.host) == null) return;
    if (session.room.waited == .no) session.room.waited = .since;
    session.host.memory_waits = true;
}

/// Measure how long each session's input has been refused for memory, on
/// the embedder's monotonic clock, and return how many milliseconds may
/// pass before the next call: `-1` when nothing waits, and zero when an
/// action drain is due now. An embedder calls this after each action
/// drain, after a feed or resume refused for memory, and again within the
/// wait it returns. Memory that has not come
/// back in `Options.memory_patience_ms` is held by state no started work
/// will free: tables a partner keeps full, output a partner does not read,
/// or the input of a partner that has gone. Waiting longer would leave
/// every session's new work refused for as long as that partner likes, so
/// the next action drain ends the session that holds the most. A wait is
/// measured from the first call after it began. Input refused while
/// another wait is measured joins the next one, so it may wait up to twice
/// that long. A wait ends when a frame of its session is read, when the
/// session ends, or when a wait runs out and the Host has room, and every
/// wait starts over when the Host ends a session. With
/// nothing refused this reads one flag. When a wait begins and each time
/// one runs out it visits every session once.
pub fn progressMemory(host: *Host, now_ms: i64) i64 {
    if (!host.memory_waits) return -1;
    if (host.memory_end_due) return 0;
    if (patienceDueMs(host)) |due_ms| if (now_ms < due_ms) return due_ms -| now_ms;
    const still = refusing(host) != null;
    var waits = false;
    var held = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        const room = &session.*.room;
        // A session that has ended waits for nothing.
        const live = session.*.canServeInput();
        if (!still or !live) room.waited = .no;
        // Input the Host holds itself is offered again only once there is
        // room, so no later refusal marks it. Its being held is its wait.
        if (live and room.awaits_room) {
            held = true;
            if (still and room.waited == .no) room.waited = .since;
        }
        switch (room.waited) {
            .no => {},
            .since => {
                room.waited = .through;
                waits = true;
            },
            .through => host.memory_end_due = true,
        }
    }
    host.memory_waits = waits or held or host.memory_end_due;
    host.memory_wait_since_ms = if (waits and !host.memory_end_due) now_ms else null;
    if (host.memory_end_due) return 0;
    return if (waits) host.opts.memory_patience_ms else -1;
}

/// The time at which the wait being measured runs out, on the embedder's
/// clock. It follows `Options.memory_patience_ms` as it is set now, so a
/// change applies to input that is already waiting.
pub fn patienceDueMs(host: *const Host) ?i64 {
    const since_ms = host.memory_wait_since_ms orelse return null;
    return since_ms +| host.opts.memory_patience_ms;
}

/// End the session that holds the most memory, when a session's input stayed
/// refused (`progressMemory`) and the limit still refuses. The measure is taken
/// here and nowhere else, one pass over each session's tables, so no
/// allocation pays for it. The session ends as one that ran out of memory:
/// its partner hears a resource-exhausted abort, sent from the room kept for
/// work that frees memory, and its embedder reads the cause. It retires
/// here, outside that room and ahead of the sessions the pump would serve
/// first, so its CLOSE never waits behind work that is short of memory.
/// What it held comes back as its embedder releases it, so no other session
/// is ended before that release, and every session's wait starts over.
/// Top-level, at an action drain.
pub fn endLargestIfDue(host: *Host) void {
    if (!host.memory_end_due) return;
    host.memory_end_due = false;
    host.memory_wait_since_ms = null;
    const refuses = refusing(host);
    var largest: ?*host_mod.HostSession = null;
    var most: usize = 0;
    // Input the Host holds itself still waits when this ends, and
    // `progressMemory` starts its next wait.
    var holds_input = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        session.*.room.waited = .no;
        holds_input = holds_input or (session.*.room.awaits_room and session.*.canServeInput());
        if (refuses == null or host.memory_ended != null) continue;
        const held = sessionHeldBytes(session.*);
        if (largest == null or held > most) {
            largest = session.*;
            most = held;
        }
    }
    host.memory_waits = holds_input;
    const memory = refuses orelse return;
    const session = largest orelse return;
    // One that has ended another way gives back what it holds at its
    // release, so the Host ends no one while it holds the most.
    if (!session.canServeInput()) return;
    host.memory_ended = session;
    {
        const freeing = memory.beginFreeing();
        defer freeing.end();
        host_pump.condemnDeferred(host, session, .resource_exhausted, "session ended to give memory back", error.OutOfMemory);
    }
    if (session.lifecyclePhase() == .cancel_pending) host_pump.finishCancellation(host, session);
}

/// The Host's memory limit while it refuses new work.
pub fn refusing(host: *const Host) ?*Allocator {
    const memory = host.memory orelse return null;
    return if (memory.refusesNew()) memory else null;
}

/// Count what is allocated until the answer ends as work that gives memory
/// back, when the limit refuses new work. It marks nothing otherwise.
pub fn freeingWhileRefusing(host: *const Host) Allocator.Freeing {
    return if (refusing(host)) |memory| memory.beginFreeing() else .none;
}

/// Hand out again the flush of each session whose held input waited for the
/// memory limit (`HostSession.resumeAtDrain`), once it can be resumed
/// (`heldCanResume`). Each session's flush seat was reserved when it
/// registered, so this allocates nothing. It visits every session once for
/// each time held input can be resumed. A frame that is offered again and
/// still does not fit is held again by its own refusal.
pub fn wakeHeld(host: *Host) void {
    if (!heldCanResume(host)) return;
    const memory = refusing(host);
    host.memory_held = false;
    host.memory_held_needs = ~@as(u64, 0);
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        const room = &session.*.room;
        if (!room.awaits_room) continue;
        // While the limit refuses, only a frame read up to the hard limit
        // is offered again. Its refusal keeps what it needs.
        if (memory != null and !(room.front_started or underFloor(session.*))) {
            host.memory_held = true;
            continue;
        }
        room.awaits_room = false;
        host_pump.scheduleFeedResume(host, session.*);
    }
}

/// Whether held input can be resumed at the next action drain. Either the
/// limit has stopped refusing, or the Host holds little enough for the
/// frame whose refusal needed the least (`servesNow`). Such a frame is one
/// the Host began with room, which is started work, or one from a session
/// under its floor. Neither waits for the soft limit, which a frame's own
/// gathered bytes may be what keeps the Host at.
pub fn heldCanResume(host: *const Host) bool {
    if (!host.memory_held) return false;
    const memory = refusing(host) orelse return true;
    const limits = memory.limitsNow() orelse return true;
    return memory.allocated() +| host.memory_held_needs <= limits.hard;
}
