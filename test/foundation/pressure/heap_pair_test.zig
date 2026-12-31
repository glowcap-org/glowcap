//! `foundation.pressure.Heap.placesBoth`: an owner that needs two blocks
//! asks about the second of the heap that holds the first. The heap laws
//! prove the answer (`test/foundation/pressure/heap_laws/SERVE.bend`).

const std = @import("std");
const foundation = @import("glowcap").foundation;

const Heap = foundation.pressure.Heap;
const pool_unit = foundation.pressure.heap_pool_unit;
const expect = std.testing.expect;

test "a heap with room for one pool has a place for either of two blocks and not for both" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    heap.ceiling = pool_unit;
    const most = pool_unit / 2 + 1024;
    try expect(Heap.places(allocator, most));
    try expect(!Heap.placesBoth(allocator, most, most));
    try expect(Heap.placesBoth(allocator, most, pool_unit / 4));
    // Asking took nothing the heap then lacks.
    const one = try allocator.alloc(u8, most);
    defer allocator.free(one);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, most));
    try expect(Heap.placesBoth(std.testing.allocator, std.math.maxInt(usize), std.math.maxInt(usize)));
}

test "two blocks a heap says it places are both served, through a heap filled and freed at random" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    heap.ceiling = 3 * pool_unit;
    var blocks: std.ArrayList([]u8) = .empty;
    defer {
        for (blocks.items) |block| allocator.free(block);
        blocks.deinit(std.testing.allocator);
    }
    var prng: std.Random.DefaultPrng = .init(0x51ab);
    const random = prng.random();
    var placed: usize = 0;
    var one_place_for_two: usize = 0;
    for (0..4_000) |_| {
        if (blocks.items.len != 0 and random.uintLessThan(u8, 5) < 2) {
            allocator.free(blocks.swapRemove(random.uintLessThan(usize, blocks.items.len)));
            continue;
        }
        const first = 1 + (random.uintLessThan(usize, 2 * pool_unit) >> random.uintLessThan(u5, 12));
        const second = 1 + (random.uintLessThan(usize, 2 * pool_unit) >> random.uintLessThan(u5, 12));
        const each = Heap.places(allocator, first) and Heap.places(allocator, second);
        if (Heap.placesBoth(allocator, first, second)) {
            placed += 1;
            try blocks.append(std.testing.allocator, try allocator.alloc(u8, first));
            try blocks.append(std.testing.allocator, try allocator.alloc(u8, second));
        } else if (each) {
            one_place_for_two += 1;
        }
        try expect(heap.held <= 3 * pool_unit);
        try expect(heap.intact());
    }
    try expect(placed > 100 and one_place_for_two != 0);
}

// A large block's pool is what the allocator under the heap takes from the
// system for it. Each child's rounding is written here as that allocator
// does it, and the heap's size is held to it.
// The search for a block starts at the class of the size asked, and below
// 512 bytes a class is one unit wide. A reach that is not a whole number of
// units would start at a class whose blocks are smaller than it.
test "an aligned block reaches a whole number of units on a target of either word size" {
    const reach = foundation.pressure.heap_small_reach_past;
    for ([_]usize{ 24, 32 }) |least| {
        var size: usize = 16;
        while (size <= 1024) : (size += 16) {
            var aligned_to: usize = 16;
            while (aligned_to <= 4096) : (aligned_to *= 2) {
                const reached = reach(least, size, aligned_to).?;
                try expect(reached % 16 == 0);
                try expect(reached >= size and (aligned_to == 16 or reached >= size + aligned_to + least));
            }
        }
    }
}

// What a block costs depends on its length and alignment alone, so a block
// that would have a pool to itself at its new length does not grow in place.
test "a block changed in place costs what one allocated at its new length costs" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const wide: std.mem.Alignment = .fromByteUnits(pool_unit / 2);
    const block = allocator.rawAlloc(16, wide, @returnAddress()).?;
    const holding = Heap.holding(allocator).?;
    const grown = pool_unit / 2 - 16;
    try expect(foundation.pressure.heap_cost(grown, wide) > pool_unit / 2);
    try expect(!allocator.rawResize(block[0..16], wide, grown, @returnAddress()));
    try std.testing.expectEqual(holding, Heap.holding(allocator).?);
    try expect(allocator.rawResize(block[0..16], wide, 64, @returnAddress()));
    allocator.rawFree(block[0..64], wide, @returnAddress());
}

test "a placement probe leaves an unsplittable tail available to the same request" {
    const heap = try Heap.create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    heap.ceiling = pool_unit;
    const allocator = heap.allocator();
    const header = foundation.pressure.HeapBlock.header;
    const reply = try allocator.alloc(u8, 4096);
    // Leave 1056 bytes after the pin. The last 16 cannot stand alone.
    const pin = try allocator.alloc(u8, foundation.pressure.heap_pool_room - 3 * header - reply.len - 1056);
    defer allocator.free(pin);
    allocator.free(reply);
    try expect(Heap.placesBoth(allocator, 1040, 4096));
    const first = try allocator.alloc(u8, 1040);
    defer allocator.free(first);
    const second = try allocator.alloc(u8, 4096);
    defer allocator.free(second);
}
