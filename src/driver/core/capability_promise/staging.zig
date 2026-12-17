//! Operations queued on a promise from inside a turn wait for that turn's
//! outcome (ADR-0058). Each sits on the promise's queue marked provisional.
//! A commit keeps it. A failed turn withdraws it and fails whoever waits on
//! it with the turn's failure, as the Vat does for the turn's staged local
//! sends. The pump dispatches a queue and no pump runs inside a turn, so a
//! provisional operation is never delivered.

const std = @import("std");

const actors = @import("actors");
const engine = @import("engine");
const capability = @import("../capability.zig");
const host_mod = @import("../host.zig");
const operations = @import("operations.zig");
const Row = @import("row.zig").Row;

const Host = host_mod.Host;

pub const TurnQueue = struct {
    /// One entry per operation the running turn queued, in order.
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        promise: capability.PromiseId,
        /// What a failed turn took back off the queue, held from its abort
        /// to its notify.
        withdrawn: ?Row.PendingOperation = null,
    };

    pub fn deinit(self: *TurnQueue, allocator: std.mem.Allocator) void {
        std.debug.assert(self.entries.items.len == 0);
        self.entries.deinit(allocator);
    }
};

/// Reserve what one more operation needs from the running turn. Outside a
/// turn nothing is provisional and this does nothing.
pub fn reserve(host: *Host) !void {
    if (host.vat.turn_depth == 0) return;
    const queue = &host.turn_queue;
    try host.vat.enrollTurn(.{ .ctx = queue, .commit = commit, .abort = abort, .abort_notify = notifyAbort });
    try queue.entries.ensureUnusedCapacity(host.allocator, 1);
}

/// Record the operation about to queue on `id`, and say whether it is
/// provisional. `reserve` made the room.
pub fn note(host: *Host, id: capability.PromiseId) bool {
    if (host.vat.turn_depth == 0) return false;
    host.turn_queue.entries.appendAssumeCapacity(.{ .promise = id });
    return true;
}

/// Only the running turn queues while it runs, so its operations are the
/// tail of each queue they sit on. One it cancelled itself is gone.
fn provisionalTail(host: *Host, id: capability.PromiseId) ?*Row {
    const row = host.capability_promises.getPtr(id) orelse return null;
    const len = row.operations.items.len;
    if (len == row.operation_head or !row.operations.items[len - 1].provisional) return null;
    return row;
}

fn commit(ctx: *anyopaque, _: *actors.Vat) void {
    const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
    const host: *Host = @alignCast(@fieldParentPtr("turn_queue", queue));
    for (queue.entries.items) |entry| {
        const row = provisionalTail(host, entry.promise) orelse continue;
        var index = row.operations.items.len;
        while (index > row.operation_head and row.operations.items[index - 1].provisional) : (index -= 1)
            row.operations.items[index - 1].provisional = false;
    }
    // A turn run from inside a failed turn's notify commits beside what that
    // turn withdrew, which its own notify still owes a failure.
    var kept: usize = 0;
    for (queue.entries.items) |entry| if (entry.withdrawn != null) {
        queue.entries.items[kept] = entry;
        kept += 1;
    };
    queue.entries.shrinkRetainingCapacity(kept);
}

/// Take the failed turn's operations off their queues, last first. Nothing
/// is told here: `notifyAbort` fails their waiters once every participant
/// has rolled back.
fn abort(ctx: *anyopaque, _: *actors.Vat, _: engine.Broken) void {
    const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
    const host: *Host = @alignCast(@fieldParentPtr("turn_queue", queue));
    var index = queue.entries.items.len;
    while (index != 0) {
        index -= 1;
        const entry = &queue.entries.items[index];
        if (entry.withdrawn != null) continue;
        const row = provisionalTail(host, entry.promise) orelse continue;
        entry.withdrawn = row.operations.pop();
    }
}

fn notifyAbort(ctx: *anyopaque, _: *actors.Vat, broken: engine.Broken) void {
    const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
    const host: *Host = @alignCast(@fieldParentPtr("turn_queue", queue));
    // A waiter this fails may run a turn that queues again, so detach first.
    var entries = queue.entries;
    queue.entries = .empty;
    defer entries.deinit(host.allocator);
    for (entries.items) |*entry| if (entry.withdrawn) |*pending|
        operations.retireOperationTerminal(host, pending, broken, null);
}
