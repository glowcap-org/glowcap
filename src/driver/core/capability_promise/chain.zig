//! The chain of settled promises: a promise fulfilled to another promise's
//! capability, which may itself be fulfilled onward. One walk follows it,
//! bounded by `max_resolution_chain`, and a settle that would close a loop or
//! pass the bound is refused here.

const engine = @import("engine");

const capability = @import("../capability.zig");
const host_mod = @import("../host.zig");
const promise_row = @import("row.zig");
const settled_data = @import("settled_data.zig");

const Host = host_mod.Host;
const Row = promise_row.Row;

/// Where a capability's chain of settled promises ends: the first
/// capability that is not a promise fulfilled to another one, and the
/// promise rows followed to reach it. `pending` names that end when it is a
/// promise that has not settled.
pub const ChainEnd = struct { ref: capability.Ref, hops: usize, pending: ?capability.PromiseId = null };

/// Follow `ref` through promises fulfilled to other capabilities. The chain
/// ends at a non-promise target, a promise in any other state, a missing row,
/// or a capability that no longer resolves. Null when the chain is longer
/// than `max_resolution_chain`, the bound the engine holds a stored
/// resolution chain to. This is the one walk over fulfilled rows.
///
/// A settle never makes a chain past the bound (`chainRefusal`), but a chain
/// can still grow behind the walk's start: a row that settles to a pending
/// row, which later settles onward, lengthens the chain from its head end. A
/// walk from that head can then pass the bound.
pub fn chainEnd(self: *const Host, ref: capability.Ref) ?ChainEnd {
    var current = ref;
    var hops: usize = 0;
    while (true) {
        const target = self.capabilities.resolve(current) orelse break;
        if (target != .deferred) break;
        const row = self.capability_promises.getPtr(target.deferred) orelse break;
        if (row.state != .fulfilled) {
            if (row.state.isPending()) return .{ .ref = current, .hops = hops, .pending = target.deferred };
            break;
        }
        if (hops == self.opts.limits.max_resolution_chain) return null;
        hops += 1;
        current = row.state.fulfilled;
    }
    return .{ .ref = current, .hops = hops };
}

/// The promise still pending that `ref` stands for: the end of its chain,
/// when that end is a promise that has not settled. A send, a forward, or an
/// operation moved by an earlier settle queues there. Null for every other
/// end, which routes and reports its own state.
pub fn pendingEnd(self: *const Host, ref: capability.Ref) ?capability.PromiseId {
    return (chainEnd(self, ref) orelse return null).pending;
}

/// Why `id` may not settle to `ref`: the chain from `ref` comes back to `id`,
/// a loop nothing outside it settles, or one more hop would carry it past
/// `max_resolution_chain`. A chain that ends at data comes back when the data
/// holds `id` (`settled_data.refusal`). Every settle to a capability passes
/// here or `endRefusal` first, so no fulfilled row joins a cycle or an
/// over-long chain from its tail.
pub fn chainRefusal(self: *const Host, id: capability.PromiseId, ref: capability.Ref) ?[]const u8 {
    const end = chainEnd(self, ref) orelse return engine.resolution_chain.chain_limit_message;
    const target = self.capabilities.resolve(end.ref);
    return endRefusal(self, id, if (target) |found| switch (found) {
        .deferred => |promise| promise,
        else => null,
    } else null, end.hops);
}

/// `chainRefusal` for a chain already followed `hops` rows to its end, `end`
/// when that is a promise. A settle to a promise it names by its row, with no
/// capability for it yet, asks here directly.
pub fn endRefusal(self: *const Host, id: capability.PromiseId, end: ?capability.PromiseId, hops: usize) ?[]const u8 {
    if (end) |promise| {
        if (promise == id) return engine.resolution_chain.cycle_message;
        if (self.capability_promises.getPtr(promise)) |row| if (settled_data.heldData(row)) |data|
            if (settled_data.refusal(self, id, data)) |message| return message;
    }
    if (hops >= self.opts.limits.max_resolution_chain) return engine.resolution_chain.chain_limit_message;
    return null;
}

/// The capability a promise settled to, at the end of its chain of settled
/// promises. A chain that ends at an unsettled promise reports that one's
/// state.
pub fn resolvedRef(self: *Host, id: capability.PromiseId) !capability.Ref {
    const row = self.capability_promises.get(id) orelse return error.UnknownCapability;
    // A chain past the bound reads as broken (`chainEnd` says how one grows).
    const end = chainEnd(self, try settledRef(row.state)) orelse return error.PromiseBroken;
    const target = try self.capabilities.liveTarget(end.ref);
    if (target != .deferred) return end.ref;
    const last = self.capability_promises.get(target.deferred) orelse return error.UnknownCapability;
    return settledRef(last.state);
}

fn settledRef(state: Row.State) !capability.Ref {
    return switch (state) {
        .pending, .settling, .settling_data => error.PromisePending,
        .breaking, .broken => error.PromiseBroken,
        // Data is not a target. The listen path reads it.
        .fulfilled_data => error.UncallableTarget,
        .fulfilled => |ref| ref,
    };
}
