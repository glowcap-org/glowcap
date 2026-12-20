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
const sparse_index = @import("../sparse_index.zig");
const operations = @import("operations.zig");
const Row = @import("row.zig").Row;

const Host = host_mod.Host;

pub const TurnQueue = struct {
    /// One entry per operation the running turn queued, in order.
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        promise: capability.PromiseId,
        /// A failed turn marked this entry's operation withdrawn, and its
        /// notify owes that operation's waiter the failure.
        withdrawn: bool = false,
    };

    pub fn deinit(self: *TurnQueue, allocator: std.mem.Allocator) void {
        std.debug.assert(self.entries.items.len == 0);
        self.entries.deinit(allocator);
    }
};

/// Where an operation stands with the turn that queued it. The pump
/// dispatches only `.kept`.
pub const Standing = enum {
    /// Queued outside a turn, or its turn committed.
    kept,
    /// Its turn is still running.
    provisional,
    /// Its turn failed. It stays on the queue, where its vow's cancel still
    /// finds it, until the turn's notify fails its waiter.
    withdrawn,
};

/// Reserve what one more operation needs from the running turn. Outside a
/// turn nothing is provisional and this does nothing.
pub fn reserve(host: *Host) !void {
    if (host.vat.turn_depth == 0) return;
    const queue = &host.turn_queue;
    try host.vat.enrollTurn(.{ .ctx = queue, .commit = commit, .abort = abort, .abort_notify = notifyAbort });
    try queue.entries.ensureUnusedCapacity(host.allocator, 1);
}

/// Record the operation about to queue on `id`, and say where it stands.
/// `reserve` made the room.
pub fn note(host: *Host, id: capability.PromiseId) Standing {
    if (host.vat.turn_depth == 0) return .kept;
    host.turn_queue.entries.appendAssumeCapacity(.{ .promise = id });
    return .provisional;
}

/// Move the last operation on `id`'s queue standing `from` to `to`. False
/// when there is none: its turn cancelled it, and its entry has nothing left.
fn restand(host: *Host, id: capability.PromiseId, from: Standing, to: Standing) bool {
    const row = host.capability_promises.getPtr(id) orelse return false;
    const index = lastStanding(row, from) orelse return false;
    row.operations.unpoppedMut()[index].standing = to;
    return true;
}

fn lastStanding(row: *const Row, standing: Standing) ?usize {
    const pending = row.operations.unpopped();
    var index = pending.len;
    while (index != 0) {
        index -= 1;
        if (pending[index].standing == standing) return index;
    }
    return null;
}

fn owner(queue: *TurnQueue) *Host {
    return @alignCast(@fieldParentPtr("turn_queue", queue));
}

/// Keep the running turn's operations. Entries a failed turn's notify still
/// owes stay: that turn ran this one from inside its notify.
fn commit(ctx: *anyopaque, _: *actors.Vat) void {
    const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
    const host = owner(queue);
    var owed: usize = 0;
    for (queue.entries.items) |entry| {
        if (!entry.withdrawn) {
            _ = restand(host, entry.promise, .provisional, .kept);
            continue;
        }
        queue.entries.items[owed] = entry;
        owed += 1;
    }
    queue.entries.shrinkRetainingCapacity(owed);
    if (owed == 0) sparse_index.trimEmptyList(&queue.entries, host.allocator);
}

/// Mark the failed turn's operations withdrawn. Nothing is told here:
/// `notifyAbort` fails their waiters once every participant has rolled back.
fn abort(ctx: *anyopaque, _: *actors.Vat, _: engine.Broken) void {
    const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
    const host = owner(queue);
    var owed: usize = 0;
    for (queue.entries.items) |entry| {
        if (!entry.withdrawn and !restand(host, entry.promise, .provisional, .withdrawn)) continue;
        queue.entries.items[owed] = .{ .promise = entry.promise, .withdrawn = true };
        owed += 1;
    }
    queue.entries.shrinkRetainingCapacity(owed);
}

fn notifyAbort(ctx: *anyopaque, _: *actors.Vat, broken: engine.Broken) void {
    const queue: *TurnQueue = @ptrCast(@alignCast(ctx));
    const host = owner(queue);
    // A waiter this fails may run a turn that queues again, so detach first.
    var entries = queue.entries;
    queue.entries = .empty;
    defer entries.deinit(host.allocator);
    for (entries.items) |entry| {
        const row = host.capability_promises.getPtr(entry.promise) orelse continue;
        const index = lastStanding(row, .withdrawn) orelse continue;
        var pending = row.removeOperation(host, index);
        operations.retireOperationTerminal(host, &pending, broken, null);
    }
}
