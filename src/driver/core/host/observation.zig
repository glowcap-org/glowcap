//! Host application observation: bootstrap fetches and promise listeners.
//!
//! Both families mint a Host vow around one session-owned observation, commit
//! exporter ownership only after the wire operation exists, and then either
//! drive progress or leave it parked for listener installation. Vow tables,
//! capability identity, routing, and the pump remain their independent owners.

const std = @import("std");
const model = @import("model");
const settlement = @import("../vows/settlement.zig");
const delivery = @import("delivery.zig");

const host_mod = @import("../host.zig");
const capability = @import("../capability.zig");
const capability_promise = @import("../capability_promise.zig");
const vows = @import("../vows.zig");
const host_pump = @import("pump.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

/// Blocking verbs never return a handle for retry. Reserve their observer
/// before publishing a new wire question. Existing promises and local listen
/// records already have a row and can enroll directly.
pub const Wait = union(enum) {
    existing: u64,
    fetch: []const u8,
    call: struct {
        target: capability.Ref,
        verb: ?[]const u8,
        args: []const @import("../value.zig").Value,
        scratch: std.mem.Allocator,
    },
};

pub fn observeWait(self: *Host, session: *HostSession, wait: Wait, observer: settlement.Observer.Homed) !u64 {
    return switch (wait) {
        .existing => |id| blk: {
            try vows.vowOnHomed(self, id, observer);
            break :blk id;
        },
        .fetch => |name| fetchWithProgress(self, session, name, false, observer),
        .call => |call| delivery.sendObservedValuesAdmitted(
            self,
            session,
            call.target,
            call.verb,
            call.args,
            call.scratch,
            .{ .forward = observer },
            .application,
        ),
    };
}

/// Fetch the partner capability published as `name`, minting a host vow for the
/// outcome: observe it in-process with `vowOn`, or drain its `settled`/`failed`
/// completion from the action queue. A fulfilled far capability settles
/// *already enrolled* under a node-unique route (ADR-0026). The enrollment is
/// recorded before the outcome is dispatched, so a reply that immediately
/// re-gifts it routes to the right exporter. Top-level: refused from inside a
/// callback.
pub fn fetch(self: *Host, session: *HostSession, name: []const u8) !u64 {
    return fetchWithProgress(self, session, name, true, null);
}

/// `fetch` with progress deferred until the caller has installed its
/// in-process listener. See `queueSend`.
pub fn queueFetch(self: *Host, session: *HostSession, name: []const u8) !u64 {
    return fetchWithProgress(self, session, name, false, null);
}

fn fetchWithProgress(self: *Host, session: *HostSession, name: []const u8, drive_now: bool, observer: ?settlement.Observer.Homed) !u64 {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    try self.admitSessionOperation(session);
    try self.checkSession(session);
    try self.checkOutboundAdmission(session);
    var reservation = try vows.reserveVow(self, session, .far, .fetch, .owned);
    defer reservation.deinit();
    if (observer) |recipient| {
        reservation.getRow().observer_release = try session.served.port.peer.reserveAnswerRelease();
        reservation.getRow().inner = .{ .homed = recipient };
    }
    const vow = try session.served.sendBootstrapFetch(&self.vat, name);
    const id = reservation.commit(vow);
    self.node.exporterApplicationOwned(session.peer_handle);
    host_pump.finishSend(self, session, drive_now);
    return id;
}

/// Listen on the promise `target` names, minting a host vow for its settlement
/// (ADR-0003). A promise this session handed us (an introducing session's proxy
/// for a third party's promise, ADR-0039) settles through a notification the
/// partner delivers, and this is the verb that asks for it. A far target routes
/// through the node first, the way `send` and `tell` route, so a Node route is
/// listened on the session that exports it rather than the session where it was
/// learned. The vow is `.plain`, not `.fetch`: a listen makes no blanket claim
/// that what arrives is a capability, and a give that does arrive is
/// auto-redeemed on the way through, as one arriving in a call's reply is.
/// Enqueueing, like `send`: legal inside a callback, because a settle callback
/// is where you learn the promise to listen on.
pub fn listenTo(self: *Host, session: *HostSession, target: model.Reference) !u64 {
    return listenToWithProgress(self, session, target, true);
}

/// `listenTo` with progress deferred until the caller has installed its
/// in-process listener. See `queueSend`.
pub fn queueListenTo(self: *Host, session: *HostSession, target: model.Reference) !u64 {
    return listenToWithProgress(self, session, target, false);
}

/// Listen through an opaque Host capability, routing a remote capability
/// directly to its home session. A local actor is not a far reference the
/// partner can notify us about and is refused `InvalidReference` without
/// creating a Port projection.
pub fn listenToCapability(self: *Host, session: *HostSession, target: capability.Ref) !u64 {
    return (try observeCapability(self, session, target, false, true)).pending;
}

/// `listenToCapability` with progress deferred until its Host vow can be
/// observed.
pub fn queueListenToCapability(self: *Host, session: *HostSession, target: capability.Ref) !u64 {
    return (try observeCapability(self, session, target, false, false)).pending;
}

fn listenToWithProgress(
    self: *Host,
    session: *HostSession,
    target: model.Reference,
    drive_now: bool,
) !u64 {
    // This verb is callback-safe, so claim the owner without refusing the
    // callback latch. Ownership still precedes routing, which may inspect or
    // mutate node/session state for a far target.
    try self.claimOwner();
    try self.admitApplicationOperation();
    try self.checkOwnedSession(session);
    try self.admitSessionOperation(session);
    var home = session;
    var wire = target;
    if (target == .far or target == .routed) {
        const routed = try self.routeSend(session, target, &.{});
        home = routed.session;
        wire = .{ .far = routed.target.far };
    } else {
        // Not routed: the engine verb refuses every non-far shape with the
        // `InvalidReference` every tier names, so it flows through.
        try self.checkSession(session);
    }
    try self.admitSessionOperation(home);
    try self.checkOutboundAdmission(home);
    return commitRoutedListen(self, home, wire, drive_now);
}

/// An object contributes one owned application retain. A promise contributes a
/// Host vow whose completion may be any value. Neither arm exposes the
/// capability's route or representation to the application.
pub const CapabilityResolution = union(enum) {
    resolved: capability.Ref,
    pending: u64,
};

/// Resolve an opaque capability. Live objects return immediately without a
/// Port projection or wire listen. Promises use the existing Host observation
/// machinery, including inline handoff redemption. Legal inside a callback.
pub fn resolveCapability(self: *Host, session: *HostSession, target: capability.Ref) !CapabilityResolution {
    return observeCapability(self, session, target, true, true);
}

fn observeCapability(
    self: *Host,
    session: *HostSession,
    target: capability.Ref,
    accept_objects: bool,
    drive_now: bool,
) !CapabilityResolution {
    try self.claimOwner();
    try self.admitApplicationOperation();
    // A chain past the bound reads as broken (`chainEnd` says how one grows).
    const current = (capability_promise.chainEnd(self, target) orelse return error.PromiseBroken).ref;
    const resolved_target = try self.capabilities.liveTarget(current);
    if (resolved_target == .deferred) {
        const promise = self.capability_promises.get(resolved_target.deferred) orelse
            return error.UnknownCapability;
        const id = switch (promise.state) {
            .pending, .settling, .settling_data => try capability_promise.queueListen(self, resolved_target.deferred, session),
            // The chain ends only at a row not fulfilled to a capability.
            .fulfilled => unreachable,
            // Late observation preserves the same outcome as a queued listen.
            .fulfilled_data, .breaking, .broken => try capability_promise.listenSettled(self, resolved_target.deferred, session),
        };
        if (drive_now) host_pump.finishCommittedWork(self, session);
        return .{ .pending = id };
    }
    const routed = try self.routeCapability(session, current, .any_target);
    if (accept_objects and (routed.target == .local or routed.target.far.kind == .object)) {
        return .{ .resolved = try self.capabilities.retainRef(current) };
    }
    const wire = switch (routed.target) {
        .local => return error.InvalidReference,
        .far => |far| model.Reference{ .far = far },
    };
    try self.checkOutboundAdmission(routed.session);
    return .{ .pending = try commitRoutedListen(self, routed.session, wire, drive_now) };
}

fn commitRoutedListen(
    self: *Host,
    home: *HostSession,
    wire: model.Reference,
    drive_now: bool,
) !u64 {
    var reservation = try vows.reserveVow(self, home, .far, .plain, .owned);
    defer reservation.deinit();
    const vow = try home.served.listenTo(wire);
    const id = reservation.commit(vow);
    self.node.exporterApplicationOwned(home.peer_handle);
    host_pump.finishSend(self, home, drive_now);
    return id;
}
