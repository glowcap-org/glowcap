//! The Host's memory limit: the room a frame needs, the limits an embedder
//! sets, and the input that waits for room.
//!
//! A Host built with `Host.initLimited` allocates through one
//! `pressure.Allocator`. This owner sizes its limits against the largest
//! frame a session may send, says when the limit refuses new work, and wakes
//! the sessions whose held input waited for it. When input stays refused it
//! ends the session that holds the most. `session/stream_feed.zig` sorts
//! each frame under the limit.

const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const admission = @import("admission.zig");
const host_action = @import("action.zig");
const host_pump = @import("pump.zig");
const vocab = @import("../vocab.zig");
const stream_feed = @import("session/stream_feed.zig");

const Host = host_mod.Host;
const Allocator = foundation.pressure.Allocator;

/// Use the same layout as ownedFrameFromView. The word shape includes
/// any padding a byte frame can omit.
fn copyLen(bytes: usize) usize {
    const events = engine.events;
    return foundation.Frame.headedBlockLen(events.Head, model.view.Argument, events.headViewsFor(bytes), bytes, .word) catch std.math.maxInt(usize);
}

/// The least room a memory limit keeps between its soft and hard limits, and
/// again above its hard limit, for a Host whose frames are at most
/// `max_frame_bytes`. A frame that starts just under the soft limit is
/// gathered in the session's tail and then copied behind its head and
/// argument views, and both must fit below the hard limit. The tail's
/// bytes go before the frame is served, so a reply as large as a frame then
/// fits where they were (`servingFits`). A release read at the hard limit
/// is copied the same way above it. What a handler allocates beyond its
/// reply comes on top, so an embedder sizes the room for its own handlers.
///
/// The room is what a `pressure.Heap` takes from the system to hold those
/// blocks in pools none of them shares with anything else: one pool when
/// both frames and the head fit in it, a pool for each when they do not,
/// and for a frame too large for a pool, the pool it has to itself.
pub fn memoryBandFor(max_frame_bytes: usize) u64 {
    const pool = foundation.pressure.heap_pool_unit;
    const head = engine.events.inbound_head_budget_bytes + engine.events.head_views_cap * model.view.argument_view_budget_bytes;
    const frame: u64 = foundation.pressure.heap_cost(max_frame_bytes, .of(usize));
    // Gathering the frame and serving it can place the head separately
    // or in the copy. On wasm one extra byte can double a large pool.
    const together = 2 *| foundation.pressure.heap_sure_room(max_frame_bytes) +| foundation.pressure.heap_sure_room(head);
    const copy = copyLen(max_frame_bytes);
    const pair = foundation.pressure.heap_sure_room(max_frame_bytes) +| foundation.pressure.heap_sure_room(copy);
    if (@max(together, pair) <= foundation.pressure.heap_pool_room) return pool;
    const each = @max(frame, pool);
    return each +| @max(each +| pool, foundation.pressure.heap_cost(copy, .of(usize)));
}

/// The room a Host needs under its hard limit to copy a frame of
/// `frame_bytes` and hold that copy beside a reply as large as a frame.
pub fn servingRoomFor(max_frame_bytes: usize, frame_bytes: usize) u64 {
    const cost = foundation.pressure.heap_cost;
    return memoryBandFor(max_frame_bytes) -| cost(copyLen(max_frame_bytes), .of(usize)) +| cost(copyLen(frame_bytes), .of(usize));
}

/// Whether a Host that holds what `memory` counts can copy a frame of
/// `frame_bytes` and then, with `frees` bytes given back, hold that copy
/// beside a reply as large as a frame without passing its hard limit, and
/// has a place for the reply once the copy has its own.
pub fn servingFits(memory: *const Allocator, max_frame_bytes: usize, frame_bytes: usize, frees: usize) bool {
    const limits = memory.limitsNow() orelse return true;
    if ((memory.allocated() -| frees) +| servingRoomFor(max_frame_bytes, frame_bytes) > limits.hard) return false;
    return memory.placesBoth(copyLen(frame_bytes), max_frame_bytes);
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

/// The least `limit` `setMemoryLimit` takes now: what the Host holds for
/// what it has allocated, and no less than the room the largest frame of any open
/// session needs. Null for a Host that counts nothing.
pub fn leastMemoryLimit(self: *const Host) ?u64 {
    const memory = self.memory orelse return null;
    const room = memoryBandFor(largestFrameCap(self, self.opts.limits.max_frame_bytes));
    return @max(memory.inUse(), 2 *| room +| 1);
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

/// What `session` keeps for its partner: its Port's and Peer's tables and
/// queues, and a frame its transport has not finished writing.
fn sessionKeptBytes(session: *const host_mod.HostSession) usize {
    const port = &session.served.port;
    return port.heldBytes() + port.peer.heldBytes() + session.transport_held_bytes;
}

/// The heap bytes `session` holds, summed now: what it keeps for its
/// partner, the input it and its transport hold, and a sealed channel's
/// records. Rows the
/// Host's own tables keep for several sessions belong to none of them and
/// are left out.
pub fn sessionHeldBytes(session: *const host_mod.HostSession) usize {
    const sealed_bytes = if (session.sealed) |channel| channel.heldBytes() else 0;
    return sessionKeptBytes(session) + session.feed_tail.buf.len + session.transport_input_bytes + sealed_bytes;
}

/// Whether `session` keeps no more than its floor, so its new calls are
/// still read while the Host refuses new work
/// (`Host.Options.memory_session_floor_bytes`). Input that waits to be read
/// is left out, because it is what the floor decides on. It sums the
/// session's tables, and is asked only while the limit refuses.
pub fn underFloor(session: *const host_mod.HostSession) bool {
    const floor = session.host.opts.memory_session_floor_bytes;
    return floor != 0 and sessionKeptBytes(session) <= floor;
}

/// Change the patience of current and future waits without resetting their clock.
pub fn setPatience(host: *Host, ms: u32) error{ ReenteredHost, WrongThread, HostClosing, InvalidMemoryPatience }!void {
    try admission.admitConfigurationMutation(host);
    try Host.Options.validateMemoryPatience(ms);
    host.opts.memory_patience_ms = ms;
}

/// Set the floor each session keeps under the memory limit
/// (`Options.memory_session_floor_bytes`). Input the Host holds is offered
/// again at the next action drain, because a higher floor may let it be
/// read.
pub fn setSessionFloor(host: *Host, floor_bytes: u32) error{ ReenteredHost, WrongThread, HostClosing }!void {
    try admission.admitConfigurationMutation(host);
    host.opts.memory_session_floor_bytes = floor_bytes;
    if (host.memory_state.held) host.memory_state.offer = .due;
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
    session.room.wait = session.room.wait.after(.{ .refused = .input });
    session.host.memory_state.waits = true;
}

/// A buffer the Host needs to move `session`'s bytes was refused for memory:
/// the wire form of a sealed frame, or its runtime's buffer for a read. The
/// wait this starts ends when that buffer is made (`bufferMade`), since no
/// frame need be read for that.
pub fn bufferRefused(session: *host_mod.HostSession, buffer: host_mod.HostSession.Wait.Cause) void {
    if (!session.canServeInput() or refusing(session.host) == null) return;
    session.room.wait = session.room.wait.after(.{ .refused = buffer });
    session.host.memory_state.waits = true;
}

/// Whether `session` waits for memory, so an allocation the limit refused
/// may be its own.
pub fn waitsForRoom(session: *const host_mod.HostSession) bool {
    return session.room.held() or !session.room.wait.isIdle();
}

/// The buffer `bufferRefused` waited for was made, or nothing needs it any
/// longer, so its wait is over.
pub fn bufferMade(session: *host_mod.HostSession, buffer: host_mod.HostSession.Wait.Cause) void {
    if (buffer == .write_buffer) session.room.output = false;
    session.room.wait = session.room.wait.after(.{ .ended = buffer });
}

/// `session` holds input or queued output the limit refused, with no
/// caller to offer it again. The Host hands the session its flush once
/// there is room (`wakeHeld`), and the refusal starts a wait as a refused
/// feed does.
pub fn holdForRoom(session: *host_mod.HostSession) void {
    session.room.input = true;
    session.host.memory_state.held = true;
    refused(session);
}

/// `holdForRoom`, for queued output the Host had no memory to give its
/// wire form. An allocator that fails under no limit has no room to wait
/// for, so that session is not held and the taker sees the failure.
pub fn holdOutboundForRoom(session: *host_mod.HostSession) void {
    if (refusing(session.host) == null) return;
    session.room.output = true;
    session.host.memory_state.held = true;
    bufferRefused(session, .write_buffer);
}

/// Give the Host the time, on the embedder's monotonic clock, and return
/// how many milliseconds may pass before the next call: `-1` when nothing
/// waits, and zero when an action drain is due now. An embedder calls this
/// after each action drain, after a feed or resume refused for memory, and
/// again within the wait it returns.
///
/// Input the Host holds itself is offered again each
/// `vocab.memory_retry_ms` while the limit refuses (`heldCanResume`).
///
/// Memory that has not come back in `Options.memory_patience_ms` is held
/// by state no started work will free: tables a partner keeps full, output
/// a partner does not read, or the input of a partner that has gone.
/// Waiting longer would leave every session's new work refused for as long
/// as that partner likes, so an action drain ends the session that holds
/// the most (`endLargestIfDue`).
///
/// A wait is measured from the first call after it began. Input refused
/// while another wait is measured joins the next one, so it may wait up to
/// twice that long. A wait ends when a frame of its session is read, when
/// the session ends, or when a wait runs out and the Host has room, and
/// every wait starts over when the Host ends a session. With nothing
/// refused this reads two flags. When a wait begins and each time one runs
/// out it visits every session once.
pub fn progressMemory(host: *Host, now_ms: i64) i64 {
    const offer_ms = offerWaitMs(host, now_ms);
    const end_ms = endWaitMs(host, now_ms);
    if (offer_ms < 0 or end_ms < 0) return @max(offer_ms, end_ms);
    return @min(offer_ms, end_ms);
}

/// How long until a wait for memory runs out: `-1` when none is measured,
/// and zero when the drain that ends a session is due.
fn endWaitMs(host: *Host, now_ms: i64) i64 {
    if (!host.memory_state.waits) {
        // No session waits for an allocation the limit refused.
        if (host.memory) |memory| memory.forgetUnmet();
        return -1;
    }
    if (host.memory_state.end != .no) return 0;
    if (patienceDueMs(host)) |due_ms| if (now_ms < due_ms) return due_ms -| now_ms;
    const still = refusing(host) != null;
    var waits = false;
    var held = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        const wait = &session.*.room.wait;
        // A session that has ended waits for nothing.
        const live = session.*.canServeInput();
        if (!still or !live) wait.* = wait.after(.stopped);
        held = held or (live and session.*.room.held());
        if (wait.isDue()) {
            host.memory_state.end = .due;
        } else if (!wait.isIdle()) waits = true;
    }
    // Input refused during the wait that ran out joins the next one, which
    // is measured from here when no session is to be ended for this one.
    if (waits and host.memory_state.end == .no) {
        sessions = host.sessions.valueIterator();
        while (sessions.next()) |session| {
            session.*.room.wait = session.*.room.wait.after(.measured);
        }
    }
    host.memory_state.waits = waits or held or host.memory_state.end != .no;
    host.memory_state.wait_since_ms = if (waits and host.memory_state.end == .no) now_ms else null;
    if (host.memory_state.end != .no) return 0;
    return if (waits) host.opts.memory_patience_ms else -1;
}

/// The time at which the wait being measured runs out, on the embedder's
/// clock. It follows `Options.memory_patience_ms` as it is set now, so a
/// change applies to input that is already waiting.
fn patienceDueMs(host: *const Host) ?i64 {
    const since_ms = host.memory_state.wait_since_ms orelse return null;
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
    if (host.memory_state.end == .no) return;
    // Input the Host holds is offered once more first, so no session is
    // ended for input that can be read by now. When a session takes the
    // offer, the next drain ends a session if a wait remains.
    if (host.memory_state.held and host.memory_state.end == .due and refusing(host) != null) {
        host.memory_state.offer = .due;
        if (offerHeld(host)) {
            host.memory_state.end = .offered;
            return;
        }
    }
    // An action still queued may be an offer its embedder has not made. A
    // dial is none: it waits for the same memory, so it ends no wait.
    if (!host_action.onlyDialsQueued(host)) return;
    host.memory_state.end = .no;
    host.memory_state.wait_since_ms = null;
    const refuses = refusing(host);
    var largest: ?*host_mod.HostSession = null;
    var most: usize = 0;
    // Input the Host holds itself still waits when this ends, and
    // `progressMemory` starts its next wait.
    var holds_work = false;
    // The wait that ran out ended if the last offer read its input.
    var still_waits = false;
    // Input refused during that wait keeps its place in the next one.
    var later_waits = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        const wait = session.*.room.wait;
        still_waits = still_waits or (wait.isDue() and session.*.canServeInput());
        session.*.room.wait = wait.after(.restarted);
        later_waits = later_waits or (!session.*.room.wait.isIdle() and session.*.canServeInput());
        holds_work = holds_work or (session.*.room.held() and session.*.canServeInput());
        if (refuses == null or host.memory_state.ended != null) continue;
        const held = sessionHeldBytes(session.*);
        if (largest == null or held > most) {
            largest = session.*;
            most = held;
        }
    }
    host.memory_state.waits = holds_work or later_waits;
    if (!still_waits) return;
    const memory = refuses orelse return;
    const session = largest orelse return;
    // One that has ended another way gives back what it holds at its
    // release, so the Host ends no one while it holds the most.
    if (!session.canServeInput()) return;
    host.memory_state.ended = session;
    host.memory_state.counts.sessions_ended +%= 1;
    const waited = waitsForRoom(session);
    {
        const freeing = memory.beginFreeing();
        defer freeing.end();
        host_pump.condemnDeferred(host, session, .resource_exhausted, "session ended to give memory back", error.OutOfMemory);
    }
    // The session that asked for rows may be the one ended. Any other asks
    // again at its next offer.
    if (waited) memory.forgetUnmet();
    if (session.lifecyclePhase() == .cancel_pending) host_pump.finishCancellation(host, session);
}

/// What a Host keeps about input that waits for its memory limit.
pub const State = struct {
    /// A session's held input was refused for memory
    /// (`HostSession.resumeAtDrain`), and the next action drain that finds
    /// it due wakes it (`heldCanResume`).
    held: bool = false,
    /// When held input is next offered while the limit refuses.
    offer: union(enum) {
        /// No offer is timed.
        untimed,
        /// The time of the next offer, on the embedder's clock.
        at: i64,
        /// The next action drain offers it.
        due,
    } = .untimed,
    /// The table row where the next offer of held input starts, so
    /// they take turns (`wakeHeld`).
    turn: u32 = 0,
    /// A session's input is refused for memory, so `progressMemory` has a
    /// wait to measure.
    waits: bool = false,
    /// The time, on the embedder's clock, at which the wait `progressMemory`
    /// is measuring began. Null until that clock is read after a refusal.
    wait_since_ms: ?i64 = null,
    /// A session's input stayed refused for memory for as long as the Host
    /// waits (`Options.memory_patience_ms`), so the next action drain ends
    /// the session that holds the most (`endLargestIfDue`). That drain
    /// offers input the Host holds once more first, and the drain after it
    /// ends the session.
    end: enum(u8) { no, due, offered } = .no,
    /// The session ended to give memory back, until its release returns
    /// what it held (`sessions.freeSessionShell`).
    ended: ?*const host_mod.HostSession = null,
    /// What the limit has cost since the Host began (`standing`).
    counts: Counts = .{},
};

/// What a Host's memory limit has cost since the Host began.
pub const Counts = struct {
    /// Sessions refused as they opened, because the Host refused new work.
    sessions_refused: u64 = 0,
    /// Sessions ended to give memory back (`endLargestIfDue`).
    sessions_ended: u64 = 0,
};

/// Where a Host stands against its memory limit. An application reads it
/// to show, record or act on. The Host logs nothing.
pub const Standing = struct {
    /// The bytes the Host counts now.
    allocated: u64,
    /// The limits, or null for a Host with none.
    limits: ?Allocator.Limits,
    /// The Host holds calls that start new work and refuses new sessions.
    refusing: bool,
    /// Sessions that wait for memory now, with input to read or output to send.
    sessions_held: u32,
    counts: Counts,
};

/// Read where this Host stands. It visits every session once.
pub fn standing(host: *const Host) Standing {
    var held: u32 = 0;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        if (waitsForRoom(session.*) and session.*.canServeInput()) held += 1;
    }
    const memory = host.memory;
    return .{
        .allocated = if (memory) |counted| counted.allocated() else 0,
        .limits = if (memory) |counted| counted.limitsNow() else null,
        .refusing = refusing(host) != null,
        .sessions_held = held,
        .counts = host.memory_state.counts,
    };
}

/// Whether the limit refuses new work now, would once `bytes` more were
/// allocated, or has no place for them.
pub fn mayRefuseWithin(host: *const Host, bytes: usize) bool {
    const memory = host.memory orelse return false;
    if (memory.refusesNew()) return true;
    const limits = memory.limitsNow() orelse return false;
    return memory.inUse() +| bytes >= limits.soft or !memory.places(bytes);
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
/// memory limit (`HostSession.resumeAtDrain`), once it is due
/// (`heldCanResume`). Each session's flush seat was reserved when it
/// registered, so this allocates nothing. It visits every session once.
/// A session whose next frame was held as new work, and would be held
/// again, keeps waiting and is handed no flush
/// (`stream_feed.frontStaysHeld`). Any other frame that is offered again
/// and still cannot be read is held again by its own refusal.
pub fn wakeHeld(host: *Host) void {
    _ = offerHeld(host);
}

/// `wakeHeld`, saying whether any session was handed its flush.
fn offerHeld(host: *Host) bool {
    if (!heldCanResume(host)) return false;
    host.memory_state.held = false;
    host.memory_state.offer = .untimed;
    // Sessions are offered in turn, starting after the one offered first
    // last time, so the room that comes back does not always go to the
    // same session.
    var offered = false;
    var ranges = host.sessions.valueRanges(host.memory_state.turn);
    for (&ranges) |*sessions| {
        while (sessions.next()) |session| {
            const room = &session.*.room;
            if (!room.held()) continue;
            // Queued output is taken whatever the input behind it waits for.
            // A frame that would be held again is refused again here, with
            // no flush to say so.
            if (!room.output and stream_feed.frontStaysHeld(session.*) and !session.*.served.hasOutbound()) {
                host.memory_state.held = true;
                refused(session.*);
                continue;
            }
            room.input = false;
            room.output = false;
            host_pump.scheduleFeedResume(host, session.*);
            if (!offered) host.memory_state.turn = @intCast(sessions.at);
            offered = true;
        }
    }
    return offered;
}

/// Whether held input is offered again at the next action drain. The
/// limit has stopped refusing, or the time to offer it again has come
/// (`progressMemory`). A Host that still refuses offers held input at the
/// pace an embedder offers bytes it was refused (`vocab.memory_retry_ms`),
/// so a frame that may be read up to the hard limit is read once it fits
/// and a drain never offers unchanged input twice.
pub fn heldCanResume(host: *const Host) bool {
    return host.memory_state.held and (host.memory_state.offer == .due or refusing(host) == null);
}

/// How long until input the Host holds is offered again: `-1` when none
/// waits that way, and zero when an action drain is due now. Input held
/// after the limit stopped refusing keeps the pace, so it is never left
/// without a time.
fn offerWaitMs(host: *Host, now_ms: i64) i64 {
    if (!host.memory_state.held) {
        host.memory_state.offer = .untimed;
        return -1;
    }
    const due_ms = switch (host.memory_state.offer) {
        .untimed => now_ms +| vocab.memory_retry_ms,
        .at => |due_ms| due_ms,
        .due => return 0,
    };
    if (now_ms < due_ms) {
        host.memory_state.offer = .{ .at = due_ms };
        return due_ms -| now_ms;
    }
    host.memory_state.offer = .due;
    return 0;
}

/// The nearest time `progressMemory` has work, on the embedder's clock,
/// which reads `now_ms`. An offer or a session's end that is due waits only
/// for an action drain, so its time is now.
pub fn dueMs(host: *const Host, now_ms: i64) ?i64 {
    if (host.memory_state.end != .no) return now_ms;
    const offer_ms: ?i64 = switch (host.memory_state.offer) {
        .untimed => null,
        .due => now_ms,
        .at => |due_ms| due_ms,
    };
    const patience_ms = patienceDueMs(host) orelse return offer_ms;
    return @min(patience_ms, offer_ms orelse patience_ms);
}
