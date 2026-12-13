//! Dictionary keys keep whole-entry wire order without buffering value bytes.

const std = @import("std");
const glowcap = @import("glowcap");
const model = glowcap.ocapn.model;
const syrup = glowcap.ocapn.codec.syrup;
const a = std.testing.allocator;

test "dictionary ordering matches sorted entry encodings across prefix widths and backings" {
    const long_key: [101]u8 = @splat('x');
    // "b" precedes "aa" on the wire, and 10-byte keys precede
    // 9-byte keys. Compare the whole encoding, including decimal widths.
    const keys = [_][]const u8{ "", "a", "b", "aa", "\xc3\xa9", "\"", long_key[0..9], long_key[0..10], long_key[0..11], long_key[0..99], long_key[0..100], long_key[0..101] };
    var entries: [keys.len]model.StructEntry = undefined;
    for (&entries, keys, 0..) |*entry, key, i| entry.* = .{ .key = key, .value = .{ .integer = @intCast(i) } };
    for (0..keys.len + 1) |count| {
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(a);
        try expected.appendSlice(a, "<10'op:deliver<11'desc:export7+>[{");
        var encoded: [keys.len][]u8 = undefined;
        var built: usize = 0;
        defer for (encoded[0..built]) |bytes| a.free(bytes);
        for (keys[0..count], 0..) |key, i| {
            encoded[i] = try a.print("{d}\"{s}{d}+", .{ key.len, key, i });
            built += 1;
        }
        std.mem.sort([]u8, encoded[0..count], {}, struct {
            fn less(_: void, x: []u8, y: []u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        const start = expected.items.len;
        for (encoded[0..count]) |bytes| try expected.appendSlice(a, bytes);
        try expected.appendSlice(a, "}]ff>");
        const args = [_]model.Argument{.{ .@"struct" = entries[0..count] }};
        var frame = try syrup.encodeMessage(a, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(7) },
            .args = &args,
        } });
        defer frame.deinit();
        try std.testing.expectEqualSlices(u8, expected.items, frame.bytes());
        // No slab: dictionary entries are projected from wire checkpoints.
        var decoded = try syrup.decodeBody(frame.view());
        const dictionary = try decoded.deliver.args.at(0);
        try std.testing.expectEqual(count, try dictionary.@"struct".len());
        decoded.deliver.target = .{ .far = model.FarRef.object(7) };
        var forwarded = try syrup.encodeBody(a, &decoded);
        defer forwarded.deinit();
        try std.testing.expectEqualSlices(u8, expected.items, forwarded.bytes());

        // notation_laws/order.bend proves adjacent checks suffice. Break
        // every boundary in turn, keeping keys paired with their values.
        if (count < 2) continue;
        var offset = start;
        for (1..count) |i| {
            const left = encoded[i - 1];
            const right = encoded[i];
            const pair = expected.items[offset..][0 .. left.len + right.len];
            @memcpy(pair[0..right.len], right);
            @memcpy(pair[right.len..], left);
            try std.testing.expectError(syrup.Error.MalformedFrame, syrup.decodeBody(.{ .bytes = expected.items, .shape = .byte }));
            @memcpy(pair[0..left.len], left);
            @memcpy(pair[left.len..], right);
            offset += left.len;
        }
    }
}
