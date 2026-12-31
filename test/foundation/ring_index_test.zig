const std = @import("std");
const ringIndex = @import("glowcap").foundation.ringIndex;

test "ring index agrees with wide addition for every head and distance through a full lap" {
    for (1..65) |capacity| {
        for (0..capacity) |head| {
            for (0..capacity + 1) |distance| try check(head, distance, capacity);
        }
    }
    const max = std.math.maxInt(usize);
    for ([_]usize{ max / 2 + 1, max - 1, max }) |capacity| {
        for ([_]usize{ 0, 1, capacity / 2, capacity - 1 }) |head| {
            for ([_]usize{ 0, 1, capacity - head - 1, capacity - head, capacity }) |distance|
                try check(head, distance, capacity);
        }
    }
}

fn check(head: usize, distance: usize, capacity: usize) !void {
    const expected: usize = @intCast((@as(u128, head) + distance) % capacity);
    try std.testing.expectEqual(expected, ringIndex(head, distance, capacity));
}
