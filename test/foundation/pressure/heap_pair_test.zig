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
    try expect(Heap.placesBoth(std.testing.allocator, 1 << 40, 1 << 40));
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

test "a large block the heap refuses costs it no empty pool" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const pin = try allocator.alloc(u8, 64);
    defer allocator.free(pin);
    // A second pool is taken and left empty.
    const spare = try allocator.alloc(u8, pool_unit / 2 + 1024);
    const filler = try allocator.alloc(u8, pool_unit / 2 + 1024);
    allocator.free(filler);
    allocator.free(spare);
    try std.testing.expectEqual(2 * pool_unit, heap.held);
    try std.testing.expectEqual(pool_unit, heap.empty_bytes);
    // No ceiling this low has room for the block, with the empty pool or
    // without it, so the heap gives nothing back to find that out.
    heap.ceiling = 3 * pool_unit;
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 3 * pool_unit));
    try std.testing.expectEqual(2 * pool_unit, heap.held);
    try std.testing.expectEqual(pool_unit, heap.empty_bytes);
}

// A large block's pool is what the allocator under the heap takes from the
// system for it. Each child's rounding is written here as that allocator
// does it, and the heap's size is held to it.
test "a large block's pool is the size its child takes from the system" {
    const under = foundation.pressure.heap_large_len_under;
    const Child = foundation.pressure.HeapChild;
    // It places nothing above its own page's alignment.
    try expect(Child.doubled_pages.alignmentFor(2 * pool_unit) == null);
    try std.testing.expectEqual(@as(?usize, 2 * pool_unit), Child.pages.alignmentFor(2 * pool_unit));
    var prng: std.Random.DefaultPrng = .init(0x1a46e);
    const random = prng.random();
    for (0..20_000) |_| {
        const alignment = @as(usize, 16) << random.uintLessThan(u5, 13);
        const offset = std.mem.alignForward(usize, 16 * (1 + random.uintLessThan(usize, 8)), alignment);
        const size = 16 * (1 + (random.uintLessThan(usize, 1 << 22) >> random.uintLessThan(u5, 12)));
        // A larger block never takes less, under either child.
        const more = 16 * random.uintLessThan(usize, 1 << 14);
        // The system's page allocator maps whole pages.
        for ([_]usize{ 4 << 10, 16 << 10, 64 << 10 }) |page| {
            const len = under(.pages, page, offset, size).?;
            try std.testing.expectEqual(len, Child.pages.charge(len));
            try expect(len >= pool_unit and len >= offset + size and len % page == 0);
            try expect(under(.pages, page, offset, size + more).? >= len);
            try expect(len == pool_unit or len - page < offset + size);
        }
        // The wasm allocator adds a word and takes a power of two of 64 KiB.
        // It sizes an allocation by its alignment when that is the larger.
        const len = under(.doubled_pages, 64 << 10, offset, size).?;
        const word = 4;
        const asked = Child.doubled_pages.alignmentFor(alignment).?;
        const pages = (@max(len + word, asked) + (64 << 10) + (word - 1)) / (64 << 10);
        try expect(len >= offset + size and std.math.isPowerOfTwo(pages));
        try std.testing.expectEqual(pages * pool_unit, Child.doubled_pages.charge(len));
        try expect(pages == 1 or (pages / 2) * (64 << 10) < offset + size + 16);
        try expect(under(.doubled_pages, 64 << 10, offset, size + more).? >= len);
    }
    try expect(under(.pages, 4 << 10, 32, std.math.maxInt(usize) / 2) == null);
    try expect(under(.doubled_pages, 64 << 10, 32, std.math.maxInt(usize) / 2) == null);
}

test "a heap counts what a large block takes from its child in whole pages" {
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const allocator = heap.allocator();
    const large = try allocator.alloc(u8, pool_unit + 100);
    defer allocator.free(large);
    try std.testing.expectEqual(0, heap.held % std.heap.pageSize());
    try std.testing.expectEqual(foundation.pressure.heap_cost(pool_unit + 100, .of(u8)), heap.held);
}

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
