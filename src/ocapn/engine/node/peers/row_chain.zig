//! A chain of one session's occurrences across a Node table.
//!
//! A Node table keyed by its rows' own identity must still find, when a
//! session closes, every occurrence that names that session. An occurrence is
//! a row, or one element of a row's slice or list. Each embeds `Links` to its
//! neighbours on its session's chain, and the session's membership slot holds
//! the chain's head (`membership.Chains`). A close drains the chain.
//!
//! Links are the neighbours' keys, never pointers, because a map moves its
//! rows when it grows. A key equal to the chain's `none` names no occurrence,
//! so links and heads carry no optional. Linking, unlinking, re-keying, and
//! draining allocate nothing, so no insert gains a failure and cleanup stays
//! allocation-free.

const std = @import("std");
const builtin = @import("builtin");

const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

/// The keys of an occurrence's neighbours on its session's chain.
pub fn Links(comptime Key: type) type {
    return struct {
        prev: Key,
        next: Key,
    };
}

/// The chain operations over keys of type `Key`, where `none` is a key no
/// occurrence ever holds. Each operation reaches occurrences through
/// `resolver`, whose `links(key)` returns the live occurrence's `*Links(Key)`.
pub fn Chain(comptime Key: type, comptime none: Key) type {
    return struct {
        /// The links an occurrence holds while it is on no chain.
        pub const unlinked: Links(Key) = .{ .prev = none, .next = none };

        pub fn isNone(key: Key) bool {
            return std.meta.eql(key, none);
        }

        /// Make `key` the head of the chain `head` names and return the links
        /// its occurrence publishes with. Costs one lookup, of the old head.
        pub fn link(resolver: anytype, head: *Key, key: Key) Links(Key) {
            const next = head.*;
            if (!isNone(next)) resolver.links(next).prev = key;
            head.* = key;
            return .{ .prev = none, .next = next };
        }

        /// Close the gap an occurrence with `links` leaves. Costs at most two
        /// lookups, of its neighbours.
        pub fn unlink(resolver: anytype, head: *Key, links: Links(Key)) void {
            point(resolver, head, links, links.next, links.prev);
        }

        /// Tell the neighbours of an occurrence with `links`, or the head,
        /// that it now lives at `key`. Costs at most two lookups.
        pub fn rekey(resolver: anytype, head: *Key, links: Links(Key), key: Key) void {
            point(resolver, head, links, key, key);
        }

        fn point(resolver: anytype, head: *Key, links: Links(Key), forward: Key, backward: Key) void {
            if (isNone(links.prev)) head.* = forward else resolver.links(links.prev).next = forward;
            if (!isNone(links.next)) resolver.links(links.next).prev = backward;
        }
    };
}

/// Hold the chained occurrence `T` at or under `budget` bytes. Each one pays
/// for its links, so growing one past its budget fails the build.
pub fn holdSize(comptime T: type, comptime budget: usize) void {
    if (@sizeOf(T) > budget) @compileError(std.fmt.comptimePrint(
        "{s} is {d} bytes, over its {d}-byte budget. Every occurrence pays for its chain links. Shrink a field or justify the bytes.",
        .{ @typeName(T), @sizeOf(T), budget },
    ));
}

/// The key of a row of `Map`.
pub fn MapKey(comptime Map: type) type {
    return @FieldType(Map.KV, "key");
}

/// A whole map key, which needs no completion by the chain's session.
pub fn wholeKey(comptime Key: type) fn (PeerHandle, Key) Key {
    return struct {
        fn complete(_: PeerHandle, key: Key) Key {
            return key;
        }
    }.complete;
}

/// The chain operations over the rows of `Map`, whose rows hold their links
/// in the field named `field`. A link holds the `Part` of a row's key that
/// varies along one session's chain, and `complete` rebuilds the row's key
/// from that part and the session whose chain it is.
pub fn RowChain(
    comptime Map: type,
    comptime field: []const u8,
    comptime Part: type,
    comptime none: Part,
    comptime complete: fn (PeerHandle, Part) MapKey(Map),
) type {
    return struct {
        pub const Key = MapKey(Map);
        pub const Row = @FieldType(Map.KV, "value");
        const Core = Chain(Part, none);
        pub const unlinked = Core.unlinked;
        pub const isNone = Core.isNone;

        /// The rows of `map` on the chain `owner` heads.
        const Resolver = struct {
            map: *Map,
            owner: PeerHandle,

            pub fn links(self: Resolver, part: Part) *Links(Part) {
                // Every key on a chain names a row of `map`.
                return &@field(self.map.getPtr(complete(self.owner, part)) orelse unreachable, field);
            }
        };

        /// Make `part` the head of `owner`'s chain and return the links its
        /// row publishes with. The caller puts the row in the same step, into
        /// capacity it reserved. Costs one lookup, of the old head.
        pub fn link(map: *Map, owner: PeerHandle, head: *Part, part: Part) Links(Part) {
            return Core.link(Resolver{ .map = map, .owner = owner }, head, part);
        }

        /// Close the gap a row just removed from `map` leaves on `owner`'s
        /// chain, given that row's links. Costs at most two lookups.
        pub fn unlink(map: *Map, owner: PeerHandle, head: *Part, links: Links(Part)) void {
            Core.unlink(Resolver{ .map = map, .owner = owner }, head, links);
        }

        /// Tell the neighbours of a row of `map` with `links`, or the head,
        /// that it now lives at `part`. Costs at most two lookups.
        pub fn rekey(map: *Map, owner: PeerHandle, head: *Part, links: Links(Part), part: Part) void {
            Core.rekey(Resolver{ .map = map, .owner = owner }, head, links, part);
        }

        /// Remove the head row of `owner`'s chain from `map` and return it, or
        /// null once the chain is empty.
        pub fn pop(map: *Map, owner: PeerHandle, head: *Part) ?Map.KV {
            if (isNone(head.*)) return null;
            // Every key on a chain names a row of `map`.
            const removed = map.fetchRemove(complete(owner, head.*)) orelse unreachable;
            unlink(map, owner, head, @field(removed.value, field));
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
    };
}
