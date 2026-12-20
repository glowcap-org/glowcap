//! A caller can wait on many promises, and a promise can carry work for
//! many callers. Count each pair so close visits only that caller's queues.
//! Only ids survive here. Both the promise table and its FIFOs can move.
const std = @import("std");
const engine = @import("engine");
const Id = @import("../capability.zig").PromiseId;
const sparse = @import("../sparse_index.zig");
const Owner = ?engine.PeerHandle;
const Allocator = std.mem.Allocator;
const Queues = @This();

owners: std.AutoHashMapUnmanaged(Owner, Counts) = .empty,

// Keep the first queue inline. Repeatedly waiting on one promise and
// draining it needs no allocations once the owner table is warm.
const Counts = struct {
    id: Id,
    count: usize = 1,
    others: std.array_hash_map.Auto(Id, usize) = .empty,

    fn get(self: *Counts, id: Id) ?*usize {
        return if (id == self.id) &self.count else self.others.getPtr(id);
    }
};

pub fn deinit(self: *Queues, allocator: Allocator) void {
    var owners = self.owners.valueIterator();
    while (owners.next()) |counts| counts.others.deinit(allocator);
    self.owners.deinit(allocator);
    self.* = .{};
}

pub fn first(self: *const Queues, owner: Owner) ?struct { id: Id, count: usize } {
    const counts = self.owners.getPtr(owner) orelse return null;
    return .{ .id = counts.id, .count = counts.count };
}

pub fn add(self: *Queues, allocator: Allocator, owner: Owner, id: Id) error{OutOfMemory}!void {
    const entry = try self.owners.getOrPut(allocator, owner);
    const counts = entry.value_ptr;
    if (!entry.found_existing) {
        counts.* = .{ .id = id };
    } else if (counts.id == id) {
        counts.count += 1;
    } else {
        const slot = try counts.others.getOrPut(allocator, id);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += 1;
    }
}

pub fn remove(self: *Queues, allocator: Allocator, owner: Owner, id: Id) void {
    self.removeMany(allocator, owner, id, 1);
}

pub fn removeMany(self: *Queues, allocator: Allocator, owner: Owner, id: Id, count: usize) void {
    const counts = self.owners.getPtr(owner).?;
    const n = counts.get(id).?;
    std.debug.assert(count > 0 and count <= n.*);
    n.* -= count;
    if (n.* != 0) return;
    if (counts.id != id) {
        std.debug.assert(counts.others.swapRemove(id));
    } else if (counts.others.pop()) |next| {
        counts.id = next.key;
        counts.count = next.value;
    } else {
        counts.others.deinit(allocator);
        std.debug.assert(self.owners.remove(owner));
        if (self.owners.count() == 0) sparse.settleEmptied(&self.owners, allocator);
    }
}

/// The whole FIFO moves. The first visit for each owner renames its
/// entry or combines it with an existing one. Removing first guarantees
/// room for the new key even after settlement has committed.
pub fn move(self: *Queues, owner: Owner, from: Id, to: Id) void {
    const counts = self.owners.getPtr(owner).?;
    if (counts.id == from) {
        counts.id = to;
        if (counts.others.fetchSwapRemove(to)) |old| counts.count += old.value;
    } else if (counts.others.fetchSwapRemove(from)) |old| {
        if (counts.get(to)) |n| {
            n.* += old.value;
        } else {
            counts.others.putAssumeCapacity(to, old.value);
        }
    }
}

/// Test only. Consume and restore every count without allocating scratch
/// space or scanning a shared queue once per caller.
pub fn check(self: *Queues, host: *@import("../host.zig").Host) void {
    var rows = host.capability_promises.iterator();
    while (rows.next()) |row| {
        for (row.value_ptr.operations().unpopped()) |*op| {
            const n = self.owners.getPtr(op.owner()).?.get(row.key_ptr.*).?;
            std.debug.assert(n.* != 0);
            n.* -= 1;
        }
    }
    var owners = self.owners.iterator();
    while (owners.next()) |owner| {
        if (owner.key_ptr.*) |peer| std.debug.assert(host.sessions.contains(peer));
        std.debug.assert(owner.value_ptr.count == 0);
        for (owner.value_ptr.others.values()) |n| std.debug.assert(n == 0);
    }
    rows = host.capability_promises.iterator();
    while (rows.next()) |row| {
        for (row.value_ptr.operations().unpopped()) |*op| {
            self.owners.getPtr(op.owner()).?.get(row.key_ptr.*).?.* += 1;
        }
    }
}
