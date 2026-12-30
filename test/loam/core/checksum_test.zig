//! Record and metadata checksums have one stored representation.
const std = @import("std");
const checksum = @import("glowcap").loam.records.checksum;

test "loam checksums agree with the standard CRC across word, fold and tail boundaries" {
    try std.testing.expectEqual(0xcbf43926, checksum("123456789"));
    var bytes: [1031]u8 = @splat(0);
    // A fixed length gives an affine map. Check its constant term and
    // every basis bit, including the carry across two adjacent folds.
    for ([_]usize{ 1, 2, 3, 4, 15, 16, 31, 32, 33, 47, 48, 64, 65, 66, 67 }) |len| {
        const body = bytes[0..len];
        try check(body);
        for (body) |*byte| {
            for (0..8) |bit| {
                byte.* = @as(u8, 1) << @intCast(bit);
                try check(body);
            }
            byte.* = 0;
        }
    }
    var random = std.Random.DefaultPrng.init(0xc32);
    random.random().bytes(&bytes);
    for (0..4) |offset| {
        for (offset..bytes.len + 1) |end| {
            const body = bytes[offset..end];
            try check(body);
        }
    }
}

fn check(body: []u8) !void {
    const expected = std.hash.Crc32.hash(body);
    // Memcheck reports any branch or address chosen by an undefined bit.
    // The result itself may depend on every byte, so reveal it before
    // comparing with the standard library.
    const memcheck = std.valgrind.memcheck;
    memcheck.makeMemUndefined(body);
    var actual = checksum(body);
    memcheck.makeMemDefined(std.mem.asBytes(&actual));
    memcheck.makeMemDefined(body);
    try std.testing.expectEqual(expected, actual);
}
