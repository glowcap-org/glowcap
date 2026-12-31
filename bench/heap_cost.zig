//! What a heap of one owner's costs with no Host around it: the time to
//! allocate and free a session's blocks, beside the shared allocator, and
//! how far what the heap holds can pass what its owner asked for.
const std = @import("std");
const glowcap = @import("glowcap");
const profile = @import("support/profile.zig");
const nowNs = @import("support/clock.zig").nowNs;

const Heap = glowcap.foundation.pressure.Heap;

/// Nanoseconds to allocate and free one block, as a session does it: every
/// block of the session allocated, then every one freed in another order.
pub fn churn(io: std.Io, gpa: std.mem.Allocator, allocator: std.mem.Allocator, count: usize, phase: [*:0]const u8) !f64 {
    const blocks = try gpa.alloc([]u8, count);
    defer gpa.free(blocks);
    const rounds = 8;
    // A stride with no factor in common with the count visits every block.
    var stride: usize = 7919;
    while (std.math.gcd(stride, count) != 1) stride += 2;
    profile.begin();
    const start = nowNs(io);
    for (0..rounds) |_| {
        for (blocks, 0..) |*block, index| {
            block.* = allocator.alloc(u8, 129 + (index * 37) % 128) catch |err| {
                for (blocks[0..index]) |allocated| allocator.free(allocated);
                return err;
            };
            block.*[0] = @truncate(index);
        }
        for (0..count) |index| allocator.free(blocks[(index * stride) % count]);
    }
    const elapsed = nowNs(io) - start;
    profile.end(phase);
    return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(rounds * count));
}

pub const Squeeze = struct {
    /// Bytes the owner has allocated at the end.
    asked: usize,
    /// Bytes the heap holds for them.
    held: usize,
    /// Bytes the heap held while only the pinning blocks were left.
    pinned_held: usize,
    pinned_asked: usize,
};

/// The most a partner that chooses sizes can make a heap hold beyond what
/// its owner counts: fill to `fill` bytes with small blocks, free all but
/// one in each pool, then fill again with blocks that need most of a pool.
/// With a `ceiling` the heap refuses to hold more, and the second fill ends
/// at its first refusal.
pub fn squeeze(gpa: std.mem.Allocator, fill: usize, ceiling: ?usize) !Squeeze {
    const heap: *Heap = try .create(gpa, .one_thread);
    defer heap.destroy();
    heap.ceiling = ceiling orelse heap.ceiling;
    const allocator = heap.allocator();
    const Small = [200]u8;
    const big = 60 * 1024;
    const Block = glowcap.foundation.pressure.HeapBlock;
    // Only the first fill needs individual frees. Destroying the heap
    // returns all the pinned blocks and the entire second fill.
    const blocks = try gpa.alloc(*Small, @divCeil(fill, @sizeOf(Small)));
    defer gpa.free(blocks);
    for (blocks) |*block| block.* = try allocator.create(Small);

    // A fresh heap fills one small pool at a time. Pin the middle of
    // each actual run, including the last partly filled pool.
    const filled = Heap.holding(allocator).?;
    var kept: usize = 0;
    var start: usize = 0;
    while (start < blocks.len) {
        const pool = Block.from(blocks[start]).smallPool();
        var end = start + 1;
        while (end < blocks.len and Block.from(blocks[end]).smallPool() == pool) end += 1;
        const middle = start + (end - start) / 2;
        for (blocks[start..end], start..) |block, index| {
            if (index != middle) allocator.destroy(block);
        }
        kept += 1;
        start = end;
    }
    if (kept * glowcap.foundation.pressure.heap_pool_unit != filled or Heap.holding(allocator).? != filled)
        return error.WrongPoolCount;

    const pinned = kept * @sizeOf(Small);
    var asked = pinned;
    // tolerant: a heap at its ceiling ends the fill, and the figures say where.
    while (asked < fill) : (asked += big) _ = allocator.alloc(u8, big) catch break;
    return .{ .asked = asked, .held = heap.held, .pinned_held = filled, .pinned_asked = pinned };
}
