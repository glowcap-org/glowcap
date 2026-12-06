//! Chain checks for the Node tables a session close drains: each session's
//! chain must hold exactly the rows of its table that name it, each linked
//! back to the row before it.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;

/// Walk the chain from `head` through `map` and require it to equal the rows
/// `names` picks out for `peer`, with every `prev` link naming the row
/// before. Returns the chain's length.
pub fn expectChainIsFilter(
    map: anytype,
    head: anytype,
    peer: engine.PeerHandle,
    comptime names: anytype,
) !usize {
    var length: usize = 0;
    var prev: @TypeOf(head) = null;
    var cursor = head;
    while (cursor) |key| : (length += 1) {
        const row = map.getPtr(key) orelse return error.ChainNamesMissingRow;
        try std.testing.expect(names(key, row, peer));
        try std.testing.expect(std.meta.eql(prev, row.chain.prev));
        prev = key;
        cursor = row.chain.next;
    }
    var named: usize = 0;
    var it = map.iterator();
    while (it.next()) |entry| {
        if (names(entry.key_ptr.*, entry.value_ptr, peer)) named += 1;
    }
    try std.testing.expectEqual(named, length);
    return length;
}
