//! Receipt numbering and slot retention through the endpoint's retry window.
const std = @import("std");
const loam = @import("glowcap").loam;
const Window = loam.access.records.RetryWindow;

fn receipt(sequence: u64) loam.core.ObjectId {
    return .{ .store = @fromBackingInt(3), .incarnation = 1, .sequence = 100 + sequence * 3 };
}

test "loam receipt window keeps exact outcomes and never reopens expired sequences" {
    var window: Window = .{};
    try std.testing.expectError(error.OperationOutOfOrder, window.lookup(0));
    for (1..3 * Window.capacity + 1) |sequence| {
        try std.testing.expect((try window.lookup(sequence)) == null);
        // A full window hands back the receipt it pushed out, the oldest.
        const pushed_out = try window.append(receipt(sequence));
        try std.testing.expectEqual(sequence > Window.capacity, pushed_out != null);
        if (pushed_out) |oldest| try std.testing.expect(oldest.eql(receipt(sequence - Window.capacity)));
        try std.testing.expectEqual(@as(u64, sequence + 1), window.next);
        const kept = @min(sequence, Window.capacity);
        try std.testing.expectEqual(kept, @as(usize, window.count));
        // The retry laws cover every shift. Check the real layout at fill,
        // first eviction, and after a full rotation of the retained window.
        if (sequence == 1 or sequence == Window.capacity or
            sequence == Window.capacity + 1 or sequence == 3 * Window.capacity)
        {
            const first = sequence + 1 - kept;
            if (first > 1) {
                try std.testing.expectError(error.ReceiptExpired, window.lookup(1));
                try std.testing.expectError(error.ReceiptExpired, window.lookup(first - 1));
            }
            for (first..sequence + 1) |prior| {
                try std.testing.expectEqualDeep(receipt(prior), (try window.lookup(prior)).?);
            }
            try std.testing.expectError(error.OperationOutOfOrder, window.lookup(window.next + 1));
        }
    }

    var exhausted: Window = .{ .next = std.math.maxInt(i64) };
    try std.testing.expectError(error.SequenceExhausted, exhausted.lookup(exhausted.next));
    try std.testing.expectError(error.SequenceExhausted, exhausted.append(receipt(1)));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(i64)), exhausted.next);
    try std.testing.expectEqual(@as(u8, 0), exhausted.count);
    try std.testing.expectError(error.ReceiptExpired, exhausted.lookup(1));
    try std.testing.expectError(error.InvalidRecord, (Window{ .next = 1, .count = 1 }).lookup(1));
}
