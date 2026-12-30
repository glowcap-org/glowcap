//! The Host's memory limit: the room a frame needs, the limits an embedder
//! sets, and the input that waits for room.
//!
//! A Host built with `Host.initLimited` allocates through one
//! `pressure.Allocator`. This owner sizes its limits against the largest
//! frame a session may send, says when the limit refuses new work, and wakes
//! the sessions whose held input waited for it. When input stays refused it
//! weighs relief against disrupting ongoing work. `session/stream_feed.zig`
//! sorts each frame under the limit.

const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const admission = @import("admission.zig");
const host_action = @import("action.zig");
const holdings = @import("holdings.zig");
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

pub const sessionHeldBytes = holdings.sessionHeldBytes;
pub const underFloor = holdings.underFloor;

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
    if (host.memory_state.held != 0) host.memory_state.offer = .due;
}

/// Pass on the result of a feed or resume its embedder made for `session`,
/// noting one that was refused for memory.
pub fn noting(session: *host_mod.HostSession, result: anytype) @TypeOf(result) {
    return result catch |err| {
        if (err == error.OutOfMemory) markRefused(session, .input);
        return err;
    };
}

/// Mark a refusal only under a live limit. Queued output waits for
/// the Host to offer it again, even when it belongs to a closing session.
pub inline fn markRefused(session: *host_mod.HostSession, cause: host_mod.HostSession.Wait.Cause) void {
    // Repeated input offers cannot restart a wait. A write must still
    // enroll another flush after each failed attempt to seal its frame.
    if (cause != .write_buffer and session.room.wait.mark(cause) != .none) return;
    // Output the Host could not put on the wire tells us nothing about
    // the transport's ability to drain it, even if the retry succeeds.
    if (cause == .write_buffer) session.undrained_bytes = 0;
    if (refusing(session.host) == null) return;
    if (cause == .write_buffer) {
        hold(session);
        session.room.output = true;
    }
    if (!session.canServeInput()) return;
    session.room.wait = session.room.wait.after(.{ .refused = cause });
    const state = &session.host.memory_state;
    if (state.wait == .idle) state.wait = .pending;
}

fn hold(session: *host_mod.HostSession) void {
    if (session.room.held()) return;
    const state = &session.host.memory_state;
    state.retries.set(foundation.handle_table.index(session.peer_handle));
    state.held += 1;
}

/// Retire the retry before its row can be reused. Offering the session
/// hands both directions to a single flush.
pub fn cancelRetry(session: *host_mod.HostSession) void {
    if (!session.room.held()) return;
    const state = &session.host.memory_state;
    state.retries.unset(foundation.handle_table.index(session.peer_handle));
    state.held -= 1;
    if (state.held == 0) state.offer = .untimed;
    session.room.input = false;
    session.room.output = false;
}

/// A frame consumed the held input. A blocked sealed write still needs
/// its retry even when this read succeeded.
pub fn frameRead(session: *host_mod.HostSession) void {
    session.room.wait = session.room.wait.after(.frame_read);
    if (!session.room.input) return;
    if (!session.room.output) return cancelRetry(session);
    session.room.input = false;
}

/// Whether `session` waits for memory, so an allocation the limit refused
/// may be its own.
pub fn waitsForRoom(session: *const host_mod.HostSession) bool {
    return session.room.held() or !session.room.wait.isIdle();
}

/// The buffer `markRefused` waited for was made, or nothing needs it any
/// longer, so its wait is over.
pub fn bufferMade(session: *host_mod.HostSession, buffer: host_mod.HostSession.Wait.Cause) void {
    if (buffer == .write_buffer and session.room.output) {
        if (session.room.input) session.room.output = false else cancelRetry(session);
    }
    session.room.wait = session.room.wait.after(.{ .ended = buffer });
}

/// `session` holds input the limit refused, with no
/// caller to offer it again. The Host hands the session its flush once
/// there is room (`wakeHeld`), and the refusal starts a wait as a refused
/// feed does.
pub fn holdForRoom(session: *host_mod.HostSession) void {
    hold(session);
    session.room.input = true;
    markRefused(session, .input);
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
/// After `Options.memory_patience_ms` of continuous refusal an action
/// drain can end one session (`endSessionIfDue`). The Host measures how
/// much of each session's encoded output survived that wait. It cannot
/// tell whether a transport or its partner delayed the drain.
///
/// A wait is measured from the first call after it began. Input refused
/// while another wait is measured joins the next one, so it may wait up to
/// twice that long. A wait ends when a frame of its session is read, when
/// the session ends, or when a wait runs out and the Host has room, and
/// every wait starts over when the Host ends a session. Between waits
/// this also observes recovery. When a wait begins and each time one runs
/// out it visits the sessions to mark waits and sample output.
pub fn progressMemory(host: *Host, now_ms: i64) i64 {
    const state = &host.memory_state;
    if (state.recovery != .ready and state.recovery != .closing)
        state.recovery.observe(now_ms, host.opts.memory_patience_ms, refusing(host) != null);
    const offer_ms = offerWaitMs(host, now_ms);
    const end_ms = endWaitMs(host, now_ms);
    if (offer_ms < 0 or end_ms < 0) return @max(offer_ms, end_ms);
    return @min(offer_ms, end_ms);
}

/// How long until a wait for memory runs out: `-1` when none is measured,
/// and zero when the drain that ends a session is due.
fn endWaitMs(host: *Host, now_ms: i64) i64 {
    const state = &host.memory_state;
    if (state.wait == .idle) {
        // No session waits for an allocation the limit refused.
        if (host.memory) |memory| memory.forgetUnmet();
        return -1;
    }
    if (host.memory_state.ending()) return 0;
    if (patienceDueMs(host)) |due_ms| if (now_ms < due_ms) return due_ms -| now_ms;
    const still = refusing(host) != null;
    const starting = state.wait == .pending;
    // A drained tail holds only spare capacity between reads. A callback
    // may still be inside a read, with room reserved for its suffix.
    const reclaim = still and !host.withinCallback();
    var relieved = false;
    var waits = false;
    var held = false;
    var due = false;
    var write_due = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        const s = session.*;
        const tail = &s.feed_tail;
        if (reclaim and !relieved and tail.buf.len != 0 and !tail.isActive()) {
            tail.deinit(host.allocator);
            relieved = refusing(host) == null;
        }
        const live = s.canServeInput();
        held = held or (live and s.room.held());
        if (!still or !live) {
            stopWait(s);
            continue;
        }
        due = due or s.room.wait.isDue();
        // A previous retry may already have handed a flush to the
        // embedder. The wait, not the retry slot, owns the deadline.
        write_due = write_due or s.room.wait.mark(.write_buffer) == .through;
        waits = waits or !s.room.wait.isIdle();
        // No prior sample is needed on the first refusal. Take this one
        // here so the common case visits each session just once.
        if (starting) measureWait(s);
    }
    // Relief cancels even a deadline reached during this scan. Otherwise,
    // when only newer refusals remain, measure them from this boundary.
    if (relieved or (!starting and waits and !due)) {
        sessions = host.sessions.valueIterator();
        while (sessions.next()) |session| {
            if (relieved) stopWait(session.*) else measureWait(session.*);
        }
    }
    if (relieved or !waits) {
        state.wait = if (held) .pending else .idle;
        return if (relieved and held) 0 else -1;
    }
    if (due) {
        state.wait = if (write_due) .write_due else .due;
        return 0;
    }
    state.wait = .measuring;
    state.wait_since_ms = now_ms;
    if (state.recovery == .returning) state.recovery.returning = host.memory.?.inUse();
    return host.opts.memory_patience_ms;
}

fn stopWait(session: *host_mod.HostSession) void {
    session.room.wait = session.room.wait.after(.stopped);
    session.undrained_bytes = 0;
}

fn measureWait(session: *host_mod.HostSession) void {
    session.room.wait = session.room.wait.after(.measured);
    session.undrained_bytes = holdings.queuedOutput(session);
}

/// The time at which the wait being measured runs out, on the embedder's
/// clock. It follows `Options.memory_patience_ms` as it is set now, so a
/// change applies to input that is already waiting.
fn patienceDueMs(host: *const Host) ?i64 {
    const state = &host.memory_state;
    if (state.wait != .measuring) return null;
    return state.wait_since_ms +| host.opts.memory_patience_ms;
}

/// Prepare the next action. A batch-oriented embedder can take all its
/// FLUSH actions before running a single writer. End that batch once
/// after the final write offer. A peek never spends this boundary.
pub fn yieldBeforeClose(host: *Host, comptime take: bool) bool {
    const state = &host.memory_state;
    if (!state.ending()) return false;
    if (state.wait == .due or state.wait == .write_due) {
        // A writer may already have its FLUSH. An input offer that
        // queued nothing is still owed after older actions make room.
        if (state.wait == .write_due) state.wait = .flushing;
        if (state.held != 0 and refusing(host) != null) {
            state.offer = .due;
            if (offerHeld(host)) {
                if (state.wait == .due) state.wait = .offered;
                return false;
            }
        }
    }
    // A dial waits for the same memory. Other queued actions may still
    // give it back, so let them leave before deciding.
    if (!host_action.onlyDialsQueued(host)) return false;
    if (state.wait == .flushing) {
        if (take) state.wait = .offered;
        return true;
    }
    endSessionIfDue(host);
    return false;
}

/// End one session when a session's input stayed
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
fn endSessionIfDue(host: *Host) void {
    const memory = if (host.memory_state.recovery == .closing) null else host.memory;
    var selection = if (memory) |limit|
        holdings.Selection.init(limit.refusal(), host.opts.memory_session_floor_bytes, host.memory_state.recovery)
    else
        holdings.Selection{};
    // Input the Host holds itself still waits when this ends, and
    // `progressMemory` starts its next wait.
    var holds_work = false;
    // The wait that ran out ended if the last offer read its input.
    var still_waits = false;
    // Input refused during that wait keeps its place in the next one.
    var later_waits = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        const s = session.*;
        const live = s.canServeInput();
        const wait = s.room.wait;
        still_waits = still_waits or (live and wait.isDue());
        selection.consider(s, live);
        s.room.wait = wait.after(.restarted);
        later_waits = later_waits or (live and !s.room.wait.isIdle());
        holds_work = holds_work or (live and s.room.held());
        s.undrained_bytes = 0;
    }
    host.memory_state.wait = if (holds_work or later_waits) .pending else .idle;
    if (!still_waits) return;
    const session = selection.winner() orelse return;
    const limit = memory orelse return;
    host.memory_state.recovery = .{ .closing = session };
    host.memory_state.counts.sessions_ended +%= 1;
    const waited = waitsForRoom(session);
    {
        const freeing = limit.beginFreeing();
        defer freeing.end();
        host_pump.condemnDeferred(host, session, .resource_exhausted, "session ended to give memory back", error.OutOfMemory);
    }
    // The session that asked for rows may be the one ended. Any other asks
    // again at its next offer.
    if (waited) limit.forgetUnmet();
    if (session.lifecyclePhase() == .cancel_pending) host_pump.finishCancellation(host, session);
}

/// What a Host keeps about input that waits for its memory limit.
pub const State = struct {
    /// Number of marked slots. No bitmap walk on an idle action drain.
    held: u32 = 0,
    /// One bit per session slot, reserved at mint. A read and a write
    /// blocked together share one retry and leave the set together.
    retries: std.bit_set.Dynamic = .{},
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
    /// Only a measuring wait reads the clock. On expiry the action drain
    /// gets one last offer before it may close a session.
    wait: enum { idle, pending, measuring, due, write_due, flushing, offered } = .idle,
    wait_since_ms: i64 = 0,
    /// Whether a previous close has given lasting relief.
    recovery: holdings.Recovery = .ready,
    /// What the limit has cost since the Host began (`standing`).
    counts: Counts = .{},

    pub fn ending(self: *const State) bool {
        return switch (self.wait) {
            .idle, .pending, .measuring => false,
            .due, .write_due, .flushing, .offered => true,
        };
    }
};

/// What a Host's memory limit has cost since the Host began.
pub const Counts = struct {
    /// Sessions refused as they opened, because the Host refused new work.
    sessions_refused: u64 = 0,
    /// Sessions ended to give memory back (`endSessionIfDue`).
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
/// registered, so this allocates nothing. Only marked sessions are visited.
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
    host.memory_state.offer = .untimed;
    // Sessions are offered in turn, starting after the one offered first
    // last time, so the room that comes back does not always go to the
    // same session.
    var offered = false;
    var remaining = host.memory_state.held;
    var ranges = host.sessions.valueRanges(host.memory_state.turn);
    for (&ranges) |*sessions| {
        if (remaining == 0) break;
        var marked = sessions.marked(host.memory_state.retries);
        while (remaining != 0) : (remaining -= 1) {
            const session = (marked.next() orelse break).*;
            std.debug.assert(session.room.held());
            // Queued output is taken whatever the input behind it waits for.
            // A frame that would be held again is refused again here, with
            // no flush to say so.
            if (!session.room.output and stream_feed.frontStaysHeld(session) and !session.served.hasOutbound()) {
                markRefused(session, .input);
                continue;
            }
            cancelRetry(session);
            host_pump.scheduleFeedResume(host, session);
            if (!offered) host.memory_state.turn = @intCast(sessions.at);
            offered = true;
        }
    }
    std.debug.assert(remaining == 0);
    return offered;
}

/// Whether held input is offered again at the next action drain. The
/// limit has stopped refusing, or the time to offer it again has come
/// (`progressMemory`). A Host that still refuses offers held input at the
/// pace an embedder offers bytes it was refused (`vocab.memory_retry_ms`),
/// so a frame that may be read up to the hard limit is read once it fits
/// and a drain never offers unchanged input twice.
pub fn heldCanResume(host: *const Host) bool {
    return host.memory_state.held != 0 and (host.memory_state.offer == .due or refusing(host) == null);
}

/// How long until input the Host holds is offered again: `-1` when none
/// waits that way, and zero when an action drain is due now. Input held
/// after the limit stopped refusing keeps the pace, so it is never left
/// without a time.
fn offerWaitMs(host: *Host, now_ms: i64) i64 {
    if (host.memory_state.held == 0) {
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
    if (host.memory_state.ending()) return now_ms;
    const offer_ms: ?i64 = switch (host.memory_state.offer) {
        .untimed => null,
        .due => now_ms,
        .at => |due_ms| due_ms,
    };
    const patience_ms = patienceDueMs(host) orelse return offer_ms;
    return @min(patience_ms, offer_ms orelse patience_ms);
}
