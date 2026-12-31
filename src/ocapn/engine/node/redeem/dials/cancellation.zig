//! Owner cancellation of redemption dials: the seal, the effects owed for
//! routes already running, and the completion each one reports.

const std = @import("std");

const model = @import("model");
const node_mod = @import("../../../node.zig");
const actions = @import("../../actions.zig");
const redeem = @import("../../redeem.zig");
const dials = @import("../dials.zig");
const attempts = @import("attempts.zig");

const Node = node_mod.Node;
const BreakCause = @import("foundation").break_cause.BreakCause;
const PendingId = dials.PendingId;
const Pending = dials.Pending;
const Dialing = dials.Dialing;

/// Seal all pending dials and yield each already-running effect exactly once
/// for physical cancellation.
pub const CancellationIterator = struct {
    node: *Node,
    pending_dials: std.AutoHashMapUnmanaged(PendingId, Pending).Iterator,
    current_pending: PendingId = 0,
    remaining_routes: u8 = 0,

    pub fn next(self: *CancellationIterator) ?Cancellation {
        const state = &self.node.redeems.dials;
        if (dials.popRoute(&self.remaining_routes)) |route_index|
            return .{ .pending = self.current_pending, .route_index = route_index };
        while (self.pending_dials.next()) |entry| {
            const dialing = switch (entry.value_ptr.*) {
                .dialing => |*value| value,
                .retiring => continue,
            };
            if (dialing.cancel_requested) continue;
            dialing.cancel_requested = true;
            settleCancelledWaiters(self.node, dialing);
            std.debug.assert(state.by_identity.remove(dialing.plan.identity));
            const flights = dialing.attempts.in_flight;
            if (flights == 0) {
                var owned = dialing.*;
                state.pending.removeByPtr(entry.key_ptr);
                dials.freeDialing(self.node, &owned);
                continue;
            }
            self.current_pending = entry.key_ptr.*;
            self.remaining_routes = flights;
            return self.next();
        }
        return null;
    }
};

pub const Cancellation = struct {
    pending: PendingId,
    route_index: usize,
};

pub fn requestCancellations(self: *Node) CancellationIterator {
    self.redeems.dials.cancel_requested = true;
    return .{
        .node = self,
        .pending_dials = self.redeems.dials.pending.iterator(),
    };
}

// A cancellation can be queued while the executor is still deciding
// whether to start the dial. Its refusal retires the same obligation.
fn outstanding(self: *const Node, pending: PendingId, route_index: usize) ?*Pending {
    if (route_index >= model.route_bundle.max_route_list_count) return null;
    const row = self.redeems.dials.pending.getPtr(pending) orelse return null;
    const owed = switch (row.*) {
        .dialing => |*entry| entry.cancel_requested and entry.attempts.inFlight(route_index),
        .retiring => |routes| routes & attempts.bit(route_index) != 0,
    };
    return if (owed) row else null;
}

pub fn owedByExecutor(self: *const Node, pending: PendingId, route_index: usize) bool {
    return outstanding(self, pending, route_index) != null;
}

/// Physical cancellation completion. Idempotent when an ordinary outcome won.
pub fn cancelled(self: *Node, pending: PendingId, route_index: usize) void {
    const row = outstanding(self, pending, route_index) orelse return;
    const state = &self.redeems.dials;
    switch (row.*) {
        .dialing => |*entry| {
            if (!entry.attempts.clearFlight(route_index)) return;
            const removed = (state.pending.fetchRemove(pending) orelse unreachable).value;
            var owned = removed.dialing;
            dials.freeDialing(self, &owned);
        },
        .retiring => |*routes| {
            routes.* &= ~attempts.bit(route_index);
            if (routes.* == 0) std.debug.assert(state.pending.remove(pending));
        },
    }
}

fn settleCancelledWaiters(self: *Node, pending: *Dialing) void {
    dials.releaseWaiterReservations(self, pending.waiters.items.len);
    for (pending.waiters.items) |waiter| {
        pushCancelled(self, waiter.dest);
        self.allocator.free(waiter.give);
    }
    pending.waiters.deinit(self.allocator);
    pending.waiters = .empty;
}

fn pushCancelled(self: *Node, dest: redeem.Destination) void {
    actions.pushReserved(self, .{ .fail = .{
        .dest = redeem.failureDestination(dest),
        .reason = Node.FailureReason.borrowed((BreakCause{}).withWithdrawal(), "host closing"),
    } });
}

/// Fail a give that would open a dial after the owner asked for cancellation.
pub fn failCancelled(self: *Node, dest: redeem.Destination) !void {
    try actions.reserve(self, 1);
    pushCancelled(self, dest);
}
