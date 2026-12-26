//! Close policy for the byte-fed Host core: owner admission seals, finite
//! deadline expiry, cancellation escalation, per-session close progression,
//! and the quiescence transition to terminal state.
//!
//! One of `host.zig`'s responsibilities, kept in its own file. The `Host` owns
//! every lifecycle field and presents these functions as its own methods
//! through the alias table in `host.zig`. Adapters only start close, advance
//! time, and observe the resulting state.

const std = @import("std");
const builtin = @import("builtin");

const model = @import("model");
const engine = @import("engine");

const sparse_index = @import("../sparse_index.zig");
const host_mod = @import("../host.zig");
const close_mod = @import("../close.zig");
const host_pump = @import("pump.zig");
const host_action = @import("action.zig");
const host_sessions = @import("../sessions.zig");
const session_ended = @import("session/ended.zig");
const publication_lookup = @import("../publication_lookup.zig");
const enliven_mod = @import("../enliven.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;

/// Application-owner lifecycle. CapTP session protocol state remains
/// authoritative in each session and is not represented here.
pub const LifecyclePhase = enum {
    active,
    finishing,
    terminating,
    closed,

    /// Whether the Host still admits work: active, or finishing what it
    /// admitted.
    pub fn serving(self: LifecyclePhase) bool {
        return switch (self) {
            .active, .finishing => true,
            .terminating, .closed => false,
        };
    }
};

/// Inline Host lifecycle state. `pub` is cross-file visibility for the Host
/// aggregate. Consumers reach only `Host.LifecyclePhase`.
pub const Lifecycle = union(LifecyclePhase) {
    active: void,
    finishing: ?i64,
    terminating: struct {
        abort_kind: model.AbortKind,
        sessions_started: bool = false,
        timed_out: bool,
    },
    closed: struct { timed_out: bool },
};

/// The finishing sessions of one Host. An active session has no row here and
/// pays nothing. Each finishing session has one: its place in the order the
/// finishes began, and the seat of its deadline. A finite finish alone also
/// pays for that heap seat, which lets cancellation remove any deadline
/// without a search, a tombstone, or a later allocation. Ordinary turns read
/// the minimum without walking sessions. The session owns its close outcome.
pub const SessionFinishes = struct {
    const Deadline = struct { peer: engine.PeerHandle, at: i64 };
    const Finish = struct {
        /// How many finishes began before this one, on this Host.
        order: u64,
        /// How many Node actions will have left the queue once the one this
        /// finish waits for has run (`pump/owed.finishWaits`).
        awaits_taken: u64 = 0,
        /// The deadline's seat in `deadlines`, or null for an unbounded finish.
        seat: ?u32,
    };
    const Rows = std.AutoHashMapUnmanaged(engine.PeerHandle, Finish);
    /// How many finishes have begun. An operation queued on a promise keeps
    /// the count it saw (`Row.PendingOperation.finishes_seen`), which tells
    /// the session it goes to whether it queued before that session's finish.
    begun: u64 = 0,
    rows: Rows = .empty,
    deadlines: std.ArrayList(Deadline) = .empty,

    pub fn deinit(self: *SessionFinishes, allocator: std.mem.Allocator) void {
        self.rows.deinit(allocator);
        self.deadlines.deinit(allocator);
    }

    // Reserve before changing phase. Only finishing sessions may have a row,
    // and an allocation failure must leave admission open.
    fn begin(self: *SessionFinishes, allocator: std.mem.Allocator, session: *HostSession, deadline: ?i64) !void {
        const peer = session.peer_handle;
        const seat = self.deadlines.items.len;
        if (deadline != null) try self.deadlines.ensureUnusedCapacity(allocator, 1);
        try self.rows.putNoClobber(allocator, peer, .{
            .order = self.begun,
            .seat = if (deadline != null) @intCast(seat) else null,
        });
        self.begun += 1;
        session.control.phase = .finishing;
        if (deadline) |at| {
            _ = self.deadlines.addOneAssumeCapacity();
            self.place(seat, .{ .peer = peer, .at = at });
        }
    }

    /// Whether finishing session `peer` still carries an operation that saw
    /// `finishes_seen` finishes begin before it queued: one queued before its
    /// own finish began.
    pub fn carries(self: *const SessionFinishes, peer: engine.PeerHandle, finishes_seen: u64) bool {
        return finishes_seen <= self.rows.get(peer).?.order;
    }

    fn nearest(self: *const SessionFinishes) ?i64 {
        return if (self.deadlines.items.len == 0) null else self.deadlines.items[0].at;
    }

    fn put(self: *SessionFinishes, seat: usize, deadline: Deadline) void {
        self.deadlines.items[seat] = deadline;
        self.rows.getPtr(deadline.peer).?.seat = @intCast(seat);
    }

    // Fill a hole after insertion or removal. Move each displaced deadline
    // once. Equal deadlines stay put, including during mass cancellation.
    fn place(self: *SessionFinishes, start: usize, deadline: Deadline) void {
        const items = self.deadlines.items;
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (items[parent].at <= deadline.at) break;
            self.put(index, items[parent]);
            index = parent;
        }
        if (index == start) {
            while (index < items.len / 2) {
                var child = index * 2 + 1;
                if (child + 1 < items.len and items[child + 1].at < items[child].at) child += 1;
                if (items[child].at >= deadline.at) break;
                self.put(index, items[child]);
                index = child;
            }
        }
        self.put(index, deadline);
    }

    /// Whether a repeated close ends the finish now. Repeating a finish
    /// preserves its original deadline. Expiry wins over cancellation at the
    /// same instant. An unbounded finish never expires.
    fn ends(self: *const SessionFinishes, session: *HostSession, now_ms: i64, cancel: bool) bool {
        const seat = self.rows.get(session.peer_handle).?.seat orelse return cancel;
        const due = now_ms >= self.deadlines.items[seat].at;
        if (due) session_ended.mark(session, .timed_out);
        return due or cancel;
    }

    fn expireDue(self: *SessionFinishes, host: *Host, now_ms: i64) void {
        while (self.nearest()) |deadline| {
            if (deadline > now_ms) return;
            const session = host.sessions.get(self.deadlines.items[0].peer).?;
            std.debug.assert(session.lifecyclePhase() == .finishing);
            session_ended.mark(session, .timed_out);
            startSessionCancellation(host, session);
        }
    }

    /// Drop the row of a session that finishes no longer. One without a row
    /// was not finishing.
    pub fn release(self: *SessionFinishes, allocator: std.mem.Allocator, peer: engine.PeerHandle) void {
        const removed = self.rows.fetchRemove(peer) orelse return;
        if (removed.value.seat) |seat| {
            const last = self.deadlines.pop().?;
            if (seat < self.deadlines.items.len) self.place(seat, last);
            if (self.deadlines.items.len == 0) sparse_index.trimEmptyList(&self.deadlines, allocator);
        }
        if (self.rows.count() == 0) sparse_index.settleEmptied(&self.rows, allocator);
    }
};

/// Seal application admission and begin terminal Host close. Finish waits for
/// already-admitted vows, deferred answers, and actions. Cancel moves directly
/// to terminal session shutdown. A later cancel escalates finish. Recording the
/// barrier is legal under the callback latch. The enclosing verb's `finishVerb`
/// remains the only driver of queued work and teardown.
pub fn beginClose(self: *Host, pending: close_mod.PendingWork, now_ms: i64) void {
    self.assertOwner();
    // Time already elapsed under the first request is authoritative. Apply its
    // deadline before a repeated cancel can otherwise erase timeout.
    _ = expireCloseAt(self, now_ms);
    switch (self.lifecycle) {
        .active => switch (pending) {
            .cancel => startTermination(self, .normal_shutdown, false),
            .finish => |budget| self.lifecycle = .{ .finishing = close_mod.deadlineFor(budget, now_ms) },
        },
        .finishing => if (pending == .cancel) startTermination(self, .normal_shutdown, false),
        .terminating, .closed => return,
    }
    _ = expireCloseAt(self, now_ms);
}

fn startTermination(self: *Host, abort_kind: model.AbortKind, timed_out: bool) void {
    self.lifecycle = .{ .terminating = .{
        .abort_kind = abort_kind,
        .timed_out = timed_out,
    } };
    // The Host's action ceiling holds room for every outstanding route's
    // cancellation, including dials whose callers have already detached.
    var cancellations = self.node.requestDialCancellations();
    while (cancellations.next()) |cancellation|
        self.actions.pushReserved(.{ .cancel_dial = .{
            .ticket = cancellation.pending,
            .route_index = cancellation.route_index,
        } });
    self.node.cancelPendingGifts();
}

fn driveClose(self: *Host) void {
    host_pump.pumpCommitted(self) catch |err| failClose(self, err);
}

/// The close's drive failed in a way no retry clears and no one session owns.
/// Every session still open ends with `err` as its cause, as after any
/// committed verb (`finishCommittedVerb`), and the close terminates. A drive
/// can close the Host and then fail. A closed Host holds no session and keeps
/// how it closed.
fn failClose(self: *Host, err: anyerror) void {
    if (self.lifecycle == .closed) return;
    host_sessions.condemnRemainingSessions(self, err, "host closing");
    switch (self.lifecycle) {
        .terminating => |*terminal| terminal.abort_kind = .other,
        .active, .finishing => startTermination(self, .other, false),
        .closed => unreachable,
    }
    _ = advanceCloseLifecycle(self);
}

/// Apply the caller's monotonic time to the Host close policy. Expiry is a
/// core-owned monotonic escalation. The caller performs no policy branch.
pub fn progressClose(self: *Host, now_ms: i64) HostError!void {
    try self.refuseReentry();
    try progressCloseAt(self, now_ms);
}

fn progressCloseAt(self: *Host, now_ms: i64) HostError!void {
    _ = expireCloseAt(self, now_ms);
    switch (lifecyclePhase(self)) {
        .active, .closed => {},
        .finishing, .terminating => driveClose(self),
    }
}

fn expireCloseAt(self: *Host, now_ms: i64) bool {
    const deadline = switch (self.lifecycle) {
        .finishing => |deadline| deadline orelse return false,
        else => return false,
    };
    if (now_ms < deadline) return false;
    startTermination(self, .normal_shutdown, true);
    return true;
}

fn closeDeadline(self: *const Host) ?i64 {
    return switch (self.lifecycle) {
        .finishing => |deadline| deadline,
        else => null,
    };
}

pub fn closeOutcome(self: *const Host, completion_reached: bool) close_mod.CloseOutcome {
    if (!completion_reached) return .pending;
    const timed_out = switch (self.lifecycle) {
        .terminating => |terminal| terminal.timed_out,
        .closed => |closed| closed.timed_out,
        .active, .finishing => return .pending,
    };
    return if (timed_out) .timed_out else .closed;
}

/// Seal one session's application admission and begin its terminal close.
/// Finish keeps protocol ingress live until the session's admitted operations
/// retire. Cancel commits the terminal verdict immediately.
pub fn beginSessionClose(
    self: *Host,
    session: *HostSession,
    pending: close_mod.PendingWork,
    now_ms: i64,
) !void {
    try self.claimOwner();
    try self.checkOwnedSession(session);
    switch (session.lifecyclePhase()) {
        .active => switch (pending) {
            .cancel => startSessionCancellation(self, session),
            .finish => |budget| {
                try self.session_finishes.begin(self.allocator, session, close_mod.deadlineFor(budget, now_ms));
                if (session.pendingOperations() == 0) host_pump.markDirty(self, session.peer_handle);
            },
        },
        .finishing => if (self.session_finishes.ends(session, now_ms, pending == .cancel))
            startSessionCancellation(self, session),
        .cancel_pending, .terminating => return,
    }
}

/// Commit a terminal owner verdict while a behavior callback may still be
/// running. The deferred work row makes `finishVerb` the only place that
/// condemns the session, breaks vows, cancels ingress, and queues effects.
/// A finishing session's deadline ends here, because only a finishing session
/// can time out.
pub fn startSessionCancellation(self: *Host, session: *HostSession) void {
    self.session_finishes.release(self.allocator, session.peer_handle);
    session.control.phase = .cancel_pending;
    self.finishSessionOpen(session);
    host_pump.scheduleDeferredSessionWork(self, session.peer_handle);
}

/// The nearest finite Host or session close deadline, or null when no timer
/// can advance close.
pub fn nearestCloseDeadline(self: *const Host) ?i64 {
    var nearest = closeDeadline(self);
    if (self.session_finishes.nearest()) |deadline| {
        if (nearest == null or deadline < nearest.?) nearest = deadline;
    }
    return nearest;
}

/// Milliseconds until the nearest finite Host or session close deadline. `-1`
/// means no timer can advance close. Zero means progress is due now. Keeping
/// the selection and clamp here lets every adapter project the same close
/// policy without reconstructing it from separate observations.
pub fn closeWaitMs(self: *const Host, now_ms: i64) i64 {
    const deadline = nearestCloseDeadline(self) orelse return -1;
    if (deadline <= now_ms) return 0;
    return std.math.sub(i64, deadline, now_ms) catch std.math.maxInt(i64);
}

/// Expire due session closes. With nothing due the deadlines need one check.
pub fn progressSessionCloses(self: *Host, now_ms: i64) !void {
    try self.refuseReentry();
    self.session_finishes.expireDue(self, now_ms);
    // A failed close drive leaves its work in the core-owned queues. Retry from
    // that authoritative state; adapters must not infer or recreate the missing
    // transition after OutOfMemory or backpressure.
    if (host_pump.hasInternalWork(self)) host_pump.finishCommittedVerb(self, "session close cleanup failed");
}

pub fn sessionCloseOutcome(
    _: *const Host,
    session: *const HostSession,
    completion_reached: bool,
) close_mod.CloseOutcome {
    if (!completion_reached or session.lifecyclePhase() != .terminating) return .pending;
    return if (session_ended.is(session, .timed_out)) .timed_out else .closed;
}

/// Whether the byte-fed terminal CLOSE action has crossed its retryable
/// delivery boundary. Transport-owning adapters use their actual wire fact
/// instead. This exists so C projection does not infer queue state.
pub fn sessionCloseActionDelivered(self: *const Host, session: *const HostSession) bool {
    if (!session.isTerminating() or session.control.close_action_pending) return false;
    if (self.retry_last_action) {
        const action = self.last_action orelse unreachable;
        if (action == .close and action.close == session.peer_handle) return false;
    }
    return true;
}

/// Enter terminal session lifecycle through one mutation authority. A normal
/// terminal path discards a live deadline without changing the outcome.
pub fn markSessionTerminating(self: *Host, session: *HostSession, reason: []const u8) void {
    publication_lookup.cancel(self, .{ .origin = .{ .peer = session.peer_handle } });
    self.session_finishes.release(self.allocator, session.peer_handle);
    session.control.phase = .terminating;
    session.flow.feed_resume_pending = false;
    // The pump visits this session no more. A parked settle also owes other
    // sessions their projections, so its row returns to the queue here.
    _ = host_pump.requeueParkedNodeActions(self, session.peer_handle);
    enliven_mod.parking.closeSession(self, session.peer_handle, reason);
    self.node.evictExporterCache(session.peer_handle);
    self.finishSessionOpen(session);
}

pub fn lifecyclePhase(self: *const Host) Host.LifecyclePhase {
    return std.meta.activeTag(self.lifecycle);
}

/// Advance close at a Host quiescence boundary. Module-visible for the pump
/// sibling. An embedder starts close and observes `lifecyclePhase`.
pub fn advanceCloseLifecycle(self: *Host) bool {
    const phase = lifecyclePhase(self);
    if (phase == .active or phase == .closed) return false;
    if (phase == .finishing) {
        const pending_flush = host_pump.hasSessionWork(self);
        if (self.pending_operations != 0 or
            self.pendingVowCount() != 0 or
            self.pending_enliven_count != 0 or
            self.node.pendingDialCount() != 0 or
            self.node.pendingGiftEffects() != 0 or
            self.parked_node_actions.count() != 0 or
            host_action.liveHead(self) != null or
            self.retry_last_action or
            pending_flush)
        {
            return false;
        }
        startTermination(self, .graceful_shutdown, false);
    }

    @import("local_delivery.zig").cancel(self);
    var started_terminal = false;
    const terminal = &self.lifecycle.terminating;
    if (!terminal.sessions_started) {
        terminal.sessions_started = true;
        started_terminal = true;
        publication_lookup.cancel(self, .{ .local_shutdown = "host closing" });
        enliven_mod.cancelParkedEnlivens(self, "host closing");
        var sessions = self.sessions.valueIterator();
        while (sessions.next()) |session|
            host_pump.condemnAndClose(self, session.*, terminal.abort_kind, "host closing");
    }
    const pending_flush = host_pump.hasSessionWork(self);
    if (host_action.liveHead(self) == null and
        !self.retry_last_action and
        !pending_flush and
        self.pending_enliven_count == 0 and
        self.node.pendingDialCount() == 0)
    {
        const timed_out = terminal.timed_out;
        self.lifecycle = .{ .closed = .{ .timed_out = timed_out } };
    }
    return started_terminal;
}

pub const testing = if (builtin.is_test) struct {
    pub fn startAbnormalTermination(self: *Host) void {
        startTermination(self, .other, false);
    }

    pub const failDrive = failClose;
} else struct {};
