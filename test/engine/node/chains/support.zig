//! Chain checks for the Node tables a session close drains: each session's
//! chain must hold exactly the occurrences of its table that name it, each
//! linked back to the one before it.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const Node = engine.Node;
const Chains = @FieldType(Slot, "chains");
const Slot = @typeInfo(@typeInfo(@typeInfo(@TypeOf(@FieldType(Node, "peers").getPtr)).@"fn".return_type.?).optional.child).pointer.child;

/// The head of `peer`'s chain in the `Chains` field `field`.
pub fn headOf(node: *Node, peer: engine.PeerHandle, comptime field: []const u8) @FieldType(Chains, field) {
    return @field(node.peers.getPtr(peer).?.chains, field);
}

/// The head an empty chain in the `Chains` field `field` holds.
pub fn emptyHead(comptime field: []const u8) @FieldType(Chains, field) {
    const empty: Chains = .{};
    return @field(empty, field);
}

/// Walk `peer`'s chain in the `Chains` field `field` to its end. `context`'s
/// `links(key)` returns the links of the live occurrence `key` names, or null
/// for none. Every `prev` must name the key before. Returns the length.
pub fn walk(node: *Node, peer: engine.PeerHandle, comptime field: []const u8, context: anytype) !usize {
    const none = emptyHead(field);
    var length: usize = 0;
    var prev = none;
    var cursor = headOf(node, peer, field);
    while (!std.meta.eql(cursor, none)) : (length += 1) {
        const links = context.links(cursor) orelse return error.ChainNamesMissingOccurrence;
        try std.testing.expect(std.meta.eql(prev, links.prev));
        prev = cursor;
        cursor = links.next;
    }
    return length;
}

/// A link that holds its row's whole key.
pub fn wholeKey(_: engine.PeerHandle, key: anytype) @TypeOf(key) {
    return key;
}

/// Walk `peer`'s chain in the `Chains` field `field` through `map`, whose
/// rows hold their links in `chain`, and require it to equal the rows `names`
/// picks out for `peer`. `complete` rebuilds a row's key from a link and
/// `peer`. Returns the chain's length.
pub fn expectChainIsFilter(
    node: *Node,
    peer: engine.PeerHandle,
    comptime field: []const u8,
    map: anytype,
    comptime complete: anytype,
    comptime names: anytype,
) !usize {
    const Map = @TypeOf(map.*);
    const Row = @FieldType(Map.KV, "value");
    const Context = struct {
        map: @TypeOf(map),
        peer: engine.PeerHandle,

        pub fn links(self: @This(), part: @FieldType(Chains, field)) ?*const @FieldType(Row, "chain") {
            const key = complete(self.peer, part);
            const row = self.map.getPtr(key) orelse return null;
            return if (names(key, row, self.peer)) &row.chain else null;
        }
    };
    const length = try walk(node, peer, field, Context{ .map = map, .peer = peer });
    var named: usize = 0;
    var it = map.iterator();
    while (it.next()) |entry| {
        if (names(entry.key_ptr.*, entry.value_ptr, peer)) named += 1;
    }
    try std.testing.expectEqual(named, length);
    return length;
}
