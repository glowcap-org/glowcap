//! The tentative session each outstanding route of one pending dial retains
//! while it handshakes. `attempts.State` keeps at most
//! `attempts.parallel_identity_limit` routes outstanding, so that constant
//! sizes the table, and a failed route's slot is the one a later route takes.

const std = @import("std");

const attempts = @import("attempts.zig");
const PeerHandle = @import("../../../peer_handle.zig").PeerHandle;

pub const Openings = struct {
    slots: [attempts.parallel_identity_limit]Slot = @splat(.{}),

    pub const Slot = struct {
        route: u8 = vacant,
        /// Read only when `route` names a route. A handle names its
        /// generation, so a retired session never matches a live one.
        peer: PeerHandle = undefined,

        const vacant: u8 = std.math.maxInt(u8);
    };

    /// The session recorded for `route_index` while the route holds a slot.
    pub fn peer(self: *const Openings, route_index: usize) ?PeerHandle {
        for (self.slots) |slot| if (slot.route == route_index) return slot.peer;
        return null;
    }

    /// Record `opening` for a route that accepts completion. The route keeps
    /// its own slot, or else takes a vacant one or one whose route failed,
    /// which the outstanding bound guarantees exists. Returns the session it
    /// replaced on this route.
    pub fn record(self: *Openings, state: attempts.State, route_index: usize, opening: PeerHandle) ?PeerHandle {
        std.debug.assert(state.acceptsCompletion(route_index));
        const replaced = self.peer(route_index);
        const slot = for (&self.slots) |*own| {
            if (own.route == route_index) break own;
        } else for (&self.slots) |*free| {
            if (free.route == Slot.vacant or !state.admitsReport(free.route)) break free;
        } else unreachable;
        slot.* = .{ .route = @intCast(route_index), .peer = opening };
        return replaced;
    }
};
