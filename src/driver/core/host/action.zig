//! The embedder-facing host action queue: the payload shapes, how their owned
//! bytes are released, and the queue verbs (the borrowed and owned pops, the
//! reservation ceiling, and the drain-resume). `Host` owns the FIFO storage,
//! and these verbs operate on it.

const std = @import("std");

const value_mod = @import("../value.zig");
const lower = @import("capabilities/lower.zig");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const host_pump = @import("pump.zig");
const pump_schedule = @import("pump/schedule.zig");
const host_memory = @import("memory.zig");
const sessions_mod = @import("../sessions.zig");
const vow_completion = @import("../vows/completion.zig");

const Host = host_mod.Host;
const HostError = host_mod.HostError;

/// Why an unobserved Host vow failed. This is settled where session lifecycle
/// is authoritative so adapters only project the result into their error type.
pub const VowFailure = enum {
    broken,
    closed,
};

pub const failure_detail_allocation_message = "failure detail unavailable: allocation failed";

/// Host-owned failure detail, with an allocation-free diagnostic when copying
/// the original reason itself fails. Ownership is the union tag, so a static
/// fallback can never be mistaken for storage the Host allocator produced.
pub const RetainedFailureMessage = union(enum) {
    owned: []u8,
    fallback,

    pub fn bytes(self: RetainedFailureMessage) []const u8 {
        return switch (self) {
            .owned => |owned| owned,
            .fallback => failure_detail_allocation_message,
        };
    }

    pub fn deinit(self: RetainedFailureMessage, allocator: std.mem.Allocator) void {
        switch (self) {
            .owned => |owned| allocator.free(owned),
            .fallback => {},
        }
    }
};

pub fn retainFailureMessage(allocator: std.mem.Allocator, message: []const u8) RetainedFailureMessage {
    // tolerant: without heap the failure keeps its static fallback text; its cause still travels.
    const owned = allocator.dupe(u8, message) catch return .fallback;
    return .{ .owned = owned };
}

/// What the embedder must do next. `Host.nextAction` pops borrowed: a
/// completion's value views are host-owned and stay valid until the next
/// `Host.nextAction` call, which frees them. This is the borrow contract
/// `engine.Node.nextAction` carries for node-level actions. `Host.takeAction`
/// pops owned instead: the caller adopts the payload and frees it with
/// `Host.freeAction` (or moves it into a durable owner first).
///
/// `dial` carries the logical ticket and stable route index. The dial view
/// lives on the node pending row (`Host.pendingDial` / C
/// `glowcap_host_pending_dial`).
pub const HostAction = union(enum) {
    /// Dial the exporter named by this attempt's active pending-dial view with
    /// this host's identity, then report `exporterDialed(ticket, route_index,
    /// conn)`, or `dialFailed(ticket, route_index, failure, detail)` if the path
    /// refuses. A failed path may produce another DIAL for the same ticket. The
    /// Host/Node owns ranking and fallback while the embedder executes only
    /// exact attempts.
    dial: struct { ticket: engine.Node.PendingId, route_index: usize },
    /// Stop one `dial` effect already delivered. The executor interrupts
    /// and joins its physical operation, then calls `Host.dialCancelled`.
    cancel_dial: struct { ticket: engine.Node.PendingId, route_index: usize },
    /// Outbound transport packets may be ready on this session: drain
    /// `HostSession.takeTransportOutbound` until empty and write them.
    /// Input held for outbound room may be able to move, so an embedder that
    /// owns the drive also calls `HostSession.resumeAtDrain`.
    flush: engine.PeerHandle,
    /// The host is done with this session: flush any queued terminal frame,
    /// then tear its transport down and release it. This covers condemned
    /// sessions and exporter sessions opened solely for a failed handoff
    /// redemption. Without this action a byte-fed embedder has no way to learn
    /// a session died inside the pump. `condemned` alone only refuses future
    /// verbs.
    close: engine.PeerHandle,
    /// Draw 32 bytes of gift-id entropy and feed them back through
    /// `provideGiftId(ticket, bytes)`. Entropy is a host effect like dialing.
    /// The sans-io host never generates it.
    need_gift_id: struct { ticket: u64 },
    /// A fulfilled completion owns its Value storage and every capability
    /// occurrence until the action is freed. Projection grants the consumer
    /// independent retains. The originating peer is diagnostic context, not
    /// the lifetime owner of local or third-party capabilities in the value.
    /// It is absent for a public local send, including a foreign forwarded
    /// reply. Its presence word adds eight bytes per action seat on 64-bit.
    settled: struct {
        peer_handle: ?engine.PeerHandle,
        vow_id: u64,
        value: value_mod.Value,
        storage: std.heap.ArenaAllocator.State = .init,
    },
    /// A host vow with no in-process listener settled broken: `message` is
    /// host-owned with the same until-next-`nextAction` lifetime. An empty
    /// reason stays empty. Failure to retain a nonempty reason is represented
    /// by a process-static allocation diagnostic. `peer_handle` is null when
    /// the vow rode no session at all, such as a select-or-dial enliven whose
    /// dial never opened one (ADR-0007). A break carries no value, so every
    /// drain routes it by `vow_id` alone.
    failed: struct {
        peer_handle: ?engine.PeerHandle,
        vow_id: u64,
        failure: VowFailure,
        message: RetainedFailureMessage,
        cause: engine.BreakCause,
    },
    /// The scheduler ended this batch. Run the actions already taken
    /// before requesting the next batch. In particular, a final FLUSH
    /// gets a chance to make its write buffer before a pressure close.
    /// No I/O or session belongs to this action.
    resume_work,
};

/// A drained completion moves to its public vow row, which keeps it for the
/// vow's remaining life (ADR-0068) and names its capabilities without
/// retaining them: the embedder that drained it took its retains, or wants
/// nothing more from it. Every other payload is discarded.
pub fn freePayload(self: *Host, action: HostAction) void {
    if (vow_completion.holdDrained(self, action, .embedder)) return;
    discardPayload(self, action);
}

/// `freePayload` for a drive with no embedder to take a completion's
/// retains: the row keeps them for `Session.settle` or the release.
pub fn holdForRow(self: *Host, action: HostAction) void {
    if (vow_completion.holdDrained(self, action, .row)) return;
    discardPayload(self, action);
}

/// Release live capability custody before reclaiming its Value storage.
fn discardPayload(self: *Host, action: HostAction) void {
    if (action == .settled)
        lower.releaseValueCapabilitiesTerminal(self, &.{action.settled.value});
    freeStorage(self.allocator, action);
}

/// Aggregate teardown already retired Session/Node/Vat authority. Reclaim only
/// storage at that barrier. Issuing live capability effects there is invalid.
pub fn freeStorage(allocator: std.mem.Allocator, action: HostAction) void {
    switch (action) {
        .settled => |s| {
            var arena = s.storage.promote(allocator);
            arena.deinit();
        },
        .failed => |f| f.message.deinit(allocator),
        .dial, .cancel_dial, .flush, .close, .need_gift_id, .resume_work => {},
    }
}

/// Pop the next embedder action, borrowed: the previous action's byte
/// views are freed here, so a popped action is valid until the next call.
/// Null when no action is pending. Top-level: refused under the callback
/// latch, where the enclosing verb is still queueing and freeing the
/// previous action would dangle views the embedder still holds.
pub fn nextAction(self: *Host) HostError!?HostAction {
    try self.refuseReentry();
    if (self.retry_last_action) {
        self.retry_last_action = false;
        const action = self.last_action orelse unreachable;
        if (beginEffect(self, action)) return action;
        self.last_action = null;
        return nextAction(self);
    }
    // The last payload goes first, so the work resumed below has its room.
    if (self.last_action) |last| {
        self.last_action = null;
        freePayload(self, last);
    }
    const action = try readyAction(self, .take) orelse return null;
    self.last_action = action;
    return action;
}

/// Whether another action drain can run now. Parked vows and outstanding
/// network replies alone are not runnable work, and neither is work the
/// embedding runtime gated behind its memory retry deadline
/// (`Host.memory_retry_due_ms`): the runtime's wait wakes when that deadline
/// is due. Querying never drives a turn.
pub fn hasRunnableWork(self: *const Host) bool {
    if (self.memory_retry_due_ms != null) return false;
    return self.retry_last_action or self.actions.peek() != null or self.memory_state.ending() or host_memory.heldCanResume(self) or
        (!self.resume_pump_refused and host_pump.hasInternalWork(self));
}

/// Preserve the current borrowed pop for the next `nextAction` call. This is
/// the transactional refusal path for the C convenience pump: a non-OK arm
/// means it committed no externally visible effect. Restore a dial to
/// the FIFO so a final pressure drain can put relief ahead of it.
pub fn retryBorrowedAction(self: *Host) bool {
    if (self.last_action == null or self.retry_last_action) return false;
    if (self.last_action.? == .dial) {
        const action = self.last_action.?;
        self.node.rollbackDialEffect(action.dial.ticket, action.dial.route_index);
        self.last_action = null;
        self.actions.restoreReserved(action);
        return true;
    }
    self.retry_last_action = true;
    return true;
}

/// Borrow the next owned-pop action without consuming it. This is the
/// preflight seam for fallible external preparation: an embedder may acquire
/// entropy or another resource first, then call `takeAction` only once that
/// preparation succeeds. The view follows the queue's lifetime and is invalid
/// after any Host mutation.
pub fn peekAction(self: *Host) HostError!?HostAction {
    try self.refuseReentry();
    if (self.retry_last_action) {
        const action = self.last_action orelse unreachable;
        if (actionLive(self, action)) return action;
        self.retry_last_action = false;
        self.last_action = null;
    }
    return readyAction(self, .peek);
}

/// The first queued action an embedder will be handed, after dropping the
/// dead rows in front of it. A dead row is never handed out, so it is no
/// pending work: close, finish, and the drain's resume all ask this instead
/// of whether the queue is empty.
pub fn liveHead(self: *Host) ?HostAction {
    while (self.actions.peek()) |action| {
        if (actionLive(self, action)) return action;
        _ = self.actions.pop(self.allocator) orelse unreachable;
    }
    return null;
}

/// A refused dial parks the whole drain. Put effects that can free
/// memory first, preserving both effect order and dial route order.
pub fn preferRelief(self: *Host) bool {
    const queued = self.actions.unpoppedMut();
    if (queued.len == 0) return false;
    if (blocksEnding(self, &queued[0])) return true;
    return partitionRelief(self, queued) != 0;
}

// Stable in-place partition. Skip ordered runs at both ends. A dial
// prefix followed by flushes takes one rotation. Interleaving costs at
// most logarithmic stack depth and O(n log n) moves, with no heap work.
fn partitionRelief(self: *const Host, rows: []HostAction) usize {
    var first: usize = 0;
    while (first < rows.len and blocksEnding(self, &rows[first])) first += 1;
    var end = rows.len;
    while (end > first and !blocksEnding(self, &rows[end - 1])) end -= 1;
    if (end == first) return first;
    const mid = first + (end - first) / 2;
    const left = first + partitionRelief(self, rows[first..mid]);
    const right = partitionRelief(self, rows[mid..end]);
    std.mem.rotate(HostAction, rows[left .. mid + right], mid - left);
    return left + right;
}

fn blocksEnding(self: *const Host, action: *const HostAction) bool {
    return action.* != .dial and actionLive(self, action.*);
}

/// Whether a queued action still has work behind it. A gift request whose
/// handoff settled, a dial whose pending row cannot begin, and a flush or
/// close whose session was released are dead. Peek drops them by this
/// predicate, and `takeAction` and `popAction` skip the same rows, so a
/// peeked action is the one taken.
fn actionLive(self: *const Host, action: HostAction) bool {
    return switch (action) {
        .need_gift_id => |need| self.node.hasPendingGift(need.ticket),
        .dial => |dial| self.node.dialEffectBeginnable(dial.ticket, dial.route_index),
        .cancel_dial => |cancel| self.node.dialCancellationOwed(cancel.ticket, cancel.route_index),
        .flush, .close => |peer_handle| self.sessions.contains(peer_handle),
        else => true,
    };
}

/// Begin an action's effect as it is handed out, or report it dead like
/// `actionLive`. A dead one carries no payload, so every pop drops it and
/// takes the next row.
fn beginEffect(self: *Host, action: HostAction) bool {
    return switch (action) {
        .need_gift_id => |need| self.node.hasPendingGift(need.ticket),
        .dial => |dial| self.node.beginDialEffect(dial.ticket, dial.route_index),
        else => actionLive(self, action),
    };
}

/// Pop the next embedder action, owned: the caller adopts the payload and frees
/// it with `freeAction` or moves it into a durable owner first, which is how an
/// embedder parks a completion with zero copies. Leaves the `nextAction` borrow
/// untouched, so the two pops compose. Refused under the latch like
/// `nextAction`.
pub fn takeAction(self: *Host) HostError!?HostAction {
    try self.refuseReentry();
    if (self.retry_last_action) {
        self.retry_last_action = false;
        const action = self.last_action orelse unreachable;
        self.last_action = null;
        if (beginEffect(self, action)) return action;
        return takeAction(self);
    }
    return readyAction(self, .take);
}

fn readyAction(self: *Host, comptime mode: enum { peek, take }) HostError!?HostAction {
    if (host_memory.yieldBeforeClose(self, mode == .take)) return .resume_work;
    try resumeWorkForActionDrain(self);
    return if (mode == .take) popAction(self) else liveHead(self);
}

/// Free an action `takeAction` transferred, once its payload is consumed
/// (a moved-out payload is the new owner's to free instead).
pub fn freeAdopted(self: *Host, action: HostAction) void {
    freePayload(self, action);
}

/// Put a popped, retryable external-effect action back on the FIFO after its
/// executor refused before commit. Popping left one physical slot, so this
/// append cannot allocate.
pub fn retryEffect(self: *Host, action: HostAction) void {
    switch (action) {
        .dial => |dial| {
            self.node.rollbackDialEffect(dial.ticket, dial.route_index);
            self.actions.pushReserved(action);
        },
        .cancel_dial => self.actions.pushReserved(action),
        .need_gift_id => self.actions.pushReserved(action),
        else => unreachable,
    }
}

/// The one FIFO pop under both action verbs: compact the dead prefix past
/// the threshold and hand out the front row, owning nothing.
pub fn popAction(self: *Host) ?HostAction {
    const action = while (self.actions.pop(self.allocator)) |candidate| {
        if (beginEffect(self, candidate)) break candidate;
    } else return null;
    switch (action) {
        // `beginEffect` handed these out, so their session is registered.
        .flush => |peer_handle| self.sessions.get(peer_handle).?.control.flush_action_pending = false,
        .close => |peer_handle| self.sessions.get(peer_handle).?.control.close_action_pending = false,
        .resume_work => self.resume_action_pending = false,
        else => {},
    }
    return action;
}

fn resumeWorkForActionDrain(self: *Host) HostError!void {
    // Held input wakes when the caller's own frees made its room, and again
    // when the pump below did, so the drain that follows finds its flush.
    host_memory.wakeHeld(self);
    defer host_memory.wakeHeld(self);
    // External actions already wake the embedder and must leave before more
    // core work is admitted. Pumping while one is parked lets a drain grow an
    // unbounded action suffix before the reactor can honor its first effect.
    if (liveHead(self) != null) return;
    // A refused pump stands down until the pressure could have moved (a new
    // drain pass, or the embedder taking outbound bytes). Without this, a
    // session whose refusal cannot clear inside this pass (its connection is
    // closing, so no flush the pass executes can drain it) re-feeds the pass
    // one flush wake per pump, and the drain never returns to the reactor whose
    // completions would retire that very connection.
    if (self.resume_pump_refused) return;
    host_pump.finishVerb(self) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `drainWork` requeued the dirty session and published its deduplicated
        // FLUSH wake before returning. Continue into `popAction` so the
        // embedder can drain the bytes that make this pressure actionable;
        // condemning every session here would turn normal flow control into a
        // Host-wide protocol failure.
        error.OutboundBackpressure => {
            self.resume_pump_refused = true;
            // Standing down preserves liveness only if the drain comes back:
            // wake it once, deduplicated, so the retry runs at the reactor's
            // cadence instead of never. The refused work is not lost: the dirty
            // FIFO still holds it, and a reaped or drained connection is what
            // finally moves it.
            // best-effort: a wake that cannot reserve its slot loses only the
            // wake; the next Host verb resumes the same dirty FIFO.
            pump_schedule.queueResumeAction(self) catch {};
            return;
        },
        else => sessions_mod.condemnRemainingSessions(self, err, "host action cleanup failed"),
    };
}

/// Reserve action-queue capacity for every irreversible notification the
/// host has already promised, plus the `extra` slots this caller is about
/// to owe. The one owner of that ceiling.
///
/// The promises, and why each is a slot: every pending vow settles exactly
/// once, through a `settled` or `failed` action, and the fire that
/// carries it is infallible by then. Every parked select-or-dial enliven
/// (ADR-0007) settles the same way, under an id its caller already holds.
/// Every live session owes at most one flush and one close notification,
/// both irreversible once a frame or a close verdict exists. A pending dial
/// may owe a cancellation per running route, even if its last waiter left.
/// A caller
/// naming `extra` is saying what it is adding on top: the action it is
/// about to push, the vow or parked enliven it is about to mint, or the
/// session whose two notifications do not exist yet.
///
/// Reserving ahead is what lets those pushes be infallible later. A
/// settled vow with no completion is unrepresentable, so the capacity has
/// to exist before the promise does.
/// `pub` for the Host-core siblings, not for embedders: splitting a Zig
/// struct across files needs the callee visible. Host-core internal.
pub fn reserveActions(self: *Host, extra: usize) !void {
    try self.actions.reserve(
        self.allocator,
        self.pendingVowCount() + self.pending_enliven_count + 2 * self.sessions.count() +
            self.node.pendingDialCancellationCapacity() + extra +
            // A hook can run other verbs before refusing its borrowed dial.
            @intFromBool(self.last_action != null and self.last_action.? == .dial),
    );
}
