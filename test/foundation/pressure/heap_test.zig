//! `foundation.pressure.Heap`: one owner's heap over pools from a child
//! allocator. What it holds is what it took from the child, memory one size
//! frees serves another, and an empty pool goes back.

const std = @import("std");
const foundation = @import("glowcap").foundation;

const Heap = foundation.pressure.Heap;
const pool_unit = foundation.pressure.heap_pool_unit;
const across_threads = @import("glowcap").driver.heap_across_threads;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the heap passes the standard allocator contract" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    try std.heap.testAllocator(heap.allocator());
    try std.heap.testAllocatorAligned(heap.allocator());
    try std.heap.testAllocatorLargeAlignment(heap.allocator());
    try std.heap.testAllocatorAlignedShrink(heap.allocator());
}

test "a heap with nothing allocated holds at most its spare pool, and trim returns that" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    try expectEqual(0, heap.held);
    const one = try allocator.alloc(u8, 100);
    try expectEqual(pool_unit, heap.held);
    allocator.free(one);
    try expectEqual(pool_unit, heap.held);
    heap.trim();
    try expectEqual(0, heap.held);
}

test "memory freed at one size serves another size from the same pool" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    // Fill most of one pool with small blocks.
    var small: [200]?[]u8 = @splat(null);
    for (&small) |*slot| slot.* = try allocator.alloc(u8, 256);
    try expectEqual(pool_unit, heap.held);
    for (small) |slot| allocator.free(slot.?);
    // One block as large as all of them together fits where they were.
    const large = try allocator.alloc(u8, 200 * 256);
    try expectEqual(pool_unit, heap.held);
    allocator.free(large);
}

test "a block larger than a pool takes a pool of its own and returns it when freed" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const keep = try allocator.alloc(u8, 64);
    defer allocator.free(keep);
    const large = try allocator.alloc(u8, 5 * pool_unit);
    try expect(heap.held >= 6 * pool_unit and heap.held < 6 * pool_unit + 2 * std.heap.pageSize());
    allocator.free(large);
    try expectEqual(pool_unit, heap.held);
}

test "a large block grows and shrinks through the child and keeps its bytes" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var table = try allocator.alloc(u8, 3 * pool_unit);
    for (table, 0..) |*byte, index| byte.* = @truncate(index);
    table = try allocator.realloc(table, 40 * pool_unit);
    try expect(heap.held >= 40 * pool_unit and heap.held < 41 * pool_unit);
    for (table[0 .. 3 * pool_unit], 0..) |byte, index| try expectEqual(@as(u8, @truncate(index)), byte);
    table = try allocator.realloc(table, 2 * pool_unit);
    try expect(heap.held < 3 * pool_unit);
    table = try allocator.realloc(table, 100);
    try expectEqual(pool_unit, heap.held);
    for (table, 0..) |byte, index| try expectEqual(@as(u8, @truncate(index)), byte);
    allocator.free(table);
}

test "a block grows in place into the free memory after it" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var block = try allocator.alloc(u8, 1000);
    @memset(block, 0x5a);
    try expect(allocator.resize(block, 9000));
    block = block.ptr[0..9000];
    for (block[0..1000]) |byte| try expectEqual(0x5a, byte);
    const fence = try allocator.alloc(u8, 16);
    defer allocator.free(fence);
    try expect(allocator.resize(block, 100));
    allocator.free(block.ptr[0..100]);
}

test "what the heap holds stays near what is live through sessions that come and go" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var prng = std.Random.DefaultPrng.init(0x6865_6170);
    const random = prng.random();
    var most_held: usize = 0;
    var most_used: usize = 0;
    var most_live: usize = 0;
    // Each round stands for a session: it allocates blocks of one size
    // class and a table that doubles, then frees all of it, and the next
    // round uses a different size.
    for (0..48) |round| {
        const size = @as(usize, 24) << @intCast(round % 9);
        var blocks: std.ArrayList([]u8) = .empty;
        defer blocks.deinit(std.testing.allocator);
        var table = try allocator.alloc(u8, 64);
        var live: usize = table.len;
        while (live < 2 * 1024 * 1024) {
            const block = try allocator.alloc(u8, size + random.uintLessThan(usize, size / 4 + 1));
            try blocks.append(std.testing.allocator, block);
            live += block.len;
            if (blocks.items.len * 16 > table.len) {
                const wider = try allocator.alloc(u8, table.len * 2);
                live += wider.len - table.len;
                allocator.free(table);
                table = wider;
            }
        }
        most_live = @max(most_live, live);
        most_held = @max(most_held, heap.held);
        most_used = @max(most_used, Heap.holding(allocator).?);
        allocator.free(table);
        for (blocks.items) |block| allocator.free(block);
        try expectEqual(0, Heap.holding(allocator).?);
    }
    // Headers and the last pool's unused end are all the heap uses beyond
    // what was asked for. The smallest blocks here are 24 bytes, which a
    // 16-byte header makes half as large again. It holds no more than the
    // most it used and the empty pools it keeps.
    try expect(most_used < most_live + most_live / 2);
    try expect(most_held <= most_used + Heap.keep_least);
}

test "blocks never overlap and every pool returns through a random run" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var prng = std.Random.DefaultPrng.init(0x7069_6e65);
    const random = prng.random();
    const Live = struct { memory: []u8, alignment: std.mem.Alignment, mark: u8 };
    var live: [256]?Live = @splat(null);
    for (0..40_000) |step| {
        const slot = &live[random.uintLessThan(usize, live.len)];
        if (slot.*) |held| {
            for (held.memory) |byte| try expectEqual(held.mark, byte);
            if (random.boolean()) {
                const len = 1 + random.uintLessThan(usize, 2 * held.memory.len + 1);
                const moved = if (random.boolean())
                    allocator.rawRemap(held.memory, held.alignment, len, @returnAddress())
                else if (allocator.rawResize(held.memory, held.alignment, len, @returnAddress())) held.memory.ptr else null;
                if (moved) |pointer| {
                    for (pointer[0..@min(len, held.memory.len)]) |byte| try expectEqual(held.mark, byte);
                    const resized = pointer[0..len];
                    @memset(resized, held.mark);
                    slot.* = .{ .memory = resized, .alignment = held.alignment, .mark = held.mark };
                    continue;
                }
            }
            try expect(heap.owns(held.memory));
            allocator.rawFree(held.memory, held.alignment, @returnAddress());
            slot.* = null;
            continue;
        }
        const len: usize = switch (random.uintLessThan(u8, 20)) {
            0 => 1 + random.uintLessThan(usize, 3 * pool_unit),
            1...5 => 1 + random.uintLessThan(usize, 8192),
            else => 1 + random.uintLessThan(usize, 300),
        };
        const alignment: std.mem.Alignment = @fromBackingInt(@intCast(random.uintLessThan(u4, 13)));
        const pointer = allocator.rawAlloc(len, alignment, @returnAddress()) orelse return error.OutOfMemory;
        try expect(alignment.check(@intFromPtr(pointer)));
        if (step % 512 == 0) try expect(heap.intact());
        const mark: u8 = @truncate(step);
        @memset(pointer[0..len], mark);
        slot.* = .{ .memory = pointer[0..len], .alignment = alignment, .mark = mark };
    }
    for (&live) |*slot| if (slot.*) |held| {
        for (held.memory) |byte| try expectEqual(held.mark, byte);
        allocator.rawFree(held.memory, held.alignment, @returnAddress());
    };
    try expectEqual(0, Heap.holding(allocator).?);
    heap.trim();
    try expectEqual(0, heap.held);
}

test "a lent block is freed on another thread and the owner takes it back" {
    const heap: *Heap = try .create(std.testing.allocator, across_threads);
    defer heap.destroy();
    const allocator = heap.allocator();
    var lent: [64][]u8 = undefined;
    for (&lent) |*block| block.* = try allocator.alloc(u8, 900);
    var holder: std.mem.Allocator = undefined;
    for (lent) |block| holder = Heap.lend(allocator, block);
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(frees: std.mem.Allocator, blocks: []const []u8) void {
            for (blocks) |block| frees.free(block);
        }
    }.run, .{ holder, &lent });
    thread.join();
    // The owner takes every block back when it asks what it holds.
    try expectEqual(0, Heap.holding(allocator).?);
    try expectEqual(pool_unit, heap.held);
    try expect(heap.intact());
}

test "four threads free lent blocks while the owner allocates, and none is lost" {
    const heap: *Heap = try .create(std.testing.allocator, across_threads);
    defer heap.destroy();
    const allocator = heap.allocator();
    const each = 2000;
    var lent: [4][each][]u8 = undefined;
    var holders: [4]std.mem.Allocator = undefined;
    for (&lent, 0..) |*quarter, thread| for (quarter, 0..) |*block, index| {
        block.* = try allocator.alloc(u8, 24 + (index * 37 + thread) % 700);
        holders[thread] = Heap.lend(allocator, block.*);
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| thread.* = try std.Thread.spawn(.{}, struct {
        fn run(frees: std.mem.Allocator, blocks: []const []u8) void {
            for (blocks) |block| frees.free(block);
        }
    }.run, .{ holders[index], &lent[index] });
    // The owner allocates and frees while the blocks come back.
    for (0..20_000) |step| allocator.free(try allocator.alloc(u8, 16 + step % 900));
    for (threads) |thread| thread.join();
    allocator.free(try allocator.alloc(u8, 16));
    try expect(heap.intact());
    heap.trim();
    try expectEqual(0, heap.held);
}

test "a lent block outlasts its owner, and freeing the last one returns the heap" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    const allocator = heap.allocator();
    const block = try allocator.alloc(u8, 5000);
    @memset(block, 0x33);
    const holder = Heap.lend(allocator, block);
    heap.destroy();
    for (block) |byte| try expectEqual(0x33, byte);
    holder.free(block);
}

test "lending from an allocator that is no heap changes nothing" {
    var block: [16]u8 = undefined;
    const same = Heap.lend(std.testing.allocator, &block);
    try expectEqual(std.testing.allocator.vtable, same.vtable);
}

test "a block freed twice is refused, whether its pool is in use or spare" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const kept = try allocator.alloc(u8, 100);
    const twice = try allocator.alloc(u8, 100);
    try expect(heap.owns(twice));
    allocator.free(twice);
    try expect(!heap.owns(twice));
    // The last block of a pool leaves the pool spare, with no free block.
    try expect(heap.owns(kept));
    allocator.free(kept);
    try expect(!heap.owns(kept));
    // Its header says the heap keeps it, and no length makes it the caller's.
    try expect(!heap.owns(kept.ptr[0..112]));
}

test "a block whose header was written over is refused" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const first = try allocator.alloc(u8, 64);
    const second = try allocator.alloc(u8, 64);
    const third = try allocator.alloc(u8, 64);
    for ([_][]u8{ first, second, third }) |block| @memset(block, 0);
    const header: *[2]usize = @ptrFromInt(@intFromPtr(second.ptr) - 16);
    const whole = header.*;
    // Each word an overflow from `first` could reach, with each wrong value.
    for ([_][2]usize{
        .{ whole[0], whole[1] + 16 },
        .{ whole[0], whole[1] + 1024 },
        .{ whole[0], whole[1] | 1 },
        .{ whole[0], whole[1] | 2 },
        .{ whole[0], whole[1] | 4 },
        .{ whole[0], std.math.maxInt(usize) & ~@as(usize, 15) },
        .{ whole[0] + 16, whole[1] },
        .{ 0, whole[1] },
        .{ @intFromPtr(third.ptr), whole[1] },
    }) |forged| {
        header.* = forged;
        try expect(!heap.owns(second));
        // The forged size is refused when its holder says that length too.
        try expect(!heap.owns(second.ptr[0..@min(forged[1] & ~@as(usize, 15), 4096)]));
    }
    header.* = whole;
    try expect(heap.owns(second));
    // The length its holder says is part of the check.
    try expect(!heap.owns(second.ptr[0..200]));
    try expect(!heap.owns(second.ptr[0..8]));
    for ([_][]u8{ first, second, third }) |block| allocator.free(block);
}

test "memory that is no block of this heap is refused" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const other: *Heap = try .create(std.testing.allocator, .one_thread);
    defer other.destroy();
    const theirs = try other.allocator().alloc(u8, 64);
    defer other.allocator().free(theirs);
    try expect(other.owns(theirs));
    try expect(!heap.owns(theirs));
    // A place inside a block is not a block.
    const mine = try heap.allocator().alloc(u8, 256);
    defer heap.allocator().free(mine);
    @memset(mine, 0);
    try expect(!heap.owns(mine[64..128]));
    // A large block of another heap, and one whose length is wrong.
    const large = try other.allocator().alloc(u8, 3 * pool_unit);
    defer other.allocator().free(large);
    try expect(other.owns(large));
    try expect(!heap.owns(large));
    try expect(!other.owns(large[0..pool_unit]));
}

test "a lent block is not the owner's to free, and trim takes back one its holder freed" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const block = try allocator.alloc(u8, 3 * pool_unit);
    const holder = Heap.lend(allocator, block);
    try expect(!heap.owns(block));
    try expect(heap.held > 3 * pool_unit);
    holder.free(block);
    heap.trim();
    try expectEqual(0, heap.held);
}

test "a heap at its ceiling refuses a new pool and still serves from the pools it holds" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    heap.ceiling = 2 * pool_unit;
    var blocks: [1024][]u8 = undefined;
    var count: usize = 0;
    defer for (blocks[0..count]) |block| allocator.free(block);
    // tolerant: the refusal that ends the fill is what the test is for.
    while (count < blocks.len) : (count += 1) blocks[count] = allocator.alloc(u8, 200) catch break;
    try expect(count > 500 and count < blocks.len);
    try expectEqual(2 * pool_unit, heap.held);
    // Nothing larger than a pool fits, and a freed block is served again.
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 2 * pool_unit));
    allocator.free(blocks[count - 1]);
    blocks[count - 1] = try allocator.alloc(u8, 200);
    try expectEqual(2 * pool_unit, heap.held);
}

test "a large block gives up the spare pool to fit under the ceiling" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    allocator.free(try allocator.alloc(u8, 64));
    try expectEqual(pool_unit, heap.held);
    heap.ceiling = 3 * pool_unit;
    const large = try allocator.alloc(u8, 2 * pool_unit + 1024);
    defer allocator.free(large);
    try expect(heap.held <= 3 * pool_unit);
}

test "an allocation has a place exactly when the heap serves it" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    heap.ceiling = 2 * pool_unit;
    var blocks: std.ArrayList([]u8) = .empty;
    defer {
        for (blocks.items) |block| allocator.free(block);
        blocks.deinit(std.testing.allocator);
    }
    // Fill to the ceiling. Every size is asked about first, and the answer
    // is what the allocation then does.
    var random: std.Random.DefaultPrng = .init(0x9e37);
    var refused: usize = 0;
    while (refused < 64) {
        const len = random.random().uintLessThan(usize, 3 * pool_unit) >> random.random().uintLessThan(u5, 14);
        const placed = Heap.places(allocator, len);
        if (allocator.alloc(u8, len)) |block| {
            try expect(placed);
            try blocks.append(std.testing.allocator, block);
        } else |_| {
            try expect(!placed);
            refused += 1;
        }
        try expect(heap.held <= 2 * pool_unit);
    }
    try expect(Heap.places(std.testing.allocator, 1 << 40));
}

test "a large block grows into the room an empty pool held" {
    // A child that grows its last block where it is and no other, so the
    // test takes both ways a large block grows on every system.
    const buffer = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(pool_unit), 24 * pool_unit);
    defer std.testing.allocator.free(buffer);
    var child: std.heap.FixedBufferAllocator = .init(buffer);
    const heap: *Heap = try .create(child.allocator(), .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    allocator.free(try allocator.alloc(u8, 64));
    var large = try allocator.alloc(u8, 2 * pool_unit);
    defer allocator.free(large);
    // In place it needs one pool more, and has room for half of one.
    heap.ceiling = heap.held + pool_unit / 2;
    large = try allocator.realloc(large, 3 * pool_unit);
    try expectEqual(0, heap.empty_bytes);
    try expect(heap.held <= heap.ceiling);

    heap.ceiling = std.math.maxInt(usize);
    allocator.free(try allocator.alloc(u8, 64));
    const last = try allocator.alloc(u8, 2 * pool_unit);
    defer allocator.free(last);
    // Moved, it needs its new size while it holds the old.
    heap.ceiling = heap.held + 4 * pool_unit;
    large = try allocator.realloc(large, 4 * pool_unit);
    try expectEqual(0, heap.empty_bytes);
    try expect(heap.held <= heap.ceiling);
}

test "a heap whose ceiling drops gives back its spare and keeps none until it is under" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var kept: [3][]u8 = undefined;
    for (&kept) |*block| block.* = try allocator.alloc(u8, 40 * 1024);
    allocator.free(kept[2]);
    try expectEqual(3 * pool_unit, heap.held);
    try expectEqual(2 * pool_unit, Heap.holding(allocator).?);
    Heap.setCeiling(allocator, pool_unit);
    try expectEqual(2 * pool_unit, heap.held);
    allocator.free(kept[1]);
    try expectEqual(pool_unit, heap.held);
    allocator.free(kept[0]);
    try expectEqual(pool_unit, heap.held);
}

test "a block freed before its pool served another size is not the heap's to free again" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var blocks: [500][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocator.alloc(u8, 112);
    for (blocks, 0..) |block, index| if (index % 2 == 0) allocator.free(block);
    for (blocks, 0..) |block, index| if (index % 2 == 1) allocator.free(block);
    // No kept block joins to this size within `join_most`, so the empty
    // pool is taken whole for it.
    // Taken raw, so its bytes are as the freed blocks left them.
    const wide = allocator.rawAlloc(20_000, .of(u8), @returnAddress()).?[0..20_000];
    defer allocator.free(wide);
    try expectEqual(pool_unit, heap.held);
    for (blocks) |block| try expect(!heap.owns(block));
    try expect(heap.intact());
}

test "a freed block the heap keeps serves the next allocation of its size and is not freed twice" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const first = try allocator.alloc(u8, 200);
    const beside = try allocator.alloc(u8, 200);
    defer allocator.free(beside);
    allocator.free(first);
    // The heap would not free it again.
    try expect(!heap.owns(first));
    try expect(heap.intact());
    const again = try allocator.alloc(u8, 200);
    try expectEqual(first.ptr, again.ptr);
    try expect(heap.owns(again));
    allocator.free(again);
}

test "a block grows in place over the blocks after it that the heap kept" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    Heap.setCeiling(allocator, pool_unit);
    var blocks: [6][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocator.alloc(u8, 1008);
    const rest = try allocator.alloc(u8, 50_000);
    defer allocator.free(rest);
    for (blocks[1..5]) |block| allocator.free(block);
    // Four kept blocks are its room, and it takes none when they are not
    // enough.
    try expect(!allocator.resize(blocks[0], 6000));
    try expect(heap.intact());
    try expect(allocator.resize(blocks[0], 5000));
    // What it grew over is no block of the heap's to free again.
    for (blocks[1..5]) |block| try expect(!heap.owns(block));
    allocator.free(blocks[0].ptr[0..5000]);
    allocator.free(blocks[5]);
    try expect(heap.intact());
}

test "a small block aligned past a header's width takes no kept block" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var blocks: [8][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocator.alloc(u8, 96);
    defer for (blocks[1..]) |block| allocator.free(block);
    // The kept block of this size is not at the alignment asked for.
    for (&blocks) |*block| if (!std.mem.isAligned(@intFromPtr(block.ptr), 64)) std.mem.swap([]u8, &blocks[0], block);
    const kept = blocks[0];
    try expect(!std.mem.isAligned(@intFromPtr(kept.ptr), 64));
    allocator.free(kept);
    const aligned = try allocator.alignedAlloc(u8, .@"64", 96);
    try expect(std.mem.isAligned(@intFromPtr(aligned.ptr), 64));
    allocator.free(aligned);
    try expect(heap.intact());
}

test "blocks the heap keeps cost no pool and no refusal" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var blocks: [2 * Heap.join_most][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocator.alloc(u8, 400);
    const pools = heap.held;
    heap.ceiling = pools;
    // One block in each pool stays, so every other block is kept where it is.
    const per_pool = pool_unit / 416;
    for (blocks, 0..) |block, index| if (index % per_pool != 0) allocator.free(block);
    try expect(heap.intact());
    // No free block holds this and no pool may be taken, so the heap joins
    // every kept block it must.
    try expect(Heap.places(allocator, 40_000));
    const wide = try allocator.alloc(u8, 40_000);
    try expectEqual(pools, heap.held);
    allocator.free(wide);
    for (blocks, 0..) |block, index| if (index % per_pool == 0) allocator.free(block);
    // A pool whose last block is freed is empty, kept blocks and all.
    try expectEqual(0, Heap.holding(allocator).?);
    try expect(heap.intact());
}

test "a heap whose owner says use fell for good gives back its empty pools at once" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var blocks: [3 * Heap.keep_least / 1024][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocator.alloc(u8, 1000);
    for (blocks[1..]) |block| allocator.free(block);
    try expect(heap.held > 2 * Heap.keep_least);
    Heap.settle(allocator);
    try expectEqual(pool_unit + Heap.keep_least, heap.held);
    try expectEqual(pool_unit, Heap.holding(allocator).?);
    allocator.free(blocks[0]);
    try expect(heap.intact());
}

test "a heap keeps the pools of its recent peak, gives them back as frees go by, and keeps none over its ceiling" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var blocks: [3 * Heap.keep_least / 1024][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocator.alloc(u8, 1000);
    try expect(heap.held > 2 * Heap.keep_least);
    const peak = heap.held;
    for (blocks[0 .. blocks.len / 2]) |block| allocator.free(block);
    // Use that falls and may rise again costs no pool.
    try expect(heap.held - Heap.holding(allocator).? > Heap.keep_least);
    for (blocks[0 .. blocks.len / 2]) |*block| block.* = try allocator.alloc(u8, 1000);
    try expectEqual(peak, heap.held);
    for (blocks[0 .. blocks.len / 2]) |block| allocator.free(block);
    // Use that stays down gives the pools back, one each `peak_frees`.
    const before = heap.peak;
    for (0..Heap.peak_frees) |_| allocator.free(try allocator.alloc(u8, 1000));
    try expectEqual(before - pool_unit, heap.peak);
    for (0..Heap.peak_frees * (peak / pool_unit)) |_| allocator.free(try allocator.alloc(u8, 1000));
    try expect(heap.held - Heap.holding(allocator).? <= Heap.keep_least);
    Heap.setCeiling(allocator, pool_unit);
    try expectEqual(heap.held, Heap.holding(allocator).?);
    for (blocks[blocks.len / 2 ..]) |block| allocator.free(block);
    // Back under its ceiling, it keeps the one pool that fits there.
    try expectEqual(pool_unit, heap.held);
    try expectEqual(0, Heap.holding(allocator).?);
    try expect(heap.intact());
}

test "an allocation that finds no free block joins at most `join_most` kept blocks before it takes a pool" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    // Every other block is freed, so no kept block has a free neighbor and
    // joining them makes no block larger.
    const kept = 3 * Heap.join_most;
    var blocks: [2 * kept][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocator.alloc(u8, 48);
    defer for (blocks, 0..) |block, i| if (i % 2 == 1) allocator.free(block);
    for (blocks, 0..) |block, i| if (i % 2 == 0) allocator.free(block);
    try expectEqual(kept, heap.kept.count);

    var large: [64][]u8 = undefined;
    var taken: usize = 0;
    defer for (large[0..taken]) |block| allocator.free(block);
    while (heap.kept.count == kept) : (taken += 1) {
        try expect(taken < large.len);
        large[taken] = try allocator.alloc(u8, 8192);
    }
    try expectEqual(kept - Heap.join_most, heap.kept.count);
    try expect(heap.intact());
}

test "a large block that grows past the recent peak moves while the empty pools beside it go back" {
    // Force relocation even on systems whose page allocator cannot move
    // a mapping. Retire the old pool before the heap repairs its links.
    const Moving = struct {
        fn remap(_: *anyopaque, old: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
            const child = std.testing.allocator;
            const bytes = child.rawAlloc(len, alignment, ra) orelse return null;
            const kept = @min(old.len, len);
            @memcpy(bytes[0..kept], old[0..kept]);
            child.rawFree(old, alignment, ra);
            return bytes;
        }
    };
    var child = std.testing.allocator;
    var vtable = child.vtable.*;
    vtable.remap = Moving.remap;
    child.vtable = &vtable;
    const heap = try Heap.create(child, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    var grown = try allocator.alloc(u8, 1 << 20);
    var burst: [80][]u8 = undefined;
    for (&burst) |*block| block.* = try allocator.alloc(u8, 30_000);
    // The pool taken next after the large block is listed beside it. It
    // empties last here, so it is the first to go back.
    const beside = @intFromPtr(burst[0].ptr) & ~(pool_unit - 1);
    for (burst) |block| if (@intFromPtr(block.ptr) & ~(pool_unit - 1) != beside) allocator.free(block);
    for (burst) |block| if (@intFromPtr(block.ptr) & ~(pool_unit - 1) == beside) allocator.free(block);
    const empty = heap.empty_bytes;
    const was = grown.ptr;
    grown = allocator.remap(grown, 8 << 20) orelse return error.TestUnexpectedResult;
    try expect(grown.ptr != was);
    try expect(heap.empty_bytes < empty);
    try expect(heap.intact());
    allocator.free(grown);
}

test "a lent block is claimed once, on one thread and across threads" {
    for ([_]Heap.Sharing{ .one_thread, across_threads }) |sharing| {
        var word: usize = 0;
        try expect(sharing.claim(&word, 1));
        try expect(!sharing.claim(&word, 1));
        try expectEqual(@as(usize, 1), word);
    }
}
