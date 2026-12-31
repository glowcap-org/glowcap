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
const frame_room = @import("frame_room.zig");

const host_mod = @import("../host.zig");
const admission = @import("admission.zig");
const host_action = @import("action.zig");
const holdings = @import("holdings.zig");
const host_pump = @import("pump.zig");
const vocab = @import("../vocab.zig");
const stream_feed = @import("session/stream_feed.zig");

const Host = host_mod.Host;
const Allocator = foundation.pressure.Allocator;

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
    const room = frame_room.memoryBandFor(largestFrameCap(self, self.opts.limits.max_frame_bytes));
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
    return apply(memory, if (limit) |bytes| try frame_room.memoryLimitsUnder(bytes, cap) else null);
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
    if (!frame_room.roomFits(limits, largestFrameCap(self, self.opts.limits.max_frame_bytes))) return error.InvalidMemoryLimit;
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
    observe(session);
    session.room.wait = session.room.wait.after(.{ .refused = cause });
    const state = &session.host.memory_state;
    if (state.wait == .idle) state.wait = .pending;
}

fn observe(session: *host_mod.HostSession) void {
    session.host.memory_state.observed.set(foundation.handle_table.index(session.peer_handle));
}

pub fn forgetSession(session: *host_mod.HostSession) void {
    cancelRetry(session);
    if (session.host.memory != null) session.host.memory_state.observed.unset(foundation.handle_table.index(session.peer_handle));
}

fn hold(session: *host_mod.HostSession) void {
    if (session.room.held()) return;
    observe(session);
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
    if (session.room.wait.isIdle() and session.undrained_bytes == 0)
        state.observed.unset(foundation.handle_table.index(session.peer_handle));
}

/// A frame consumed the held input. A blocked sealed write still needs
/// its retry even when this read succeeded.
pub fn frameRead(session: *host_mod.HostSession) void {
    session.room.wait = session.room.wait.after(.frame_read);
    cancelInputRetry(session);
}

fn cancelInputRetry(session: *host_mod.HostSession) void {
    if (!session.room.input) return;
    if (!session.room.output) return cancelRetry(session);
    session.room.input = false;
}

/// The buffer `markRefused` waited for was made, or nothing needs it any
/// longer, so its wait is over.
pub fn bufferMade(session: *host_mod.HostSession, buffer: host_mod.HostSession.Wait.Cause) void {
    if (buffer == .input) cancelInputRetry(session);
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
/// after each drain, after changing patience and when a feed, resume or
/// outbound take waits for memory. Call again within the delay it returns.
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
/// twice that long. Accepting a partial frame ends its input wait even if
/// the next byte has yet to arrive. Observing room or ending a session
/// for memory starts the measurement over. Between waits
/// this also observes recovery. When a wait begins and each time one runs
/// out it visits the sessions to mark waits and sample output.
pub fn progressMemory(host: *Host, now_ms: i64) i64 {
    const state = &host.memory_state;
    // Resolve a previous quiet interval before choosing what to sample.
    if (state.recovery == .clear_since)
        state.recovery.observe(now_ms, host.opts.memory_patience_ms, refusing(host) != null);
    const offer_ms = offerWaitMs(host, now_ms);
    const end_ms = endWaitMs(host, now_ms);
    // A clock returning -1 may never be called again. Retire a request
    // nobody will repeat on the tick that ends the last wait.
    if (state.wait == .idle and state.held == 0) {
        if (host.memory) |memory| memory.forgetUnmet();
    }
    // Trimming buffers or forgetting an abandoned request can itself
    // restore room on the last reading before the next refusal.
    if (state.recovery == .returning or state.recovery == .unrelieved)
        state.recovery.observe(now_ms, host.opts.memory_patience_ms, refusing(host) != null);
    if (offer_ms < 0 or end_ms < 0) return @max(offer_ms, end_ms);
    return @min(offer_ms, end_ms);
}

/// How long until a wait for memory runs out: `-1` when none is measured,
/// and zero when the drain that ends a session is due.
fn endWaitMs(host: *Host, now_ms: i64) i64 {
    const state = &host.memory_state;
    if (state.wait == .idle) {
        // After an ending, a retry can still be owed without a new
        // refusal. Only that retry can start another measurement.
        if (state.held != 0) return if (refusing(host) == null) 0 else -1;
        return -1;
    }
    // Room observed even between deadlines breaks continuous refusal.
    // Clear every mark before a later refusal can inherit this deadline.
    if (refusing(host) == null) return relief(host);
    if (state.ending()) return 0;
    if (state.wait == .writer_sent) {
        // Time spent delivering the batch is not a writer turn.
        state.wait = .{ .writing = now_ms };
    }
    if (decisionDueMs(host)) |due_ms| if (now_ms < due_ms) return due_ms -| now_ms;
    if (state.wait == .writing) {
        state.wait = .offered;
        return 0;
    }
    const starting = state.wait == .pending;
    // A return to pressure cannot become a fresh incident until the
    // clock observes relief. Only fresh incidents weigh queued output.
    const sample = state.recovery == .ready;
    // A drained tail holds only spare capacity between reads. A callback
    // may still be inside a read, with room reserved for its suffix.
    const reclaim = !host.withinCallback();
    var waits = false;
    var due = false;
    var write_due = false;
    var sessions = host.sessions.valueIterator();
    while (sessions.next()) |session| {
        const s = session.*;
        const tail = &s.feed_tail;
        if (reclaim) {
            const spare = tail.buf.len != 0 and !tail.isActive();
            if (spare) tail.deinit(host.allocator);
            const trimmed = if (s.sealed) |channel| channel.trimInbound(host.allocator) else false;
            if ((spare or trimmed) and refusing(host) == null) return relief(host);
        }
        // An unmarked session can contribute output to a new sample,
        // but cannot affect expiry. Never dirty its shell at expiry.
        if (s.room.wait.isIdle()) {
            if (starting and sample) sampleOutput(s);
            continue;
        }
        if (!s.canServeInput()) {
            stopWait(s);
            continue;
        }
        due = due or s.room.wait.isDue();
        // A previous retry may already have handed a flush to the
        // embedder. The wait, not the retry slot, owns the deadline.
        write_due = write_due or s.room.wait.mark(.write_buffer) == .through;
        waits = true;
        // No prior sample is needed on the first refusal. Take this one
        // here so the common case visits each session just once.
        if (starting) measureWait(s, sample);
    }
    if (!waits) {
        clearObservations(host);
        return -1;
    }
    // Only newer refusals remain. Measure them from this boundary.
    if (!starting and !due) {
        sessions = host.sessions.valueIterator();
        while (sessions.next()) |session| measureWait(session.*, sample);
    }
    if (due) {
        if (write_due) {
            // Offer every due writer one last, shared retry interval.
            state.wait = .flushing;
            if (state.held != 0) state.offer = .due;
        } else state.wait = .due;
        return 0;
    }
    state.wait = .{ .measuring = now_ms };
    if (state.recovery == .returning) state.recovery.returning = host.memory.?.inUse();
    return host.opts.memory_patience_ms;
}

// The clock and the drain observe the same return of room. Every mark
// ends, including newer refusals. Held bytes still need their offer.
fn relief(host: *Host) i64 {
    clearObservations(host);
    return if (host.memory_state.held != 0) 0 else -1;
}

fn clearObservations(host: *Host) void {
    var all = host.sessions.valueIterator();
    var sessions = all.marked(host.memory_state.observed);
    while (sessions.next()) |session| stopWait(session.*);
    host.memory_state.wait = .idle;
}

fn stopWait(session: *host_mod.HostSession) void {
    session.room.wait = session.room.wait.after(.stopped);
    session.undrained_bytes = 0;
    if (!session.room.held()) session.host.memory_state.observed.unset(foundation.handle_table.index(session.peer_handle));
}

fn sampleOutput(session: *host_mod.HostSession) void {
    const bytes = holdings.queuedOutput(session);
    if (bytes != 0) observe(session);
    if (bytes != session.undrained_bytes) session.undrained_bytes = bytes;
}

fn measureWait(session: *host_mod.HostSession, sample: bool) void {
    session.room.wait = session.room.wait.after(.measured);
    if (sample) sampleOutput(session);
}

/// Patience changes apply while measuring. Once the Host offers
/// a final write, its deadline cannot move.
fn decisionDueMs(host: *const Host) ?i64 {
    const state = &host.memory_state;
    return switch (state.wait) {
        .measuring => |since| since +| host.opts.memory_patience_ms,
        .writing => |since| since +| vocab.memory_retry_ms,
        else => null,
    };
}

/// A driver retaining refused input outside the Host owes its last
/// retry at this boundary, before the clock authorizes selection.
pub fn memoryDecisionDue(host: *const Host, now_ms: i64) bool {
    const due = decisionDueMs(host) orelse return false;
    return now_ms >= due and refusing(host) != null;
}

/// Prepare the next action. A batch-oriented embedder can take all its
/// FLUSH actions before running a single writer. End that batch once
/// after the final write offer. A peek never spends this boundary.
pub fn yieldBeforeClose(host: *Host, comptime take: bool) bool {
    const state = &host.memory_state;
    if (!state.ending()) return false;
    const limit = refusing(host) orelse {
        _ = relief(host);
        return false;
    };
    if (host_action.preferRelief(host)) return false;
    // A final offer or close can itself queue work behind the dials.
    defer _ = host_action.preferRelief(host);
    if (state.wait == .due and state.held != 0) {
        state.offer = .due;
        if (offerHeld(host)) {
            state.wait = .offered;
            return false;
        }
    }
    if (state.wait == .flushing) {
        if (offerHeld(host)) return false;
        if (take) state.wait = .writer_sent;
        return true;
    }
    endSessionIfDue(host, limit);
    return false;
}

/// A successful last offer can leave the Host above soft with nobody
/// still waiting. Start at the first session offered, then wrap. The
/// cursor can be stale, so only a complete miss can rule out selection.
fn stillDue(host: *const Host) bool {
    var ranges = host.sessions.valueRanges(host.memory_state.turn -| 1);
    for (&ranges) |*sessions| {
        var marked = sessions.marked(host.memory_state.observed);
        while (marked.next()) |entry| {
            const session = entry.*;
            if (session.room.wait.isDue() and session.canServeInput()) return true;
        }
    }
    return false;
}

/// End one session when a session's input stayed
/// refused (`progressMemory`) and the limit still refuses. The measure is taken
/// here and nowhere else, one pass over each session's tables, so no
/// allocation pays for it. The session ends as one that ran out of memory:
/// the Host tries to send a resource-exhausted abort from the room kept
/// for work that frees memory. Its embedder reads the cause. It retires
/// here, outside that room and ahead of the sessions the pump would serve
/// first, so its CLOSE never waits behind work that is short of memory.
/// What it held comes back as its embedder releases it, so no other session
/// is ended before that release, and every session's wait starts over.
/// Top-level, at an action drain.
fn endSessionIfDue(host: *Host, limit: *Allocator) void {
    const state = &host.memory_state;
    const rank = state.recovery != .closing and (state.wait != .offered or stillDue(host));
    var selection = if (rank)
        holdings.Selection.init(limit.refusal(), host.opts.memory_session_floor_bytes, state.recovery)
    else
        holdings.Selection{};
    // The wait that ran out ended if the last offer read its input.
    var still_waits = false;
    // Input refused during that wait keeps its place in the next one.
    var later_waits = false;
    // Ranking needs every holding, even a quiet session's. Keep
    // bitmap probes out of that walk. Cleanup needs only marked slots.
    if (rank) {
        var sessions = host.sessions.valueIterator();
        while (sessions.next()) |session| selection.consider(session.*);
    }
    var all = host.sessions.valueIterator();
    var marked = all.marked(state.observed);
    while (marked.next()) |session| {
        const s = session.*;
        const wait = s.room.wait;
        if (wait.isIdle() or !s.canServeInput()) {
            stopWait(s);
            continue;
        }
        still_waits = still_waits or wait.isDue();
        s.room.wait = wait.after(.restarted);
        if (s.room.wait.isIdle()) {
            stopWait(s);
        } else {
            s.undrained_bytes = 0;
            later_waits = true;
        }
    }
    state.wait = if (later_waits) .pending else .idle;
    if (!still_waits) return;
    const winner = selection.winner() orelse return;
    const session = winner.session;
    state.recovery = .{ .closing = session };
    state.counts.sessions_ended +%= 1;
    // Selection is final and this action drain owns the input. Give
    // its storage back before allocating the last outbound frame.
    cancelInputRetry(session);
    session.feed_tail.deinit(host.allocator);
    if (session.sealed) |channel| channel.discardInbound(host.allocator);
    {
        const freeing = limit.beginFreeing();
        defer freeing.end();
        host_pump.condemnDeferred(host, session, .resource_exhausted, "session ended to give memory back", error.OutOfMemory);
    }
    // The session that asked for rows may be the one ended. Any other asks
    // again at its next offer.
    if (winner.waited) limit.forgetUnmet();
    if (session.lifecyclePhase() == .cancel_pending) host_pump.finishCancellation(host, session);
}

/// What a Host keeps about input that waits for its memory limit.
pub const State = struct {
    /// Number of marked slots. No bitmap walk on an idle action drain.
    held: u32 = 0,
    /// One bit per session slot, reserved at mint. A read and a write
    /// blocked together share one retry and leave the set together.
    retries: std.bit_set.Dynamic = .{},
    /// Superset of waits, retries and sampled output. A successful
    /// last offer can retire these without ranking unrelated sessions.
    observed: std.bit_set.Dynamic = .{},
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
    /// Only timed phases carry an origin. A retry (offer) can be
    /// outstanding independently of a wait for continuous refusal.
    wait: union(enum) {
        idle,
        pending,
        measuring: i64,
        due,
        flushing,
        writer_sent,
        writing: i64,
        offered,
    } = .idle,
    /// Whether a previous close has given lasting relief.
    recovery: holdings.Recovery = .ready,
    /// What the limit has cost since the Host began (`standing`).
    counts: holdings.Counts = .{},

    /// A terminal driver no longer advances either operational clock.
    pub fn disarm(self: *State) void {
        self.wait = .idle;
        self.offer = .untimed;
    }

    pub fn ending(self: *const State) bool {
        return switch (self.wait) {
            .idle, .pending, .measuring, .writer_sent, .writing => false,
            .due, .flushing, .offered => true,
        };
    }
};

pub const standing = holdings.standing;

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
    if (host.memory_state.ending() or host.memory_state.wait == .writer_sent) return now_ms;
    const offer_ms: ?i64 = switch (host.memory_state.offer) {
        .untimed => null,
        .due => now_ms,
        .at => |due_ms| due_ms,
    };
    const patience_ms = decisionDueMs(host) orelse return offer_ms;
    return @min(patience_ms, offer_ms orelse patience_ms);
}
