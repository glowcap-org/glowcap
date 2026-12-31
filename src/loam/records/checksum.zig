//! CRC-32/ISO-HDLC for Loam records and metadata. Record payloads may
//! contain capability secrets. Only the length determines which addresses
//! we read. The polynomial determines the shifts at compile time.
const std = @import("std");

const Words = @Vector(4, u32);
const polynomial = 0xedb88320; // Reflected IEEE polynomial, low bit implicit.

pub fn checksum(bytes: []const u8) u32 {
    var crc: u32 = 0xffffffff;
    var rest = bytes;
    if (rest.len >= 32) {
        var low: Words = .{ crc, 0, 0, 0 };
        var high: Words = @splat(0);
        // Fold each block into its successor. Each word's product spans
        // two words. The high half of lane 3 crosses the block boundary.
        while (rest.len >= 32) : (rest = rest[16..]) {
            const input = load(rest[0..16]) ^ low;
            const previous = high;
            low = if (factors.fold & 1 != 0) input else @splat(0);
            high = @splat(0);
            inline for (1..32) |bit| {
                if (factors.fold & (1 << bit) != 0) {
                    low ^= input << @splat(bit);
                    high ^= input >> @splat(32 - bit);
                }
            }
            low ^= @shuffle(u32, previous, high, @Vector(4, i32){ 3, -1, -2, -3 });
        }
        const last = load(rest[0..16]) ^ low;
        crc = 0;
        inline for (0..4) |lane| crc = advance(crc ^ last[lane]);
        // The carry beyond the last block is already at the next word.
        crc ^= high[3];
        rest = rest[16..];
    }
    while (rest.len >= 4) : (rest = rest[4..]) {
        crc = advance(crc ^ std.mem.readInt(u32, rest[0..4], .little));
    }
    for (rest) |byte| {
        crc ^= byte;
        inline for (0..8) |_| crc = step(crc);
    }
    return ~crc;
}

fn load(bytes: *const [16]u8) Words {
    var words: Words = undefined;
    inline for (0..4) |i| words[i] = std.mem.readInt(u32, bytes[4 * i ..][0..4], .little);
    return words;
}

fn step(crc: u32) u32 {
    return (crc >> 1) ^ ((0 -% (crc & 1)) & polynomial);
}

// Run one bit through a block at compile time. The first word of
// feedback bits gives the inverse of the polynomial modulo x^32.
const factors = blk: {
    var crc: u32 = 1;
    var inverse: u32 = 0;
    for (0..128) |i| {
        if (i < 32) inverse |= (crc & 1) << i;
        crc = step(crc);
    }
    break :blk .{ .inverse = inverse, .fold = crc };
};

// Advance the reflected register by one word. The inverse modulo x^32
// gives the quotient that cancels all 32 low bits. The high half of
// its carryless product with the polynomial is the new register.
fn advance(word: u32) u32 {
    var quotient = word;
    inline for (1..32) |bit| {
        if (factors.inverse & (1 << bit) != 0) quotient ^= word << bit;
    }
    var remainder = quotient;
    inline for (1..32) |bit| {
        if (polynomial & (1 << (bit - 1)) != 0) remainder ^= quotient >> (32 - bit);
    }
    return remainder;
}
