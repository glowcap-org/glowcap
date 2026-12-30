//! Large blocks each occupy a pool. The heap must charge the entire pool,
//! preserve the block across moves and release it on every platform.

const std = @import("std");
const foundation = @import("glowcap").foundation;
const Heap = foundation.pressure.Heap;
const pool_unit = foundation.pressure.heap_pool_unit;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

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
    try expectEqual(foundation.pressure.heap_cost(table.len, .of(u8)), heap.held);
    for (table[0 .. 3 * pool_unit], 0..) |byte, index| try expectEqual(@as(u8, @truncate(index)), byte);
    table = try allocator.realloc(table, 2 * pool_unit);
    try expectEqual(foundation.pressure.heap_cost(table.len, .of(u8)), heap.held);
    table = try allocator.realloc(table, 100);
    try expectEqual(pool_unit, heap.held);
    for (table, 0..) |byte, index| try expectEqual(@as(u8, @truncate(index)), byte);
    allocator.free(table);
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
