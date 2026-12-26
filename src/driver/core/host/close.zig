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

/// Finite finishes alone pay for a heap entry and a reverse index. Keeping
/// the index lets cancellation remove any deadline without a search, a
/// tombstone, or a later allocation. Ordinary turns read the minimum
/// without walking sessions. The session owns its close outcome.
pub const SessionTimers = struct {
    const Timer = struct { peer: engine.PeerHandle, deadline: i64 };
    const Positions = std.AutoHashMapUnmanaged(engine.PeerHandle, u32);
    positions: Positions = .empty,
    heap: std.ArrayList(Timer) = .empty,

    pub fn deinit(self: *SessionTimers, allocator: std.mem.Allocator) void {
        self.positions.deinit(allocator);
        self.heap.deinit(allocator);
    }

    // Reserve before changing phase. Only finishing sessions may enter
    // the heap, and an allocation failure must leave admission open.
    fn beginFinish(self: *SessionTimers, allocator: std.mem.Allocator, session: *HostSession, deadline: ?i64) !void {
        const peer = session.peer_handle;
        const index = self.heap.items.len;
        if (deadline != null) {
            try self.heap.ensureUnusedCapacity(allocator, 1);
            try self.positions.putNoClobber(allocator, peer, @intCast(index));
        }
        session.control.phase = .finishing;
        if (deadline) |at| {
            _ = self.heap.addOneAssumeCapacity();
            self.place(index, .{ .peer = peer, .deadline = at });
        }
    }

    fn nearest(self: *const SessionTimers) ?i64 {
        return if (self.heap.items.len == 0) null else self.heap.items[0].deadline;
    }

    fn put(self: *SessionTimers, index: usize, timer: Timer) void {
        self.heap.items[index] = timer;
        self.positions.getPtr(timer.peer).?.* = @intCast(index);
    }

    // Fill a hole after insertion or removal. Move each displaced timer
    // once. Equal deadlines stay put, including during mass cancellation.
    fn place(self: *SessionTimers, start: usize, timer: Timer) void {
        const items = self.heap.items;
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (items[parent].deadline <= timer.deadline) break;
            self.put(index, items[parent]);
            index = parent;
        }
        if (index == start) {
            while (index < items.len / 2) {
                var child = index * 2 + 1;
                if (child + 1 < items.len and items[child + 1].deadline < items[child].deadline) child += 1;
                if (items[child].deadline >= timer.deadline) break;
                self.put(index, items[child]);
                index = child;
            }
        }
        self.put(index, timer);
    }

    fn retire(self: *SessionTimers, allocator: std.mem.Allocator, entry: Positions.Entry) void {
        const index = entry.value_ptr.*;
        self.positions.removeByPtr(entry.key_ptr);
        const last = self.heap.pop().?;
        if (index < self.heap.items.len) self.place(index, last);
        if (self.heap.items.len == 0) {
            sparse_index.trimEmptyList(&self.heap, allocator);
            sparse_index.settleEmptied(&self.positions, allocator);
        }
    }

    /// Repeating a finish preserves its original deadline. Expiry wins
    /// over cancellation at the same instant. Unbounded finishes have no row.
    fn endFinish(self: *SessionTimers, allocator: std.mem.Allocator, session: *HostSession, now_ms: i64, cancel: bool) bool {
        const entry = self.positions.getEntry(session.peer_handle) orelse return cancel;
        const index = entry.value_ptr.*;
        const due = now_ms >= self.heap.items[index].deadline;
        if (!due and !cancel) return false;
        session.flow.close_timed_out = due;
        self.retire(allocator, entry);
        return true;
    }

    fn expireDue(self: *SessionTimers, host: *Host, now_ms: i64) void {
        while (self.nearest()) |deadline| {
            if (deadline > now_ms) return;
            const peer = self.heap.items[0].peer;
            const session = host.sessions.get(peer).?;
            std.debug.assert(session.lifecyclePhase() == .finishing);
            session.flow.close_timed_out = true;
            startSessionCancellation(host, session);
        }
    }

    pub fn release(self: *SessionTimers, allocator: std.mem.Allocator, peer: engine.PeerHandle) void {
        const entry = self.positions.getEntry(peer) orelse return;
        self.retire(allocator, entry);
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
    host_pump.finishVerb(self) catch |err| {
        // tolerant: the drain left its work parked, so a later pump or close
        // progress continues the close.
        if (host_pump.retriesLater(err)) return;
        switch (self.lifecycle) {
            .terminating => |*terminal| terminal.abort_kind = .other,
            else => startTermination(self, .other, false),
        }
        _ = advanceCloseLifecycle(self);
    };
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
                try self.session_close_timing.beginFinish(self.allocator, session, close_mod.deadlineFor(budget, now_ms));
                if (session.pendingOperations() == 0) host_pump.markDirty(self, session.peer_handle);
            },
        },
        .finishing => if (self.session_close_timing.endFinish(self.allocator, session, now_ms, pending == .cancel))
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
    self.session_close_timing.release(self.allocator, session.peer_handle);
    session.control.phase = .cancel_pending;
    self.finishSessionOpen(session);
    host_pump.scheduleDeferredSessionWork(self, session.peer_handle);
}

/// The nearest finite Host or session close deadline, or null when no timer
/// can advance close.
pub fn nearestCloseDeadline(self: *const Host) ?i64 {
    var nearest = closeDeadline(self);
    if (self.session_close_timing.nearest()) |deadline| {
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

/// Expire due session closes. With nothing due the heap needs one check.
pub fn progressSessionCloses(self: *Host, now_ms: i64) !void {
    try self.refuseReentry();
    self.session_close_timing.expireDue(self, now_ms);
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
    return if (session.flow.close_timed_out) .timed_out else .closed;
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
    if (self.publication_lookup) |lookup| lookup.cancel(lookup.context, .{ .origin = .{ .peer = session.peer_handle } });
    self.session_close_timing.release(self.allocator, session.peer_handle);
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
        const pending_flush = self.pending_flush.peek() != null;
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
        if (self.publication_lookup) |lookup| lookup.cancel(lookup.context, .{ .local_shutdown = "host closing" });
        enliven_mod.cancelParkedEnlivens(self, "host closing");
        var sessions = self.sessions.valueIterator();
        while (sessions.next()) |session|
            host_pump.condemnAndClose(self, session.*, terminal.abort_kind, "host closing");
    }
    const pending_flush = self.pending_flush.peek() != null;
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
} else struct {};
