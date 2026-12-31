//! The pressure allocator: an allocator that counts every byte through a pressure
//! limiter. The count equals what is allocated after every call, a refused or
//! failed allocation counts nothing, no allocation passes the hard limit
//! unless its work gives memory back, none passes the limit above that, and
//! new work is refused exactly while the soft limit or more is allocated.

const std = @import("std");
const foundation = @import("glowcap").foundation;
const Allocator = foundation.pressure.Allocator;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const limits: Allocator.Limits = .{ .soft = 60, .hard = 80, .limit = 100 };

test "an allocation is counted and a free gives it back" {
    var limit = try Allocator.init(std.testing.allocator, limits);
    const allocator = limit.allocator();
    const first = try allocator.alloc(u8, 50);
    try expectEqual(50, limit.allocated());
    const second = try allocator.alloc(u8, 30);
    try expectEqual(80, limit.allocated());
    // One byte past the hard limit fails and counts nothing.
    try expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    try expectEqual(80, limit.allocated());
    allocator.free(second);
    allocator.free(first);
    try expectEqual(0, limit.allocated());
}

test "new work is refused from the soft limit and started work grows to the hard limit" {
    var limit = try Allocator.init(std.testing.allocator, limits);
    const allocator = limit.allocator();
    const most = try allocator.alloc(u8, 59);
    try std.testing.expect(!limit.refusesNew());
    const one = try allocator.alloc(u8, 1);
    try std.testing.expect(limit.refusesNew());
    try std.testing.expect(!limit.refusal().hard);
    const grown = try allocator.alloc(u8, 20);
    try std.testing.expect(limit.refusal().hard);
    try expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    try expectEqual(21, limit.refusal().bytes);
    allocator.free(grown);
    try std.testing.expect(limit.refusesNew());
    // The byte the hard limit refused still waits, so one byte under the
    // soft limit starts no new work until that byte is allocated.
    allocator.free(one);
    try std.testing.expect(limit.refusesNew());
    const waited = try allocator.alloc(u8, 1);
    allocator.free(waited);
    try std.testing.expect(!limit.refusesNew());
    allocator.free(most);
}

test "an allocation the hard limit refused holds new work until one that large fits or its owner forgets it" {
    var limit = try Allocator.init(std.testing.allocator, limits);
    const allocator = limit.allocator();
    // Nothing is held, and 81 bytes can never fit under a hard limit of 80.
    try expectError(error.OutOfMemory, allocator.alloc(u8, 81));
    try expectEqual(0, limit.allocated());
    try std.testing.expect(limit.refusesNew());
    try expectEqual(81, limit.refusal().bytes);
    try std.testing.expect(limit.refusal().hard);
    // A smaller allocation is not the one that waits.
    const small = try allocator.alloc(u8, 8);
    try std.testing.expect(limit.refusesNew());
    allocator.free(small);
    limit.forgetUnmet();
    try expectEqual(0, limit.refusal().bytes);
    try std.testing.expect(!limit.refusesNew());
}

test "work that gives memory back allocates above the hard limit and other work does not" {
    var limit = try Allocator.init(std.testing.allocator, limits);
    const allocator = limit.allocator();
    const full = try allocator.alloc(u8, 80);
    try expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    const freeing = limit.beginFreeing();
    const scratch = try allocator.alloc(u8, 20);
    try expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    freeing.end();
    try expectEqual(100, limit.allocated());
    // What the freeing work still holds counts against everyone after it.
    try expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    allocator.free(scratch);
    allocator.free(full);
    try expectEqual(0, limit.allocated());
}

test "limits are in order and never set below what is allocated" {
    try expectError(error.MarksOutOfOrder, Allocator.init(std.testing.allocator, .{ .soft = 0, .hard = 80, .limit = 80 }));
    try expectError(error.MarksOutOfOrder, Allocator.init(std.testing.allocator, .{ .soft = 80, .hard = 80, .limit = 90 }));
    try expectError(error.MarksOutOfOrder, Allocator.init(std.testing.allocator, .{ .soft = 60, .hard = 80, .limit = 79 }));
    var limit = try Allocator.init(std.testing.allocator, limits);
    try expectEqual(limits, limit.limitsNow().?);
    const allocator = limit.allocator();
    const held = try allocator.alloc(u8, 50);
    defer allocator.free(held);
    try expectError(error.MarksBelowUse, limit.setLimits(.{ .soft = 10, .hard = 40, .limit = 49 }));
    try expectError(error.MarksOutOfOrder, limit.setLimits(.{ .soft = 70, .hard = 60, .limit = 90 }));
    try expectEqual(limits, limit.limitsNow().?);
    try std.testing.expect(!limit.refusesNew());
    // Lowering the soft limit to what is held starts refusing at once.
    try limit.setLimits(.{ .soft = 50, .hard = 90, .limit = 90 });
    try std.testing.expect(limit.refusesNew());
    try expectEqual(90, limit.limitsNow().?.hard);
    // Null limits only count, and refuse nothing whatever is held or was
    // refused.
    try expectError(error.OutOfMemory, allocator.alloc(u8, 60));
    try std.testing.expect(limit.refusesNew());
    try limit.setLimits(null);
    try expectEqual(null, limit.limitsNow());
    try std.testing.expect(!limit.refusesNew());
    var counting = Allocator.counting(std.testing.allocator);
    try expectEqual(null, counting.limitsNow());
    const counted = try counting.allocator().alloc(u8, 4096);
    try expectEqual(4096, counting.allocated());
    counting.allocator().free(counted);
}

test "a child allocator that fails leaves the count unchanged" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var limit = try Allocator.init(failing.allocator(), limits);
    const allocator = limit.allocator();
    const block = try allocator.alloc(u8, 16);
    defer allocator.free(block);
    @memset(block, 0x5a);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try expectError(error.OutOfMemory, allocator.alloc(u8, 30));
    try expectEqual(block.len, limit.allocated());
    for (1..limits.hard + 1) |len| {
        if (len == block.len) continue;
        try std.testing.expect(!allocator.resize(block, len));
        try expectEqual(null, allocator.remap(block, len));
        try expectEqual(block.len, limit.allocated());
        try std.testing.expect(!limit.refusesNew());
        try std.testing.expect(std.mem.allEqual(u8, block, 0x5a));
    }
}

test "growing and shrinking in place are counted by their difference" {
    var buffer: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var limit = try Allocator.init(fixed.allocator(), limits);
    const allocator = limit.allocator();
    var memory = try allocator.alloc(u8, 10);
    try std.testing.expect(allocator.resize(memory, 70));
    memory.len = 70;
    try expectEqual(70, limit.allocated());
    // Growth past the hard limit is refused in place and by moving.
    try std.testing.expect(!allocator.resize(memory, 81));
    try expectEqual(null, allocator.remap(memory, 81));
    try expectEqual(70, limit.allocated());
    memory = allocator.remap(memory, 30) orelse return error.TestUnexpectedResult;
    try expectEqual(30, limit.allocated());
    memory = allocator.remap(memory, 80) orelse return error.TestUnexpectedResult;
    try expectEqual(80, limit.allocated());
    try std.testing.expect(allocator.resize(memory, 5));
    memory.len = 5;
    try expectEqual(5, limit.allocated());
    allocator.free(memory);
    try expectEqual(0, limit.allocated());
}

test "the count equals what is allocated through a random run" {
    const hard = 4096;
    var limit = try Allocator.init(std.testing.allocator, .{ .soft = 2048, .hard = hard, .limit = hard });
    const allocator = limit.allocator();
    var prng = std.Random.DefaultPrng.init(0x6c696d6974);
    const random = prng.random();
    var live: [32][]u8 = undefined;
    var count: usize = 0;
    var expected: u64 = 0;
    var refused: usize = 0;
    defer for (live[0..count]) |memory| allocator.free(memory);

    for (0..20_000) |_| {
        switch (random.uintLessThan(u8, 3)) {
            0 => if (count < live.len) {
                const len = random.uintLessThan(usize, 700);
                if (allocator.alloc(u8, len)) |memory| {
                    live[count] = memory;
                    count += 1;
                    expected += len;
                } else |_| refused += 1;
            },
            1 => if (count != 0) {
                const at = random.uintLessThan(usize, count);
                const len = random.uintLessThan(usize, 700);
                if (allocator.realloc(live[at], len)) |memory| {
                    expected = expected - live[at].len + len;
                    live[at] = memory;
                } else |_| refused += 1;
            },
            else => if (count != 0) {
                const at = random.uintLessThan(usize, count);
                expected -= live[at].len;
                allocator.free(live[at]);
                count -= 1;
                live[at] = live[count];
            },
        }
        try expectEqual(expected, limit.allocated());
        limit.forgetUnmet();
        try expectEqual(expected >= 2048, limit.refusesNew());
        try std.testing.expect(expected <= hard);
    }
    try std.testing.expect(refused > 100);
}

test "over a heap the count is what each block takes, and the heap holds no more than the hard limit" {
    const heap: *foundation.pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const unit = foundation.pressure.heap_pool_unit;
    var memory: Allocator = try .init(heap.allocator(), .{ .soft = 8 * unit, .hard = 16 * unit, .limit = 20 * unit });
    const allocator = memory.allocator();
    // A block of 200 bytes takes 208 and a 16-byte header.
    const one = try allocator.alloc(u8, 200);
    try std.testing.expectEqual(224, memory.allocated());
    allocator.free(one);
    try std.testing.expectEqual(0, memory.allocated());

    // A partner pins one small block in each pool, then asks for blocks that
    // need most of a pool. The count has room, and the heap's ceiling refuses.
    var pins: std.ArrayList([]u8) = .empty;
    defer pins.deinit(std.testing.allocator);
    var filled: usize = 0;
    while (heap.held < 12 * unit) : (filled += 1) try pins.append(std.testing.allocator, try allocator.alloc(u8, 200));
    var kept: usize = 0;
    for (pins.items, 0..) |pin, index| {
        if (index % 300 == 150) {
            pins.items[kept] = pin;
            kept += 1;
        } else allocator.free(pin);
    }
    pins.shrinkRetainingCapacity(kept);
    var larges: std.ArrayList([]u8) = .empty;
    defer larges.deinit(std.testing.allocator);
    // tolerant: the refusal that ends the fill is what the test is for.
    while (allocator.alloc(u8, 60 * 1024)) |large| try larges.append(std.testing.allocator, large) else |_| {}
    try std.testing.expect(heap.held <= 16 * unit);
    try std.testing.expect(memory.allocated() < 16 * unit);
    try std.testing.expect(memory.refusesNew());

    // Work that frees may pass the hard limit, up to the limit nothing passes.
    const freeing = memory.beginFreeing();
    const above = try allocator.alloc(u8, 3 * unit);
    try std.testing.expect(heap.held > 16 * unit and heap.held <= 20 * unit);
    allocator.free(above);
    freeing.end();

    for (larges.items) |large| allocator.free(large);
    for (pins.items) |pin| allocator.free(pin);
    try std.testing.expectEqual(0, memory.allocated());
}

test "an allocation a heap has no place for is unmet until one as large is made" {
    const heap: *foundation.pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const unit = foundation.pressure.heap_pool_unit;
    var memory: Allocator = try .init(heap.allocator(), .{ .soft = 8 * unit, .hard = 9 * unit, .limit = 12 * unit });
    const allocator = memory.allocator();
    // Seven pools each keep one block, so the count is far under the soft
    // limit and the heap has room for two pools more.
    var pins: [7][]u8 = undefined;
    for (&pins) |*pin| pin.* = try allocator.alloc(u8, 40 * 1024);
    defer for (pins) |pin| allocator.free(pin);
    try std.testing.expect(!memory.refusesNew());
    try std.testing.expect(!memory.places(3 * unit));
    try expectError(error.OutOfMemory, allocator.alloc(u8, 3 * unit));
    try std.testing.expect(memory.refusesNew());
    // A smaller allocation is made and the refusal stands.
    const small = try allocator.alloc(u8, 64);
    defer allocator.free(small);
    try std.testing.expect(memory.refusesNew());
    // Work that frees has the room above the hard limit, and remembers
    // nothing when it is refused.
    memory.forgetUnmet();
    const freeing = memory.beginFreeing();
    try expectError(error.OutOfMemory, allocator.alloc(u8, 6 * unit));
    try std.testing.expect(!memory.refusesNew());
    allocator.free(try allocator.alloc(u8, 3 * unit));
    freeing.end();
}

test "over a heap a block that changes length within what it costs leaves the count" {
    const heap: *foundation.pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const unit = foundation.pressure.heap_pool_unit;
    var memory: Allocator = try .init(heap.allocator(), .{ .soft = 8 * unit, .hard = 9 * unit, .limit = 12 * unit });
    const allocator = memory.allocator();
    var block = try allocator.alloc(u8, 10);
    const counted = memory.allocated();
    try expectEqual(foundation.pressure.heap_cost(10, .of(u8)), counted);
    // Lengths of 1 to 16 take the same block.
    for ([_]usize{ 12, 16, 1, 10 }) |len| {
        try std.testing.expect(allocator.resize(block, len));
        block.len = len;
        try expectEqual(counted, memory.allocated());
    }
    allocator.free(block);
    try expectEqual(0, memory.allocated());
}

test "a growth the count allows and the heap has no place for is not waited on" {
    const heap: *foundation.pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const unit = foundation.pressure.heap_pool_unit;
    var memory: Allocator = try .init(heap.allocator(), .{ .soft = 8 * unit, .hard = 9 * unit, .limit = 12 * unit });
    const allocator = memory.allocator();
    const block = try allocator.alloc(u8, 1024);
    // The block behind it is in use, so the first cannot grow where it is.
    const behind = try allocator.alloc(u8, 1024);
    defer allocator.free(behind);
    defer allocator.free(block);
    const counted = memory.allocated();
    try std.testing.expect(!allocator.resize(block, 4096));
    try expectEqual(counted, memory.allocated());
    // Its owner asks for the whole block next, and that is the allocation a
    // refusal would wait for.
    try std.testing.expect(!memory.refusesNew());
    const moved = try allocator.alloc(u8, 4096);
    allocator.free(moved);
}

test "a block that grows to the size refused ends the refusal" {
    var buffer: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var memory: Allocator = try .init(fixed.allocator(), .{ .soft = 40 * 1024, .hard = 48 * 1024, .limit = 64 * 1024 });
    const allocator = memory.allocator();
    const other = try allocator.alloc(u8, 30 * 1024);
    var block = try allocator.alloc(u8, 4 * 1024);
    // The growth is refused, and so is the whole block asked for in its place.
    try expectError(error.OutOfMemory, allocator.realloc(block, 20 * 1024));
    try std.testing.expect(memory.refusesNew());
    allocator.free(other);
    try std.testing.expect(memory.refusesNew());
    block = allocator.remap(block, 20 * 1024) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!memory.refusesNew());
    allocator.free(block);
}

test "a block that grows where it stands to the size refused ends the refusal" {
    var buffer: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var memory: Allocator = try .init(fixed.allocator(), .{ .soft = 40 * 1024, .hard = 48 * 1024, .limit = 64 * 1024 });
    const allocator = memory.allocator();
    const other = try allocator.alloc(u8, 30 * 1024);
    const block = try allocator.alloc(u8, 4 * 1024);
    try std.testing.expect(!allocator.resize(block, 20 * 1024));
    try std.testing.expect(memory.refusesNew());
    allocator.free(other);
    try std.testing.expect(allocator.resize(block, 20 * 1024));
    try std.testing.expect(!memory.refusesNew());
    allocator.free(block.ptr[0 .. 20 * 1024]);
}

test "work that frees remembers no allocation the limit refuses" {
    var buffer: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var memory: Allocator = try .init(fixed.allocator(), .{ .soft = 8 * 1024, .hard = 16 * 1024, .limit = 24 * 1024 });
    const allocator = memory.allocator();
    const freeing = memory.beginFreeing();
    try expectError(error.OutOfMemory, allocator.alloc(u8, 32 * 1024));
    freeing.end();
    try std.testing.expect(!memory.refusesNew());
}

test "the soft limit is measured against the pools a heap has in use, and no limit goes under them" {
    const heap: *foundation.pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const unit = foundation.pressure.heap_pool_unit;
    var memory: Allocator = try .init(heap.allocator(), .{ .soft = 4 * unit, .hard = 8 * unit, .limit = 12 * unit });
    const allocator = memory.allocator();
    var pins: [4][]u8 = undefined;
    for (&pins) |*pin| pin.* = try allocator.alloc(u8, 40 * 1024);
    try std.testing.expect(memory.allocated() < 3 * unit);
    try expectEqual(4 * unit, memory.inUse());
    try std.testing.expect(memory.refusesNew());
    try expectError(error.MarksBelowUse, memory.setLimits(.{ .soft = unit, .hard = 2 * unit, .limit = 4 * unit - 1 }));
    try memory.setLimits(.{ .soft = unit, .hard = 2 * unit, .limit = 4 * unit });
    for (pins) |pin| allocator.free(pin);
    try expectEqual(0, memory.inUse());
    try std.testing.expect(!memory.refusesNew());
}

test "a small refusal does not take the place of a larger one that waits" {
    var memory: Allocator = try .init(std.testing.allocator, .{ .soft = 60, .hard = 80, .limit = 100 });
    const allocator = memory.allocator();
    const kept = try allocator.alloc(u8, 30);
    defer allocator.free(kept);
    try expectError(error.OutOfMemory, allocator.alloc(u8, 60));
    const filler = try allocator.alloc(u8, 20);
    try expectError(error.OutOfMemory, allocator.alloc(u8, 31));
    allocator.free(filler);
    // An allocation as large as the small refusal is made, and the large
    // one still waits.
    allocator.free(try allocator.alloc(u8, 31));
    try std.testing.expect(memory.refusesNew());
    allocator.free(kept[0..0]);
    try std.testing.expect(memory.refusesNew());
}
