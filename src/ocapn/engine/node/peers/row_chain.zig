//! A chain of one peer's rows in one Node table.
//!
//! A Node table keyed by its rows' own identity must still find, when a
//! session closes, every row that names that session. Each such row embeds
//! `Links` to its neighbours on its peer's chain, and the peer's membership
//! slot holds the chain's head (`membership.Chains`). A close drains the chain
//! and reads no other row.
//!
//! Links are the neighbours' keys, never pointers, because a map moves its
//! rows when it grows. Linking, unlinking, and draining allocate nothing, so
//! no insert gains a failure and cleanup stays allocation-free.

const std = @import("std");
const builtin = @import("builtin");

const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

/// The keys of a row's neighbours on its peer's chain.
pub fn Links(comptime Key: type) type {
    return struct {
        prev: ?Key = null,
        next: ?Key = null,
    };
}

/// The chain operations over `Map`, whose rows hold their `Links` in the
/// field named `field`.
pub fn RowChain(comptime Map: type, comptime field: []const u8) type {
    return struct {
        pub const Key = @FieldType(Map.KV, "key");
        pub const Row = @FieldType(Map.KV, "value");

        /// Make `key` the head of the chain `head` names and return the links
        /// its row publishes with. The caller puts the row in the same step,
        /// into capacity it reserved. Costs one lookup, of the old head.
        pub fn link(map: *Map, head: *?Key, key: Key) Links(Key) {
            const next = head.*;
            if (next) |old| linksOf(map, old).prev = key;
            head.* = key;
            return .{ .next = next };
        }

        /// Close the gap a row just removed from `map` leaves, given that
        /// row's links. Costs at most two lookups, of its neighbours.
        pub fn unlink(map: *Map, head: *?Key, links: Links(Key)) void {
            if (links.prev) |prev| linksOf(map, prev).next = links.next else head.* = links.next;
            if (links.next) |next| linksOf(map, next).prev = links.prev;
        }

        /// Remove the chain's head row from `map` and return it, or null once
        /// the chain is empty.
        pub fn pop(map: *Map, head: *?Key) ?Map.KV {
            const key = head.* orelse return null;
            // Every key on a chain names a row of `map`.
            const removed = map.fetchRemove(key) orelse unreachable;
            unlink(map, head, @field(removed.value, field));
            return removed;
        }

        /// Debug builds walk the whole table after a drain and check that no
        /// row still names `peer` in the relation `names` tests. Other builds
        /// skip the walk.
        pub fn assertDrained(
            map: *const Map,
            peer: PeerHandle,
            comptime names: fn (Key, *const Row, PeerHandle) bool,
        ) void {
            if (comptime builtin.optimize != .debug) return;
            var it = map.iterator();
            while (it.next()) |entry| std.debug.assert(!names(entry.key_ptr.*, entry.value_ptr, peer));
        }

        fn linksOf(map: *Map, key: Key) *Links(Key) {
            // Every key on a chain names a row of `map`.
            return &@field(map.getPtr(key) orelse unreachable, field);
        }
    };
}
