//! The memory limit: an allocator that counts every byte through a pressure
//! limiter. The count equals what is allocated after every call, a refused or
//! failed allocation counts nothing, and no allocation passes the hard limit.

const std = @import("std");
const foundation = @import("glowcap").foundation;
const MemoryLimit = foundation.memory_limit.MemoryLimit;
const Marks = foundation.pressure.Marks;
const Answer = foundation.pressure.Answer;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

fn marks(resume_at: u64, soft: u64, hard: u64) !Marks {
    return .init(resume_at, soft, hard, hard, hard);
}

test "an allocation is counted and a free gives it back" {
    var limit = MemoryLimit.init(std.testing.allocator, try marks(40, 60, 80));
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
    try expectEqual(0, limit.limiter.kept);
}

test "a reservation is drawn down before growth is asked for" {
    var limit = MemoryLimit.init(std.testing.allocator, try marks(40, 60, 80));
    const allocator = limit.allocator();
    try expectEqual(Answer.yes, limit.reserve(20));
    try expectEqual(20, limit.limiter.kept);
    try expectEqual(0, limit.allocated());

    // Twelve of the twenty are drawn, so nothing more is counted.
    const first = try allocator.alloc(u8, 12);
    try expectEqual(20, limit.limiter.kept);
    try expectEqual(12, limit.allocated());
    // The next allocation takes the last eight and grows by seven.
    const second = try allocator.alloc(u8, 15);
    try expectEqual(27, limit.limiter.kept);
    try expectEqual(27, limit.allocated());
    allocator.free(first);

    // Settling gives back only what no allocation drew.
    try expectEqual(Answer.yes, limit.reserve(20));
    limit.settle();
    try expectEqual(15, limit.limiter.kept);
    allocator.free(second);
    try expectEqual(0, limit.limiter.kept);
}

test "new work is refused from the soft limit and started work grows to the hard limit" {
    var limit = MemoryLimit.init(std.testing.allocator, try marks(40, 60, 80));
    const allocator = limit.allocator();
    const held = try allocator.alloc(u8, 60);
    defer allocator.free(held);
    try expectEqual(Answer{ .wait = 20 }, limit.reserve(10));
    try expectEqual(60, limit.limiter.kept);
    const grown = try allocator.alloc(u8, 20);
    defer allocator.free(grown);
    try expectError(error.OutOfMemory, allocator.alloc(u8, 1));
}

test "a child allocator that fails leaves the count unchanged" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var limit = MemoryLimit.init(failing.allocator(), try marks(40, 60, 80));
    const allocator = limit.allocator();
    try expectEqual(Answer.yes, limit.reserve(10));
    failing.fail_index = failing.alloc_index;
    try expectError(error.OutOfMemory, allocator.alloc(u8, 30));
    // The reservation the failed allocation drew is given back with it.
    try expectEqual(0, limit.limiter.kept);
    try expectEqual(0, limit.allocated());
    limit.settle();
    try expectEqual(0, limit.limiter.kept);
}

test "growing and shrinking in place are counted by their difference" {
    var buffer: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var limit = MemoryLimit.init(fixed.allocator(), try marks(40, 60, 80));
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
    try expectEqual(0, limit.limiter.kept);
}

test "the count equals what is allocated through a random run" {
    const hard = 4096;
    var limit = MemoryLimit.init(std.testing.allocator, try marks(1024, 2048, hard));
    const allocator = limit.allocator();
    var prng = std.Random.DefaultPrng.init(0x6c696d6974);
    const random = prng.random();
    var live: [32][]u8 = undefined;
    var count: usize = 0;
    var expected: u64 = 0;
    var refused: usize = 0;
    var reserved_rounds: usize = 0;
    defer for (live[0..count]) |memory| allocator.free(memory);

    for (0..20_000) |_| {
        const reserving = random.uintLessThan(u8, 8) == 0;
        if (reserving and limit.reserve(random.uintLessThan(u64, 512)) == .yes) reserved_rounds += 1;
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
        limit.settle();
        try expectEqual(expected, limit.allocated());
        try expectEqual(expected, limit.limiter.kept);
        try std.testing.expect(expected <= hard);
    }
    try std.testing.expect(refused > 100 and reserved_rounds > 100);
}
