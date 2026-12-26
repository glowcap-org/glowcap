//! A turn owns its provisional operations until commit or abort notification
//! (ADR-0058). A destructor can queue work before the Vat resets its scratch,
//! so the participant needs stable storage independent of that arena.

const std = @import("std");
const actors = @import("actors");
const engine = @import("engine");
const capability = @import("../capability.zig");
const Host = @import("../host.zig").Host;
const Settlement = @import("../capability_promise.zig").Settlement;
const Row = @import("row.zig").Row;
const operations = @import("operations.zig");

pub const TurnQueue = struct {
    const Entry = struct {
        id: capability.PromiseId,
        settlement: Settlement,
    };

    promises: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *TurnQueue, allocator: std.mem.Allocator) void {
        self.promises.deinit(allocator);
        allocator.destroy(self);
    }

    fn owner(vat: *actors.Vat) *Host {
        return @alignCast(@fieldParentPtr("vat", vat));
    }

    fn commit(ctx: *anyopaque, vat: *actors.Vat) void {
        const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
        const host = owner(vat);
        // No pump runs inside a turn. Its surviving operations form a suffix
        // on each promise. Visit the suffix once even for a burst of sends.
        for (queue.promises.items) |entry| {
            const id = entry.id;
            const row = host.capability_promises.getPtr(id) orelse {
                entry.settlement.cancel(host);
                continue;
            };
            const pending = row.operations().unpoppedMut();
            var i = pending.len;
            while (i != 0 and pending[i - 1].stage == .provisional and pending[i - 1].stage.provisional == queue) {
                i -= 1;
                pending[i].stage = .queued;
            }
            // One wake covers the entire surviving suffix.
            if (i < pending.len)
                entry.settlement.commit(host, id)
            else
                entry.settlement.cancel(host);
        }
        queue.promises.clearRetainingCapacity();
        @import("../sparse_index.zig").trimEmptyList(&queue.promises, host.allocator);
    }

    fn abort(ctx: *anyopaque, vat: *actors.Vat, _: engine.Broken) void {
        // The detached queue still owns its operations. Cancellation can
        // remove one before notify, and a new turn gets a separate queue.
        const host = owner(vat);
        const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
        std.debug.assert(host.turn_queue == queue);
        for (queue.promises.items) |entry| entry.settlement.cancel(host);
        host.turn_queue = null;
    }

    fn notify(ctx: *anyopaque, vat: *actors.Vat, broken: engine.Broken) void {
        const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
        const host = owner(vat);
        defer queue.deinit(host.allocator);
        for (queue.promises.items) |entry| {
            const id = entry.id;
            const row = host.capability_promises.getPtr(id) orelse continue;
            const pending = row.operations().unpopped();
            var i = pending.len;
            while (i != 0) {
                i -= 1;
                if (pending[i].stage != .provisional or pending[i].stage.provisional != queue) continue;
                var owned = row.removeOperation(host, id, i);
                operations.retireOperationTerminal(host, &owned, broken);
                break;
            }
        }
    }
};

/// Reserve before publishing an operation. A turn that queues nothing
/// needs no participant, and a later send in this turn reuses the first.
pub fn reserve(host: *Host, row: *Row) !Settlement {
    if (host.vat.turn_depth == 0) return Settlement.reserve(host, row);
    const queue = host.turn_queue orelse blk: {
        const queue = try host.allocator.create(TurnQueue);
        queue.* = .{};
        host.turn_queue = queue;
        break :blk queue;
    };
    if (queue.promises.items.len == 0) try host.vat.enrollTurn(.{
        .ctx = queue,
        .commit = TurnQueue.commit,
        .abort = TurnQueue.abort,
        .abort_notify = TurnQueue.notify,
    });
    try queue.promises.ensureUnusedCapacity(host.allocator, 1);

    // Each operation needs its own abort entry. The first entry owns the
    // wake for the whole suffix, even if its own operation is canceled.
    const pending = row.operations().unpopped();
    if (pending.len != 0) {
        const tail = pending[pending.len - 1].stage;
        if (tail == .provisional and tail.provisional == queue) return .covered;
    }
    return Settlement.reserve(host, row);
}
