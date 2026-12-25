//! Host capability routing: resolve raw or opaque targets to the exact
//! session/actor pair they ride, while enforcing the raw-Argument boundary
//! before any send, vow, route consumption, or exporter effect can begin.
//!
//! Node remains route-table authority, Registry remains opaque-capability
//! identity authority, and Host remains the state aggregate. This owner only
//! composes their read-only lookups with one bounded foreign-reference scan.

const model = @import("model");
const engine = @import("engine");
const actors = @import("actors");

const host_mod = @import("../../host.zig");
const capability = @import("../../capability.zig");
const capability_promise = @import("../../capability_promise.zig");
const host_admission = @import("../admission.zig");
const itemsDepth = @import("../../value.zig").itemsDepth;

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;

pub const RoutedSend = struct { session: *HostSession, target: actors.Ref };

/// Where a delivery goes when it rides no session: an actor of this Host, or
/// the queue of a promise no session owns.
pub const LocalTarget = union(enum) {
    actor: capability.Ref,
    promise: capability.PromiseId,
};

pub const ApplicationTarget = union(enum) {
    session: struct { home: *HostSession, ref: capability.Ref },
    local: LocalTarget,
};

/// Application delivery needs no caller-selected session. A pending give queues
/// on its introducing session, which owns redemption authority. A promise no
/// session owns takes the delivery on its own queue. Once fulfilled,
/// follow the retained target to its actual local or foreign home. These are
/// borrowed identities. Admission uses the existing promise queue. A known
/// reference whose home session is gone is `CapabilityClosed`, a lost
/// connection, never `UnknownCapability`.
pub fn applicationTarget(self: *Host, ref: capability.Ref) !ApplicationTarget {
    try self.claimOwner();
    // A chain past the bound reads as broken (`chainEnd` says how one grows).
    const current = (capability_promise.chainEnd(self, ref) orelse return error.PromiseBroken).ref;
    return switch (try self.capabilities.liveTarget(current)) {
        .local => .{ .local = .{ .actor = current } },
        .remote => |remote| .{ .session = .{
            .home = self.sessions.get(remote.peer_handle) orelse return error.CapabilityClosed,
            .ref = current,
        } },
        .deferred => |id| {
            const promise = self.capability_promises.get(id) orelse return error.UnknownCapability;
            return switch (promise.state) {
                .pending, .settling, .settling_data => if (promise.origin.peer()) |owner| .{ .session = .{
                    .home = self.sessions.get(owner) orelse return error.CapabilityClosed,
                    .ref = current,
                } } else .{ .local = .{ .promise = id } },
                // The chain ends only at a row not fulfilled to a capability.
                .fulfilled => unreachable,
                .fulfilled_data => error.UncallableTarget,
                .breaking, .broken => error.PromiseBroken,
            };
        },
    };
}

const RouteScope = enum { host, session };

/// Resolve a send's target to the session and vat reference it rides: a near
/// export to its local actor on `session`, or a far/routed reference through
/// Node to its exporter session. Raw arguments are validated against the
/// resolved destination before the caller may publish any consequence.
pub fn routeSend(
    self: *Host,
    session: *HostSession,
    target: model.Reference,
    args: []const model.Argument,
) !RoutedSend {
    return routeTarget(self, session, target, args, .host);
}

/// Which far targets a verb may address. A send, tell, or listen may address
/// a promise the partner exported: the deliver names the export, and the
/// partner queues it on the promise (ADR-0068). A durable save reaches
/// objects only, since a pending promise has no stored form.
pub const Gate = enum { object_only, any_target };

/// Resolve one opaque Host capability to the actor/session that owns it.
pub fn routeCapability(
    self: *Host,
    session: *HostSession,
    ref: capability.Ref,
    gate: Gate,
) !RoutedSend {
    return routeUnder(self, session, ref, gate, .application);
}

/// Route an operation that waited on a promise. A session that began to finish
/// after it queued still carries it (`SessionWork.queued`).
pub fn routeQueued(self: *Host, session: *HostSession, ref: capability.Ref, finishes_seen: u64) !RoutedSend {
    return routeUnder(self, session, ref, .any_target, .{ .queued = finishes_seen });
}

fn routeUnder(
    self: *Host,
    session: *HostSession,
    ref: capability.Ref,
    gate: Gate,
    work: host_admission.SessionWork,
) !RoutedSend {
    try self.claimOwner();
    try host_admission.checkSessionAdmission(self, session, work);
    try self.checkSession(session);
    const target = try self.capabilities.liveTarget(ref);
    return switch (target) {
        .local => |actor_id| blk: {
            if (!self.vat.hasActor(actor_id)) return error.NoSuchActor;
            break :blk .{ .session = session, .target = .{ .local = actor_id } };
        },
        .remote => |remote| blk: {
            if (gate == .object_only and remote.far.kind != .object) return error.UncallableTarget;
            const home = self.sessions.get(remote.peer_handle) orelse return error.CapabilityClosed;
            if (home != session) try host_admission.checkSessionAdmission(self, home, work);
            try self.checkSession(home);
            if (!home.served.port.peer.session_state.holdsImport(remote.far.import_position) or
                home.served.port.peer.session_state.hostCapabilityFor(remote.far.import_position) != ref.raw())
                return error.UnknownCapability;
            break :blk .{ .session = home, .target = .{ .far = remote.far } };
        },
        .deferred => |id| return routeUnder(
            self,
            session,
            try capability_promise.resolvedRef(self, id),
            gate,
            work,
        ),
    };
}

/// Raw/model callers have no Host capability retain to transfer into a delayed
/// inline-Passable transaction. Refuse cross-session references at this tier.
/// Owning `Value` verbs retain and stage them explicitly. The scan is the
/// validation pass itself, not a preflight for another traversal.
pub fn validateRoutedArguments(
    self: *Host,
    session: *HostSession,
    args: []const model.Argument,
) error{ ForeignArgument, ValueTooDeep }!void {
    for (args) |argument| {
        if (try argumentIsForeign(self, session.peer_handle, argument, 0))
            return error.ForeignArgument;
    }
}

/// Resolve a turn-forward target without allowing the turn to cross its
/// ingress session. C behavior callbacks adapt through this authority rather
/// than reimplementing capability routing and foreign-argument policy.
pub fn routeTurnTarget(
    self: *Host,
    session: *HostSession,
    target: model.Reference,
    args: []const model.Argument,
) !actors.Ref {
    return (try routeTarget(self, session, target, args, .session)).target;
}

/// Resolve an opaque target for one already-admitted inbound turn. A turn may
/// reach a local actor or a capability homed on its own ingress session, a
/// promise the partner exported included: the forward then rides that promise
/// as a send does. Crossing to a sibling session would detach the answer from
/// its causal Port.
pub fn routeTurnCapability(
    self: *Host,
    session: *HostSession,
    target: capability.Ref,
    args: []const model.Argument,
) !actors.Ref {
    const routed = try routeCapability(self, session, target, .any_target);
    if (routed.session != session) return error.ForeignArgument;
    try validateRoutedArguments(self, session, args);
    return routed.target;
}

fn routeTarget(
    self: *Host,
    session: *HostSession,
    target: model.Reference,
    args: []const model.Argument,
    scope: RouteScope,
) !RoutedSend {
    try self.claimOwner();
    try self.admitSessionOperation(session);
    try self.checkSession(session);
    switch (target) {
        .near => |near| {
            const ref = session.served.refForExport(near.export_position.int()) orelse
                return error.NoSuchActor;
            try validateRoutedArguments(self, session, args);
            return .{ .session = session, .target = ref };
        },
        .far, .routed => {
            const routed = self.node.routeReference(session.peer_handle, target) orelse
                return error.CapabilityRouteUnavailable;
            if (scope == .session and routed.peer_handle != session.peer_handle)
                return error.ForeignArgument;
            const routed_session = self.sessions.get(routed.peer_handle) orelse
                return error.CapabilityRouteUnavailable;
            if (routed_session != session) {
                try self.admitSessionOperation(routed_session);
                try self.checkSession(routed_session);
            }
            try validateRoutedArguments(self, routed_session, args);
            return .{ .session = routed_session, .target = .{ .far = routed.target.far } };
        },
        else => return error.UncallableTarget,
    }
}

fn argumentIsForeign(
    self: *Host,
    peer_handle: engine.PeerHandle,
    argument: model.Argument,
    depth: usize,
) error{ValueTooDeep}!bool {
    return switch (argument) {
        .reference => |ref| self.node.argIsForeign(peer_handle, ref),
        .list, .set => |items| try anyForeign(self, peer_handle, items, try itemsDepth(depth)),
        .tagged => |tagged| try anyForeign(self, peer_handle, tagged.value, try itemsDepth(depth)),
        .@"struct" => |entries| blk: {
            const items_depth = try itemsDepth(depth);
            break :blk for (entries) |entry| {
                if (try argumentIsForeign(self, peer_handle, entry.value, items_depth)) break true;
            } else false;
        },
        else => false,
    };
}

/// Whether any of `items`, at `depth`, is foreign to `peer_handle`.
fn anyForeign(
    self: *Host,
    peer_handle: engine.PeerHandle,
    items: []const model.Argument,
    depth: usize,
) error{ValueTooDeep}!bool {
    for (items) |item| if (try argumentIsForeign(self, peer_handle, item, depth)) return true;
    return false;
}
