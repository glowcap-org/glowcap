//! Peer-local three-party handoff admission, parking, and settlement.
//!
//! The Session and gift registry retain protocol authority. The handoff code
//! owns the bounded scheduler-facing transaction that parks a verified early
//! withdrawal, wakes only its exact dependency, and retires each owned receive
//! after its settlement has entered the ordinary outbound path.

const std = @import("std");
const model = @import("model");
const session = @import("session");

const bootstrap = @import("../bootstrap.zig");
const engine = @import("../mod.zig");
const handoff_gifter = @import("../handoff_gifter.zig");
const handoff_recipient = @import("../handoff_recipient.zig");
const node_services = @import("../node_services.zig");
const outbound = @import("../outbound.zig");

const Peer = engine.Peer;

/// One inbound `withdraw-gift` parked until its gift is deposited (ADR-0039).
/// Owns `receive`. Freed when the withdrawal settles, when its wake finds the
/// partner released `answer`, or at Peer teardown. `answer` is the stamped
/// question, so a later call that reuses its position is never answered in
/// its place.
pub const PendingWithdraw = struct {
    receive: bootstrap.PendingReceive,
    answer: session.AnswerTarget,
};

/// Parked receives sharing one exact scheduler identity. The signed gift id
/// remains in every owned receive. The fixed-size key only selects the bounded
/// group to retry after a deposit or gifter close.
pub const PendingWithdrawGroup = struct {
    rows: std.ArrayList(PendingWithdraw) = .empty,
    /// This group's seat in `Peer.handoff_changes` while it is marked.
    changed_index: usize = node_services.HandoffChanges.unmarked,
};

/// Commit a prepared withdrawal settlement. Preparation owns the one outbound
/// clone and accepted replay count. The message publishes before the gift
/// moves, so a send refusal leaves the gift retryable. A withdraw answered as
/// its frame arrives is a served call's answer (`.completion`), with no one
/// to send it again. One answered from its parked wait stays parked on a
/// refusal, so it is a `.producer`.
pub fn sendWithdrawSettled(
    self: *Peer,
    answer: session.AnswerTarget,
    prepared_in: bootstrap.PreparedWithdraw,
    admission: Peer.OutboundAdmission,
) !void {
    var prepared = prepared_in;
    defer prepared.deinit(self.allocator);
    const resolution = try prepared.takeResolution();
    switch (admission) {
        .producer => try outbound.enqueueAnswerTargetResolutionOwned(self, answer, resolution),
        .completion => try outbound.settleServedAnswerOwned(self, answer, resolution),
    }
    prepared.apply(self.allocator, self.localObjectProjection(), self.giftRegistry());
}

/// The peer handle a Host composition scopes this session's handoffs under,
/// or null for a standalone peer.
pub fn peerHandleScope(self: *const Peer) ?engine.PeerHandle {
    return if (self.node_services.get()) |services| services.peer_handle else null;
}

/// Admit one verified early withdrawal, held to the session's pending-withdraw
/// count and byte caps, without half-installing replay authority or a Node
/// scheduler row on OOM. A new group reserves its row, its map seat, its
/// change seat, and its scheduler row before anything moves, so the tail
/// after acceptance and every later mark are infallible.
pub fn parkPendingWithdraw(
    self: *Peer,
    receive: bootstrap.PendingReceive,
    answer: session.AnswerTarget,
    gifter_peer_handle: engine.PeerHandle,
) !void {
    if (self.pending_withdraw_count >= self.session_state.limits.max_pending_withdraws)
        return error.PendingWithdrawCapExceeded;
    if (receive.retainedBytes() > self.session_state.limits.max_frame_bytes -| self.pending_withdraw_bytes)
        return error.PendingWithdrawCapExceeded;
    const dependency = node_services.HandoffDependency.init(gifter_peer_handle, receive.gift_id);
    if (self.pending_withdraws.getPtr(dependency)) |group| {
        try group.rows.ensureUnusedCapacity(self.allocator, 1);
    } else {
        var group: PendingWithdrawGroup = .{};
        errdefer group.rows.deinit(self.allocator);
        try group.rows.ensureUnusedCapacity(self.allocator, 1);
        try self.pending_withdraws.ensureUnusedCapacity(self.allocator, 1);
        try self.handoff_changes.reserve(self.allocator, self.pending_withdraws.count() + 1);
        if (self.node_services.get()) |services| try services.pendingWithdrawAdded(dependency);
        self.pending_withdraws.putAssumeCapacity(dependency, group);
    }
    const group = self.pending_withdraws.getPtr(dependency).?;
    self.giftRegistry().acceptValidatedPendingWithdraw(receive.handoff_count);
    group.rows.appendAssumeCapacity(.{ .receive = receive, .answer = answer });
    self.pending_withdraw_count += 1;
    self.pending_withdraw_bytes += receive.retainedBytes();
}

/// Mark the parked group whose gift changed, for the next step to retry. The
/// Host can name several groups before this Peer steps. A group already marked
/// stays marked once, and a dependency with no parked group here needs nothing.
pub fn noteHandoffChange(self: *Peer, dependency: node_services.HandoffDependency) void {
    const group = self.pending_withdraws.getPtr(dependency) orelse return;
    self.handoff_changes.mark(&group.changed_index, dependency);
}

pub const sendWithdrawGift = handoff_recipient.sendWithdrawGift;

/// Queue `deposit-gift` to this exporter session's bootstrap object.
pub fn sendDepositGift(self: *Peer, gift_id: []const u8, gifted: model.Reference) !void {
    return handoff_gifter.sendDepositGift(self, gift_id, gifted);
}

pub const sendResolveHandoffGive = handoff_gifter.sendResolveHandoffGive;

/// Retry every marked parked group. A group leaves the marks when it is
/// retried or removed. A refusal leaves its group and every group not yet
/// reached marked, and the Host steps this Peer again after pressure. A
/// standalone Peer with a custom resolver has no Node scheduler, so it retains
/// the explicit-drive fallback and scans every group without reading marks.
/// Production Node compositions never pay it.
pub fn settlePendingWithdraws(self: *Peer) !void {
    if (self.pending_withdraw_count == 0) return;
    if (self.node_services.get() != null) {
        while (self.handoff_changes.any()) |dependency| {
            try settlePendingWithdrawGroup(self, dependency);
            if (self.pending_withdraws.getPtr(dependency)) |group| unmarkGroup(self, group, dependency);
        }
        return;
    }

    // Removing the iterator's current entry only tombstones that slot; it
    // neither reallocates nor moves backing, so iteration needs no partner-sized
    // auxiliary key copy.
    var it = self.pending_withdraws.iterator();
    while (it.next()) |entry| try settlePendingWithdrawGroup(self, entry.key_ptr.*);
}

fn settlePendingWithdrawGroup(
    self: *Peer,
    dependency: node_services.HandoffDependency,
) !void {
    const group = self.pending_withdraws.getPtr(dependency) orelse return;
    var index: usize = 0;
    while (index < group.rows.items.len) {
        const entry = &group.rows.items[index];
        // A released answer has nobody to hear the gift, so the gift stays
        // deposited and only the wait retires.
        if (session.ForwardedReply.targetIsLive(&self.session_state, entry.answer)) {
            const scope = self.peerHandleScope();
            const settled_withdraw = (try bootstrap.resolvePendingWithdraw(
                self.allocator,
                self.gifterSessionResolver(),
                self.localObjectProjection(),
                scope,
                entry.receive,
            )) orelse {
                index += 1;
                continue;
            };
            try sendWithdrawSettled(self, entry.answer, settled_withdraw, .producer);
        }
        var settled = group.rows.swapRemove(index);
        self.pending_withdraw_bytes -= settled.receive.retainedBytes();
        settled.receive.deinit(self.allocator);
        self.pending_withdraw_count -= 1;
    }
    if (group.rows.items.len != 0) return;

    unmarkGroup(self, group, dependency);
    if (self.node_services.get()) |services| services.pendingWithdrawRemoved(dependency);
    const removed = self.pending_withdraws.fetchRemove(dependency).?;
    var empty_group = removed.value;
    empty_group.rows.deinit(self.allocator);
}

pub fn unmarkGroup(
    self: *Peer,
    group: *PendingWithdrawGroup,
    dependency: node_services.HandoffDependency,
) void {
    const moved = self.handoff_changes.unmark(&group.changed_index, dependency) orelse return;
    self.pending_withdraws.getPtr(moved.dependency).?.changed_index = moved.seat;
}
