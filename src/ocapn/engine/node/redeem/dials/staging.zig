//! Transactional admission for application-owned exporter dials.
//!
//! Preparation owns the plan and previews how it would be staged. The Host
//! acquires parking state before commit allocates a ticket and publishes the
//! dial. Tickets belong only to committed plans.

const std = @import("std");
const model = @import("model");
const session = @import("session");

const node_mod = @import("../../../node.zig");
const actions = @import("../../actions.zig");
const dials = @import("../dials.zig");
const plan = @import("../plan.zig");
const attempts = @import("attempts.zig");
const exporter_cache = @import("exporter_cache.zig");

const Node = node_mod.Node;
const crypto = @import("crypto");
const PeerHandle = @import("../../../peer_handle.zig").PeerHandle;
const id_route = session.id_route;

pub const Stage = union(enum) {
    open: PeerHandle,
    pending: dials.PendingId,
};

const Preview = union(enum) {
    open: PeerHandle,
    pending: dials.PendingId,
    /// The pending dial that serves this identity under another plan.
    conflict: dials.PendingId,
    fresh,
};

/// A route a fresh dial opens first, with the partner name it demands there:
/// the pair a session open checks against live sessions to that partner.
pub const OpeningRoute = struct {
    locator: model.PeerLocator,
    demand: ?crypto.DurableName,

    /// The most routes a fresh dial opens at once.
    pub const limit = attempts.parallel_identity_limit;
};

/// A plan may outlive its preparation call. Keep its allocator and the
/// tables its handles name under the same Node through commit or deinit.
pub const PreparedStage = struct {
    node: *Node,
    state: union(enum) {
        open: struct { peer: PeerHandle, identity: []u8 },
        existing: dials.PendingId,
        /// Commit refuses `ConflictingDialPlan` while this dial serves the
        /// identity. Nothing is held.
        conflict: dials.PendingId,
        fresh: plan.Owned,
        consumed,
    },

    pub fn view(self: *const PreparedStage) Preview {
        return switch (self.state) {
            .open => |open| .{ .open = open.peer },
            .existing => |pending_id| .{ .pending = pending_id },
            .conflict => |pending_id| .{ .conflict = pending_id },
            .fresh => .fresh,
            .consumed => unreachable,
        };
    }

    /// The routes a fresh dial would open before any of them fails, written
    /// into `out`. Every other state opens no route.
    pub fn openingRoutes(self: *const PreparedStage, out: *[OpeningRoute.limit]OpeningRoute) []const OpeningRoute {
        const fresh = switch (self.state) {
            .fresh => |fresh| fresh,
            .open, .existing, .conflict, .consumed => return out[0..0],
        };
        const batch = attempts.State.initial(fresh);
        for (batch.slice(), 0..) |path_index, slot| out[slot] = .{
            .locator = fresh.paths[path_index],
            .demand = dials.demandedPartnerForPath(self.node, fresh, path_index),
        };
        return out[0..batch.len];
    }

    pub fn commit(self: *PreparedStage) !Stage {
        const node = self.node;
        const committed: Stage = switch (self.state) {
            .open => |open| commit_open: {
                if (exporter_cache.get(node, open.identity) != open.peer)
                    return error.ConflictingDialPlan;
                node.exporterApplicationOwned(open.peer);
                node.allocator.free(open.identity);
                break :commit_open .{ .open = open.peer };
            },
            .existing => |pending_id| commit_existing: {
                const row = node.redeems.dials.pending.getPtr(pending_id) orelse return error.ConflictingDialPlan;
                if (row.* != .dialing or row.dialing.cancel_requested) return error.ConflictingDialPlan;
                const rejoined = dials.rejoinRoutes(&row.dialing);
                try actions.reserve(node, rejoined.len);
                row.dialing.application_owned = true;
                dials.publishRoutes(node, pending_id, &row.dialing, rejoined);
                break :commit_existing .{ .pending = pending_id };
            },
            .conflict => return error.ConflictingDialPlan,
            .fresh => |fresh| commit_fresh: {
                if (existingFor(node, fresh.identity) != null) return error.ConflictingDialPlan;
                const state = &node.redeems.dials;
                // Nobody is left to cancel a dial opened now.
                if (state.cancel_requested) return error.ConflictingDialPlan;
                try state.pending.ensureUnusedCapacity(node.allocator, 1);
                try state.by_identity.ensureUnusedCapacity(node.allocator, 1);
                const initial = attempts.State.initial(fresh);
                try actions.reserve(node, initial.len);
                const pending_id = try actions.claimTicketRange(node, 1);
                dials.publishFresh(node, pending_id, .{ .plan = fresh, .application_owned = true }, initial);
                break :commit_fresh .{ .pending = pending_id };
            },
            .consumed => unreachable,
        };
        self.state = .consumed;
        return committed;
    }

    pub fn deinit(self: *PreparedStage) void {
        switch (self.state) {
            .open => |open| self.node.allocator.free(open.identity),
            .fresh => |*fresh| fresh.deinit(self.node.allocator),
            .existing, .conflict, .consumed => {},
        }
        self.state = .consumed;
    }
};

/// The open exporter or pending dial that already serves the canonical key.
fn existingFor(self: *Node, identity: []const u8) ?Stage {
    const state = &self.redeems.dials;
    if (exporter_cache.get(self, identity)) |exporter_peer| return .{ .open = exporter_peer };
    if (state.by_identity.get(identity)) |pending_id| return .{ .pending = pending_id };
    return null;
}

fn prepareOpen(self: *Node, peer: PeerHandle, identity: []u8) PreparedStage {
    return .{ .node = self, .state = .{ .open = .{ .peer = peer, .identity = identity } } };
}

/// Compare the caller's complete route plan and consume it on every outcome.
/// A different plan names the pending dial it conflicts with.
fn preparePending(self: *Node, pending: dials.PendingId, staged: plan.Owned) PreparedStage {
    defer staged.deinit(self.allocator);
    const entry = &self.redeems.dials.pending.getPtr(pending).?.dialing;
    if (!model.route_bundle.samePaths(entry.plan, staged)) return .{ .node = self, .state = .{ .conflict = pending } };
    return .{ .node = self, .state = .{ .existing = pending } };
}

fn prepareOwned(self: *Node, owned: plan.Owned) !PreparedStage {
    if (existingFor(self, owned.identity)) |existing| switch (existing) {
        .open => |peer| {
            owned.deinitPaths(self.allocator);
            return prepareOpen(self, peer, owned.identity);
        },
        .pending => |pending| return preparePending(self, pending, owned),
    };
    errdefer owned.deinit(self.allocator);
    _ = try actions.peekTicketRange(self, 1);
    return .{ .node = self, .state = .{ .fresh = owned } };
}

fn stageOwned(self: *Node, owned: plan.Owned) !Stage {
    var prepared = try prepareOwned(self, owned);
    defer prepared.deinit();
    return prepared.commit();
}

pub fn stage(self: *Node, locator: []const u8) !Stage {
    if (locator.len == 0) return error.UnparseableExporterLocator;
    return stageOwned(self, try plan.parse(self.allocator, locator));
}

pub fn prepareDialLocator(self: *Node, locator: model.PeerLocator) !PreparedStage {
    return prepareOwned(self, try plan.fromLocator(self.allocator, locator));
}

/// Prepare against the open exporter or pending dial that already serves
/// `locator`. Null means `prepareDialLocator` would stage a fresh dial. No
/// ticket is claimed and no action reserved, so a caller that must not open a
/// second connection refuses on null with nothing to undo.
pub fn prepareExistingDialLocator(self: *Node, locator: model.PeerLocator) !?PreparedStage {
    const state = &self.redeems.dials;
    if (state.exporters.count() == 0 and state.by_identity.count() == 0) return null;
    const identity = try plan.identityForLocator(self.allocator, locator);
    const existing = existingFor(self, identity) orelse {
        self.allocator.free(identity);
        return null;
    };
    if (existing == .open) return prepareOpen(self, existing.open, identity);
    defer self.allocator.free(identity);
    return preparePending(self, existing.pending, try plan.fromLocator(self.allocator, locator));
}

pub fn recordDialOpening(self: *Node, route: dials.OpeningRoute, peer: PeerHandle) void {
    const row = self.redeems.dials.pending.getPtr(route.ticket).?;
    std.debug.assert(row.* == .dialing and !row.dialing.cancel_requested and
        route.index < row.dialing.plan.paths.len);
    const dialing = &row.dialing;
    // Admission allows replacement once the old peer handle has retired.
    if (dialing.openings.record(dialing.attempts, route.index, peer)) |previous|
        std.debug.assert(!self.peers.contains(previous));
}

/// Query the issued routes of one ticket for its tentative target sessions.
/// The joiner compares route advice separately. These handles name the
/// physical target sessions for the Host to check against its live shells.
pub fn openingPeersForTarget(
    self: *const Node,
    pending: dials.PendingId,
    locator: model.PeerLocator,
) [attempts.parallel_identity_limit]?PeerHandle {
    var matches: [attempts.parallel_identity_limit]?PeerHandle = @splat(null);
    const row = self.redeems.dials.pending.getPtr(pending) orelse return matches;
    const entry = switch (row.*) {
        .dialing => |*dialing| dialing,
        .retiring => return matches,
    };
    if (entry.cancel_requested) return matches;
    // At most one match per opening slot, and `matches` has one seat per slot.
    var match_count: usize = 0;
    for (entry.openings.slots) |slot| {
        if (slot.route >= entry.plan.paths.len or !entry.attempts.acceptsCompletion(slot.route)) continue;
        const path = entry.plan.paths[slot.route];
        if (!std.mem.eql(u8, path.transport, locator.transport) or
            !std.mem.eql(u8, path.designator, locator.designator)) continue;
        matches[match_count] = slot.peer;
        match_count += 1;
    }
    return matches;
}

/// Validate and prepare an identity-route bundle. Ownership transfers on every
/// outcome, including errors.
pub fn prepareIdRouteBundle(self: *Node, bundle: plan.Owned) !PreparedStage {
    if (bundle.source != .id) {
        var invalid = bundle;
        invalid.deinit(self.allocator);
        return error.UnsupportedId;
    }
    id_route.validateBundle(bundle) catch |err| {
        var invalid = bundle;
        invalid.deinit(self.allocator);
        return err;
    };
    return prepareOwned(self, bundle);
}
