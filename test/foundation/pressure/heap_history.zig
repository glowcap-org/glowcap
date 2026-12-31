//! The heap owns placement. The pressure allocator owns the count and
//! unmet request. Track both across changes in size, alignment and purpose.
const std = @import("std");
const pressure = @import("glowcap").foundation.pressure;
const Heap = pressure.Heap;
const unit = pressure.heap_pool_unit;
const limits: pressure.Allocator.Limits = .{ .soft = unit, .hard = 3 * unit, .limit = 4 * unit };
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const Block = struct {
    data: []u8,
    alignment: std.mem.Alignment,

    fn stamp(self: Block, tag: u8) void {
        self.data[0] = tag;
        self.data[self.data.len - 1] = tag;
    }

    fn disjoint(self: Block, other: Block) bool {
        const a = @intFromPtr(self.data.ptr);
        const b = @intFromPtr(other.data.ptr);
        return a + self.data.len <= b or b + other.data.len <= a;
    }

    fn cost(self: Block, child: std.mem.Allocator) usize {
        return Heap.costOf(child, self.data.len, self.alignment);
    }
};

fn length(n: u8) usize {
    const scaled: usize = n;
    return 1 + switch (n) {
        0...63 => scaled,
        64...127 => (scaled - 63) * 64,
        else => (scaled - 127) * 2048,
    };
}

fn pair(child: std.mem.Allocator, first: usize, second: usize) !void {
    const before = Heap.holding(child);
    const fits = Heap.placesBoth(child, first, second);
    try equal(before, Heap.holding(child));
    if (fits) {
        const a = try child.alloc(u8, first);
        defer child.free(a);
        const b = try child.alloc(u8, second);
        defer child.free(b);
        try expect(a.ptr != b.ptr);
    }
}

pub fn run(_: void, smith: *std.testing.Smith) anyerror!void {
    var storage: [96]u8 = undefined;
    const input = storage[0..smith.slice(&storage)];
    const heap: *Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const child = heap.allocator();
    var limit = try pressure.Allocator.init(child, limits);
    const allocator = limit.allocator();
    var blocks: [8]?Block = @splat(null);
    var unmet: usize = 0;
    var rows = std.mem.window(u8, input, 2, 2);
    while (rows.next()) |row| {
        if (row.len < 2) break;
        const index = row[0] & 7;
        const slot = &blocks[index];
        const tag = index + 1;
        const op = (row[0] >> 3) & 7;
        const len = length(row[1]);
        const freeing = row[0] & 64 != 0;
        const ceiling = if (freeing) limits.limit else limits.hard;
        const scope = if (freeing) limit.beginFreeing() else pressure.Allocator.Freeing.none;
        defer scope.end();
        switch (op) {
            0...3 => if (slot.*) |old| {
                const cost = Heap.costOf(child, len, old.alignment);
                const growth = cost -| old.cost(child);
                const fits = limit.allocated() + growth <= ceiling;
                if (op == 1) {
                    allocator.rawFree(old.data, old.alignment, @returnAddress());
                    slot.* = null;
                } else {
                    const moved = if (op == 3)
                        allocator.rawRemap(old.data, old.alignment, len, @returnAddress())
                    else if (allocator.rawResize(old.data, old.alignment, len, @returnAddress())) old.data.ptr else null;
                    if (moved) |ptr| {
                        try expect(growth == 0 or fits);
                        try equal(tag, ptr[0]);
                        if (len >= old.data.len) try equal(tag, ptr[old.data.len - 1]);
                        slot.* = .{ .data = ptr[0..len], .alignment = old.alignment };
                        slot.*.?.stamp(tag);
                        if (growth != 0 and cost >= unmet) unmet = 0;
                    } else if (growth != 0 and !fits and !freeing) unmet = @max(unmet, growth);
                }
            } else {
                const alignment: std.mem.Alignment = if (row[0] & 128 == 0) .@"1" else @fromBackingInt(@intCast(row[1] % 13));
                const cost = Heap.costOf(child, len, alignment);
                try expect(cost >= len and cost <= Heap.costOf(child, len + 1, alignment));
                const fits = limit.allocated() + cost <= ceiling;
                const expected = if (alignment == .@"1") fits and limit.places(len) else null;
                const ptr = allocator.rawAlloc(len, alignment, @returnAddress());
                if (expected) |yes| try equal(yes, ptr != null);
                if (ptr) |memory| {
                    try expect(fits and alignment.check(@intFromPtr(memory)));
                    slot.* = .{ .data = memory[0..len], .alignment = alignment };
                    slot.*.?.stamp(tag);
                    if (cost >= unmet) unmet = 0;
                } else if (!freeing) unmet = @max(unmet, cost);
            },
            4 => try pair(child, len, length(row[0])),
            5 => {
                limit.forgetUnmet();
                unmet = 0;
            },
            6 => limit.settle(),
            7 => {
                heap.trim();
                try equal(0, heap.empty_bytes);
            },
            else => unreachable,
        }
        var charged: usize = 0;
        // Only the touched interval could have moved. Check it against
        // every other live interval and read both ends of each block.
        for (blocks, 0..) |entry, i| if (entry) |block| {
            if (i != index) if (slot.*) |current| try expect(current.disjoint(block));
            try equal(i + 1, block.data[0]);
            try equal(i + 1, block.data[block.data.len - 1]);
            charged += block.cost(child);
        };
        try equal(charged, limit.allocated());
        try equal(unmet, limit.unmet);
        const used = heap.held - heap.empty_bytes;
        try equal(used, Heap.holding(child).?);
        try expect(used <= heap.peak and heap.peak <= limits.limit);
        if (op == 6 or op == 7) try equal(used, heap.peak);
        try equal(used >= limits.soft or unmet != 0, limit.refusesNew());
        try expect(heap.held <= limits.limit and charged <= used);
        try expect(heap.intact());
    }
    for (blocks) |entry| if (entry) |block| allocator.rawFree(block.data, block.alignment, @returnAddress());
    try equal(0, limit.allocated());
    heap.trim();
    try equal(0, heap.held);
}
