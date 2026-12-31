//! Rows a handle names by index and generation, and the stale handle that
//! must not find a later row.

const std = @import("std");
const glowcap = @import("glowcap");
const handle_table = glowcap.foundation.handle_table;

const Handle = enum(u64) { _ };

test "an owner mints handles that find their rows and a freed handle finds nothing" {
    const allocator = std.testing.allocator;
    var table: handle_table.Owner(Handle, u32) = .empty;
    defer table.deinit(allocator);
    const a = try table.mint(allocator, 10);
    const b = try table.mint(allocator, 20);
    try std.testing.expect(a != b);
    try std.testing.expectEqual(@as(?u32, 10), table.get(a));
    try std.testing.expectEqual(@as(?u32, 20), table.get(b));
    try std.testing.expectEqual(@as(usize, 2), table.count());
    table.getPtr(a).?.* = 11;
    try std.testing.expectEqual(@as(?u32, 11), table.get(a));
    try std.testing.expectEqual(@as(?u32, 11), table.fetchRemove(a));
    try std.testing.expect(!table.contains(a));
    try std.testing.expect(table.get(a) == null);
    try std.testing.expect(!table.remove(a));
    try std.testing.expectEqual(@as(usize, 1), table.count());
}

test "a handle no owner minted names no row" {
    const allocator = std.testing.allocator;
    var table: handle_table.Owner(Handle, u32) = .empty;
    defer table.deinit(allocator);
    _ = try table.mint(allocator, 1);
    // The zero handle carries generation zero, which no minted row has, and a
    // far index has no row at all.
    try std.testing.expect(table.get(@fromBackingInt(0)) == null);
    try std.testing.expect(table.get(@fromBackingInt(999)) == null);
    try std.testing.expect(table.get(@fromBackingInt(@as(u64, 7) << 32)) == null);
}

test "the free chain hands back the most recently freed row first" {
    const allocator = std.testing.allocator;
    var table: handle_table.Owner(Handle, u32) = .empty;
    defer table.deinit(allocator);
    const a = try table.mint(allocator, 1);
    const b = try table.mint(allocator, 2);
    const c = try table.mint(allocator, 3);
    try std.testing.expect(table.remove(a));
    try std.testing.expect(table.remove(c));
    const d = try table.mint(allocator, 4);
    try std.testing.expectEqual(handle_table.index(c), handle_table.index(d));
    const e = try table.mint(allocator, 5);
    try std.testing.expectEqual(handle_table.index(a), handle_table.index(e));
    var seen: [3]u32 = undefined;
    var n: usize = 0;
    var it = table.valueIterator();
    while (it.next()) |value| : (n += 1) seen[n] = value.*;
    try std.testing.expectEqualSlices(u32, &.{ 5, 2, 4 }, &seen);
    try std.testing.expectEqual(@as(?u32, 2), table.get(b));
}

test "a handle walk yields each live row's current handle and skips a row freed during it" {
    const allocator = std.testing.allocator;
    var table: handle_table.Owner(Handle, u32) = .empty;
    defer table.deinit(allocator);
    const a = try table.mint(allocator, 1);
    try std.testing.expect(table.remove(a));
    const b = try table.mint(allocator, 2);
    const c = try table.mint(allocator, 3);
    const d = try table.mint(allocator, 4);
    var it = table.handleIterator();
    try std.testing.expectEqual(b, it.next().?);
    try std.testing.expect(table.remove(c));
    try std.testing.expectEqual(d, it.next().?);
    try std.testing.expect(it.next() == null);
}

test "a mirror places its own row under another table's handle" {
    const allocator = std.testing.allocator;
    var owner: handle_table.Owner(Handle, u32) = .empty;
    defer owner.deinit(allocator);
    var mirror: handle_table.Mirror(Handle, []const u8) = .empty;
    defer mirror.deinit(allocator);
    const a = try owner.mint(allocator, 1);
    const b = try owner.mint(allocator, 2);
    try mirror.reserve(allocator, b);
    try std.testing.expect(mirror.get(a) == null);
    mirror.placeReserved(b, "b");
    try std.testing.expectEqualStrings("b", mirror.get(b).?);
    try std.testing.expectEqual(@as(usize, 1), mirror.count());
    // The owner frees and reuses the row: the mirror's row for the old
    // handle is gone and the new handle finds nothing until placed.
    try std.testing.expect(owner.remove(b));
    try std.testing.expectEqualStrings("b", mirror.fetchRemove(b).?);
    const c = try owner.mint(allocator, 3);
    try std.testing.expect(mirror.get(c) == null);
    try std.testing.expect(mirror.get(b) == null);
    try mirror.reserve(allocator, c);
    mirror.placeReserved(c, "c");
    try std.testing.expect(mirror.get(b) == null);
    try std.testing.expectEqualStrings("c", mirror.get(c).?);
    mirror.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), mirror.count());
    try std.testing.expect(mirror.get(c) == null);
}

test "a mirror reserves without allocating for a row it has seen" {
    var refusing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const allocator = refusing.allocator();
    var mirror: handle_table.Mirror(Handle, u8) = .empty;
    defer mirror.deinit(std.testing.allocator);
    const h: Handle = @fromBackingInt((@as(u64, 1) << 32) | 2);
    try mirror.reserve(allocator, h);
    try std.testing.expectEqual(@as(usize, 3), mirror.rowCount());
    mirror.placeReserved(h, 9);
    try std.testing.expect(mirror.remove(h));
    try mirror.reserve(allocator, h);
    mirror.placeReserved(h, 8);
    try std.testing.expectEqual(@as(?u8, 8), mirror.get(h));
}

test "freed handles stay stale through reuse and retirement" {
    const allocator = std.testing.allocator;
    var table: handle_table.Owner(Handle, u32) = .empty;
    defer table.deinit(allocator);
    const first = try table.mint(allocator, 1);
    const row = handle_table.index(first);
    try std.testing.expect(table.remove(first));

    var stale: [4]Handle = .{ first, undefined, undefined, undefined };
    const last = std.math.maxInt(u32);
    for ([_]u32{ 2, last - 1, last }, 1..) |generation, count| {
        // Skip to the last two generations after exercising normal reuse.
        if (generation == last - 1) table.rows.items[row].generation = generation;
        const current = try table.mint(allocator, generation);
        try std.testing.expectEqual(row, handle_table.index(current));
        try std.testing.expectEqual(generation, handle_table.generation(current));
        try std.testing.expectEqual(@as(?u32, generation), table.get(current));
        try std.testing.expectEqual(@as(usize, 1), table.rowCount());
        for (stale[0..count]) |old| try std.testing.expect(table.get(old) == null);
        try std.testing.expect(table.remove(current));
        stale[count] = current;
    }

    const next = try table.mint(allocator, 3);
    try std.testing.expect(handle_table.index(next) != row);
    for (stale) |old| try std.testing.expect(table.get(old) == null);
    try std.testing.expectEqual(@as(?u32, 3), table.get(next));
    try std.testing.expectEqual(@as(usize, 1), table.count());
    try std.testing.expectEqual(@as(usize, 2), table.rowCount());
}

test "a rotating marked walk matches a full walk filtered by live membership at every turn" {
    const allocator = std.testing.allocator;
    var table: handle_table.Mirror(Handle, usize) = .empty;
    defer table.deinit(allocator);
    var pair: handle_table.MarkPair = .{};
    defer pair.deinit(allocator);
    const width = @bitSizeOf(usize);
    const n = 3 * width + 3;
    for (0..n) |i| {
        const handle: Handle = @fromBackingInt((@as(u64, 1) << 32) | i);
        try table.reserveWithMarks(allocator, handle, &pair);
        var first = pair.view(.first);
        var second = pair.view(.second);
        try std.testing.expect(!first.isSet(i) and !second.isSet(i));
        if (i % 2 == 0) first.set(i) else second.set(i);
        for (0..i + 1) |row| {
            try std.testing.expectEqual(row % 2 == 0, first.isSet(row));
            try std.testing.expectEqual(row % 2 != 0, second.isSet(row));
        }
        if (i != 1) table.placeReserved(handle, i);
    }
    var marks = pair.view(.first);
    // Include an empty word, a hole, a partial last word and unused capacity.
    for (0..n + 1) |turn| {
        marks.setAll();
        marks.setRangeValue(.{ .start = width, .end = 2 * width }, false);
        var ranges = table.valueRanges(turn);
        var offset: usize = 0;
        for (&ranges) |*range| {
            var subset = range.marked(marks);
            while (subset.next()) |row| {
                while (offset < n and !marked((turn + offset) % n)) offset += 1;
                try std.testing.expect(offset < n);
                try std.testing.expectEqual((turn + offset) % n, row.*);
                marks.unset(row.*);
                offset += 1;
            }
        }
        while (offset < n) : (offset += 1) try std.testing.expect(!marked((turn + offset) % n));
    }
}

fn marked(i: usize) bool {
    return i != 1 and (i < @bitSizeOf(usize) or i >= 2 * @bitSizeOf(usize));
}

test "failed mark reservation leaves no row visible and the same handle can retry" {
    const allocator = std.testing.allocator;
    for (0..2) |fail_index| {
        var refusing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        var table: handle_table.Mirror(Handle, u8) = .empty;
        defer table.deinit(allocator);
        var marks: handle_table.MarkPair = .{};
        defer marks.deinit(allocator);
        const handle: Handle = @fromBackingInt(@as(u64, 1) << 32);
        try std.testing.expectError(error.OutOfMemory, table.reserveWithMarks(refusing.allocator(), handle, &marks));
        try std.testing.expectEqual(0, table.rowCount());
        try table.reserveWithMarks(allocator, handle, &marks);
        table.placeReserved(handle, 7);
        var sets = [_]std.bit_set.Dynamic{ marks.view(.first), marks.view(.second) };
        for (&sets) |*bits| {
            try std.testing.expect(!bits.isSet(0));
            bits.set(0);
            var rows = table.valueIterator();
            var subset = rows.marked(bits.*);
            try std.testing.expectEqual(7, subset.next().?.*);
        }
    }
}

test "pending work follows live generations in FIFO order through reuse and compaction" {
    const Owner = handle_table.Owner(Handle, usize);
    const Mirror = handle_table.Mirror(Handle, usize);
    const allocator = std.testing.allocator;
    var owner: Owner = .empty;
    defer owner.deinit(allocator);
    var mirror: Mirror = .empty;
    defer mirror.deinit(allocator);
    var visits: Owner.Pending = .{};
    defer visits.deinit(allocator);
    var releases: Mirror.Pending = .{};
    defer releases.deinit(allocator);

    var ids: [6]Handle = undefined;
    try visits.ensureTotalCapacity(allocator, ids.len);
    try releases.ensureTotalCapacity(allocator, ids.len);
    for (&ids, 0..) |*id, i| {
        id.* = try owner.mint(allocator, i);
        try mirror.reserve(allocator, id.*);
        mirror.placeReserved(id.*, i);
    }

    // Compare lazy retirement with a list that deletes immediately.
    // Cross every set of replaced registrations with every set of retries.
    const subsets = 1 << ids.len;
    for (0..subsets) |removed| {
        for (0..subsets) |retry| {
            var storage: [ids.len]usize = undefined;
            var expected: std.ArrayList(usize) = .initBuffer(&storage);
            for (ids, 0..) |id, i| {
                visits.push(&owner, id);
                releases.push(&mirror, id);
                expected.appendAssumeCapacity(i);
            }
            for (&ids, 0..) |*id, i| {
                if ((removed >> @intCast(i)) & 1 == 0) continue;
                try std.testing.expect(mirror.remove(id.*) and owner.remove(id.*));
                visits.retire();
                releases.retire();
                _ = expected.orderedRemove(std.mem.findScalar(usize, expected.items, i).?);
                id.* = try owner.mint(allocator, i);
                mirror.placeReserved(id.*, i);
                visits.push(&owner, id.*);
                releases.push(&mirror, id.*);
                expected.appendAssumeCapacity(i);
            }

            for ([_]bool{ true, false }) |first_pass| {
                try std.testing.expectEqual(expected.items.len, visits.count());
                try std.testing.expectEqual(expected.items.len, releases.count());
                for (0..expected.items.len) |_| {
                    const i = expected.orderedRemove(0);
                    const visit = visits.take(&owner).?;
                    const release = releases.take(&mirror).?;
                    try std.testing.expectEqual(ids[i], visit.handle);
                    try std.testing.expectEqual(ids[i], release.handle);
                    try std.testing.expectEqual(i, visit.value.*);
                    try std.testing.expectEqual(i, release.value.*);
                    if (first_pass and (retry >> @intCast(i)) & 1 != 0) {
                        visits.push(&owner, visit.handle);
                        releases.push(&mirror, release.handle);
                        expected.appendAssumeCapacity(i);
                    }
                }
            }
            try std.testing.expect(visits.count() == 0 and releases.count() == 0);
        }
    }
}
