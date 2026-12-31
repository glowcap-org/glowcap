//! Deduplicated dial scheduler for redemption. `dials/exporter_cache.zig`
//! owns the sessions a completed dial leaves selectable by identity.

const std = @import("std");

const model = @import("model");
const codec = @import("codec");
const crypto = @import("crypto");
const node_mod = @import("../../node.zig");
const actions = @import("../actions.zig");
const redeem = @import("../redeem.zig");
const plan = @import("plan.zig");
const attempts = @import("dials/attempts.zig");
const Openings = @import("dials/openings.zig").Openings;
const exporter_cache = @import("dials/exporter_cache.zig");
const cancellation = @import("dials/cancellation.zig");
const withdrawals = @import("withdrawals.zig");
const gift_recipe = @import("../handoffs/gifts/recipe.zig");

const Node = node_mod.Node;
const Broken = @import("foundation").break_cause.Broken;
const RouteFailure = @import("foundation").break_cause.RouteFailure;
const BreakCause = @import("foundation").break_cause.BreakCause;
const PeerHandle = @import("../../peer_handle.zig").PeerHandle;

pub const PendingId = u64;
pub const OpeningRoute = struct { ticket: PendingId, index: usize };
pub const PendingDialView = struct {
    route: OpeningRoute,
    locator: model.PeerLocator,
    /// Session that supplied the oldest remaining give. A shared dial may
    /// serve several introducing sessions. This is one source for realizing
    /// its route, not authority to act on behalf of every waiter. A purely
    /// application-owned dial has no introducer.
    introducer: ?PeerHandle = null,
    /// The durable name the route's session must prove, read from the
    /// plan's identity or from the route's own designator.
    demanded_partner: ?crypto.DurableName = null,
    authenticated_partner_required: bool = false,
    opening_peer: ?PeerHandle = null,
    /// An application originated or joined this dial, so its routes are the
    /// application's own opens rather than work a partner's give induced.
    application_owned: bool = false,
};
pub const ExporterCompletion = enum { dialed, selected };
pub const Failure = union(enum) { retry, waiting, exhausted: BreakCause, stale };
pub const Waiter = struct {
    dest: redeem.Destination,
    give: []u8,
};

pub fn demandedPartnerForPath(self: *const Node, staged: plan.Owned, path_index: usize) ?crypto.DurableName {
    if (staged.pathRequiresIdentity(path_index))
        return plan.demandedPartnerName(staged);
    if (path_index != 0 or staged.source == .id) return null;
    const primary = staged.paths[path_index];
    return node_mod.Internal.durableName(self, primary.transport, primary.designator);
}

/// One in-flight exporter dial. A second redeem for the same canonical peer
/// identity joins `waiters` rather than opening another session.
pub const Dialing = struct {
    plan: plan.Owned,
    /// Parsed identity locator from an incoming give. It remains candidate
    /// advice until the reached session carries a successful withdrawal, and
    /// is encoded only if that session still needs discovered route advice.
    exporter_locator: ?model.PeerLocator = null,
    attempts: attempts.State = .{},
    /// One tentative session per outstanding route, retired with the
    /// pending dial.
    openings: Openings = .{},
    /// A non-redeem owner joined or originated this dial.
    application_owned: bool = false,
    /// Host closure sealed this row against later delivery.
    cancel_requested: bool = false,
    /// Unsupported fallbacks cannot erase an earlier attempted connection.
    all_transports_unavailable: bool = true,
    waiters: std.ArrayList(Waiter) = .empty,

    /// Whether nobody waits for this dial any longer. It then lives only
    /// until the routes already running report, and takes no new one.
    fn abandoned(self: *const Dialing) bool {
        return self.waiters.items.len == 0 and !self.application_owned;
    }
};

/// A winning route has settled the logical dial while these losing physical
/// effects are still being interrupted and joined. No locator or identity
/// storage survives in this state.
pub const Pending = union(enum) {
    dialing: Dialing,
    retiring: u8,
};

pub const State = struct {
    /// Canonical peer-identity URI -> live exporter session.
    exporters: exporter_cache.Map = .empty,
    /// Node-minted ticket -> in-flight parsed dial.
    pending: std.AutoHashMapUnmanaged(PendingId, Pending) = .empty,
    /// Canonical identity -> ticket. Keys alias the pending row's identity.
    by_identity: std.StringHashMapUnmanaged(PendingId) = .empty,
    /// One future terminal failure seat per admitted waiter.
    waiter_action_reservations: u32 = 0,
    /// Set when the owner asks for cancellation. A dial opened after that
    /// would have no one to cancel it, so a later give fails instead.
    cancel_requested: bool = false,
};

pub fn deinit(self: *Node) void {
    const state = &self.redeems.dials;
    exporter_cache.deinit(self);

    var dial_it = state.pending.valueIterator();
    while (dial_it.next()) |pending| switch (pending.*) {
        .dialing => |*dialing| freeDialing(self, dialing),
        .retiring => {},
    };
    std.debug.assert(state.waiter_action_reservations == 0);
    state.pending.deinit(self.allocator);
    // Keys aliased pending identities freed above.
    state.by_identity.deinit(self.allocator);
}

pub fn pendingDial(self: *const Node, pending: PendingId, route_index: usize) ?PendingDialView {
    return dialView(self, pending, route_index, false);
}

/// The dial `pending` still runs. Null for a ticket never issued, and for one
/// whose dial settled and only waits for its losing routes to report.
fn dialingRow(self: *const Node, pending: PendingId) ?*Dialing {
    const row = self.redeems.dials.pending.getPtr(pending) orelse return null;
    return switch (row.*) {
        .dialing => |*dialing| dialing,
        .retiring => null,
    };
}

/// Check the plan before turning an executor-supplied index into a route bit.
fn activeRoute(self: *const Node, pending: PendingId, route_index: usize) ?*Dialing {
    const entry = dialingRow(self, pending) orelse return null;
    if (entry.cancel_requested or route_index >= entry.plan.paths.len) return null;
    return entry;
}

fn dialView(self: *const Node, pending: PendingId, route_index: usize, comptime issued: bool) ?PendingDialView {
    const entry = activeRoute(self, pending, route_index) orelse return null;
    const eligible = if (issued) entry.attempts.acceptsCompletion(route_index) else entry.attempts.admitsReport(route_index);
    if (!eligible) return null;
    const locator = entry.plan.view(route_index);
    const identity_required = entry.plan.pathRequiresIdentity(route_index);
    return .{
        .route = .{ .ticket = pending, .index = route_index },
        .locator = locator,
        .introducer = if (entry.waiters.items.len == 0) null else redeem.recipientPeer(entry.waiters.items[0].dest),
        .demanded_partner = demandedPartnerForPath(self, entry.plan, route_index),
        .authenticated_partner_required = identity_required,
        .opening_peer = entry.openings.peer(route_index),
        .application_owned = entry.application_owned,
    };
}

/// A report can commit only after an executor takes the route.
pub fn pendingDialForCompletion(self: *const Node, pending: PendingId, route_index: usize) ?PendingDialView {
    return dialView(self, pending, route_index, true);
}

pub const HandshakeAdmission = enum { ready, wait, stale };

fn issuedRoute(self: *const Node, pending: PendingId, route_index: usize) ?*Dialing {
    const dial = activeRoute(self, pending, route_index) orelse return null;
    if (!dial.attempts.acceptsCompletion(route_index)) return null;
    return dial;
}

pub fn handshakeAvailable(self: *const Node, pending: PendingId, route_index: usize) bool {
    const dial = issuedRoute(self, pending, route_index) orelse return false;
    return dial.attempts.handshake == 0;
}

/// A transport can connect concurrently, but sending two authenticated
/// hellos for this ticket would tell the receiver the peer reconnected.
pub fn claimHandshake(self: *Node, pending: PendingId, route_index: usize) HandshakeAdmission {
    const dial = issuedRoute(self, pending, route_index) orelse return .stale;
    return if (dial.attempts.claimHandshake(route_index)) .ready else .wait;
}

pub fn hasSiblingInFlight(self: *Node, pending: PendingId, route_index: usize) bool {
    const dial = issuedRoute(self, pending, route_index) orelse return false;
    return dial.attempts.hasSiblingInFlight(route_index);
}

/// The selected provider failed before a wire could send the hello.
pub fn releaseHandshake(self: *Node, pending: PendingId, route_index: usize) void {
    const dial = issuedRoute(self, pending, route_index) orelse return;
    dial.attempts.releaseHandshake(route_index);
}

/// An issued route can own one retained opening session at a time.
pub fn pendingDialForOpen(self: *const Node, pending: PendingId, route_index: usize) ?PendingDialView {
    const view = pendingDialForCompletion(self, pending, route_index) orelse return null;
    if (view.opening_peer) |peer| {
        if (self.peers.contains(peer)) return null;
    }
    return view;
}

/// Whether `pending` is still the dial that serves its identity. Success,
/// cancellation, exhaustion, and retirement each drop the identity index
/// entry, so this turns false at once even while losing routes settle.
pub fn servesIdentity(self: *const Node, pending: PendingId) bool {
    const dialing = dialingRow(self, pending) orelse return false;
    return self.redeems.dials.by_identity.get(dialing.plan.identity) == pending;
}

/// Commit delivery of one dial effect to an external executor.
pub fn beginEffect(self: *Node, pending: PendingId, route_index: usize) bool {
    const entry = activeRoute(self, pending, route_index) orelse return false;
    return entry.attempts.begin(route_index);
}

/// Whether `beginEffect` would deliver this dial now, without delivering
/// it. A queued dial whose pending row retired, was cancelled, or already
/// began is dead, and the action drain drops it before it is taken.
pub fn effectBeginnable(self: *const Node, pending: PendingId, route_index: usize) bool {
    const entry = activeRoute(self, pending, route_index) orelse return false;
    return entry.attempts.beginnable(route_index);
}

/// Roll back a callback that refused before publishing its external effect.
/// A dial cancelled meanwhile has no effect left to stop, so the rollback is
/// that route's cancellation report.
pub fn rollbackEffect(self: *Node, pending: PendingId, route_index: usize) void {
    const entry = activeRoute(self, pending, route_index) orelse return cancellation.cancelled(self, pending, route_index);
    if (!entry.attempts.inFlight(route_index)) return;
    _ = entry.attempts.clearFlight(route_index);
    withdrawIfAbandoned(self, pending, entry);
}

pub fn count(self: *const Node) usize {
    return self.redeems.dials.pending.count();
}

/// Bound the cancellation effects owed even after the last caller detaches.
pub fn cancellationCapacity(self: *const Node) usize {
    return count(self) * attempts.parallel_identity_limit;
}

/// Whether an executor still owns an issued dial or its cancellation.
pub fn hasInFlightDialEffect(self: *const Node) bool {
    var pending = self.redeems.dials.pending.valueIterator();
    while (pending.next()) |row| {
        const flights = switch (row.*) {
            .dialing => |dialing| dialing.attempts.in_flight,
            .retiring => |retiring| retiring,
        };
        if (flights != 0) return true;
    }
    return false;
}

/// Withdraw every inline give from the departing session. The oldest
/// remaining waiter still supplies the introducer for a shared dial.
pub fn cancelInlineGivesForPeer(self: *Node, recipient_peer: PeerHandle) void {
    const state = &self.redeems.dials;
    var it = state.pending.iterator();
    while (it.next()) |entry| {
        const dialing = switch (entry.value_ptr.*) {
            .dialing => |*value| value,
            .retiring => continue,
        };
        const waiters = &dialing.waiters;
        var kept: usize = 0;
        for (waiters.items, 0..) |waiter, i| {
            if (waiter.dest == .deferred and waiter.dest.deferred.recipient_peer == recipient_peer) {
                self.allocator.free(waiter.give);
                continue;
            }
            if (kept != i) waiters.items[kept] = waiter;
            kept += 1;
        }
        if (kept == waiters.items.len) continue;
        releaseWaiterReservations(self, waiters.items.len - kept);
        waiters.shrinkRetainingCapacity(kept);
        withdrawIfAbandoned(self, entry.key_ptr.*, dialing);
    }
}

// The last waiter can leave before or after an executor refuses a
// route. In either order only work already in flight survives.
fn withdrawIfAbandoned(self: *Node, pending: PendingId, dialing: *Dialing) void {
    if (!dialing.abandoned()) return;
    if (dialing.attempts.in_flight != 0) return dialing.attempts.withdrawUnbegun();
    var owned = dialing.*;
    const state = &self.redeems.dials;
    std.debug.assert(state.by_identity.remove(owned.plan.identity));
    std.debug.assert(state.pending.remove(pending));
    freeDialing(self, &owned);
}

/// Publish a fresh dial row under a claimed ticket and queue its first wave
/// of route attempts. The caller reserved the row, the identity index, and
/// `batch.len` actions.
pub fn publishFresh(self: *Node, pending_id: PendingId, dialing: Dialing, batch: attempts.Batch) void {
    const state = &self.redeems.dials;
    const identity = dialing.plan.identity;
    state.pending.putAssumeCapacity(pending_id, .{ .dialing = dialing });
    state.by_identity.putAssumeCapacityNoClobber(identity, pending_id);
    publishRoutes(self, pending_id, &state.pending.getPtr(pending_id).?.dialing, batch);
}

/// The routes a waiter joining `entry` brings back to its race. The caller
/// reserves one action for each before the waiter joins, then publishes them
/// with `publishRoutes`.
pub fn rejoinRoutes(entry: *const Dialing) attempts.Batch {
    return if (entry.abandoned()) entry.attempts.refill(entry.plan) else .{};
}

/// Queue `batch`'s route attempts for a published dial on reserved actions.
pub fn publishRoutes(self: *Node, pending_id: PendingId, entry: *Dialing, batch: attempts.Batch) void {
    for (batch.slice()) |route_index| {
        entry.attempts.markScheduled(route_index);
        actions.pushReserved(self, .{ .dial = .{ .pending = pending_id, .route_index = route_index } });
    }
}

pub fn freeDialing(self: *Node, entry: *Dialing) void {
    for (entry.waiters.items) |waiter| self.allocator.free(waiter.give);
    releaseWaiterReservations(self, entry.waiters.items.len);
    entry.waiters.deinit(self.allocator);
    entry.plan.deinit(self.allocator);
    if (entry.exporter_locator) |locator| model.freePeerLocator(self.allocator, locator);
}

pub fn popRoute(routes: *u8) ?usize {
    if (routes.* == 0) return null;
    const index: usize = @ctz(routes.*);
    routes.* &= ~attempts.bit(index);
    return index;
}

pub fn releaseWaiterReservations(self: *Node, count_value: usize) void {
    const state = &self.redeems.dials;
    std.debug.assert(state.waiter_action_reservations >= count_value);
    state.waiter_action_reservations -= @intCast(count_value);
}

pub fn exporterDialed(self: *Node, pending: PendingId, route_index: usize, exporter_peer: PeerHandle) !bool {
    return exporterCompleted(self, pending, route_index, exporter_peer, .dialed);
}

pub fn exporterSelected(self: *Node, pending: PendingId, route_index: usize, exporter_peer: PeerHandle) !bool {
    return exporterCompleted(self, pending, route_index, exporter_peer, .selected);
}

pub fn exporterCompleted(
    self: *Node,
    pending: PendingId,
    route_index: usize,
    exporter_peer: PeerHandle,
    completion: ExporterCompletion,
) !bool {
    const pending_view = dialingRow(self, pending) orelse return false;
    if (route_index >= pending_view.plan.paths.len) return error.PeerIdentityMismatch;
    if (!pending_view.attempts.acceptsCompletion(route_index)) return false;
    const exporter = self.peer(exporter_peer) orelse return error.UnknownConnection;
    const authenticated_identity = if (demandedPartnerForPath(self, pending_view.plan, route_index)) |demanded|
        exporter.provesDurableName(demanded)
    else
        false;
    if (pending_view.plan.pathRequiresIdentity(route_index) and !authenticated_identity)
        return error.PeerIdentityMismatch;
    return exporterReady(self, pending, route_index, exporter_peer, completion == .selected, authenticated_identity);
}

pub fn exporterApplicationOwned(self: *Node, exporter_peer: PeerHandle) void {
    if (self.peers.getPtr(exporter_peer)) |slot| slot.provisional_exporter = false;
}

/// What `exporterReady` reserved before consuming the pending row, so that
/// every waiter becomes a tracked withdrawal or an explicit terminal failure.
const ReadyBatch = struct {
    losing_flights: u8,
    redeem_only: bool,
    cache_identity: bool,
    route_advice: ?*withdrawals.RouteAdvice,
};

fn exporterReady(
    self: *Node,
    pending_id: PendingId,
    route_index: usize,
    exporter_peer: PeerHandle,
    selected: bool,
    authenticated_identity: bool,
) !bool {
    const state = &self.redeems.dials;
    const pending_row = state.pending.getPtr(pending_id) orelse return false;
    const pending_ptr = switch (pending_row.*) {
        .dialing => |*dialing| dialing,
        .retiring => return false,
    };
    if (pending_ptr.cancel_requested) return false;
    const ready = try prepareReady(self, pending_ptr, route_index, exporter_peer, selected, authenticated_identity);

    var entry = pending_ptr.*;
    if (ready.losing_flights == 0)
        std.debug.assert(state.pending.remove(pending_id))
    else
        pending_row.* = .{ .retiring = ready.losing_flights };
    releaseWaiterReservations(self, entry.waiters.items.len);
    defer {
        for (entry.waiters.items) |waiter| self.allocator.free(waiter.give);
        entry.waiters.deinit(self.allocator);
    }
    std.debug.assert(state.by_identity.remove(entry.plan.identity));
    var cancel_routes = ready.losing_flights;
    while (popRoute(&cancel_routes)) |losing_route| actions.pushReserved(self, .{
        .cancel_dial = .{
            .pending = pending_id,
            .route_index = losing_route,
        },
    });
    entry.plan.deinitPaths(self.allocator);
    if (entry.exporter_locator) |locator| {
        model.freePeerLocator(self.allocator, locator);
        entry.exporter_locator = null;
    }
    // `exporterCompleted` found the exporter live, and nothing since removed it.
    const slot = self.peers.getPtr(exporter_peer) orelse unreachable;
    if (ready.cache_identity) {
        exporter_cache.adopt(self, exporter_peer, slot, entry.plan.identity);
    } else {
        self.allocator.free(entry.plan.identity);
    }
    slot.provisional_exporter = ready.redeem_only;
    for (entry.waiters.items) |waiter| {
        withdrawals.begin(self, exporter_peer, waiter.dest, waiter.give, ready.route_advice) catch |err| switch (err) {
            error.OutOfMemory => actions.pushReserved(self, .{ .fail = .{
                .dest = redeem.failureDestination(waiter.dest),
                .reason = Node.FailureReason.borrowed((BreakCause{}).withWithdrawal(), "local allocation failure"),
            } }),
        };
    }
    withdrawals.finishRouteAdviceSetup(self, ready.route_advice);
    if (ready.redeem_only and slot.pending_withdraw_count == 0)
        actions.pushReserved(self, .{ .retire_exporter = exporter_peer });
    return true;
}

/// Preflight the whole batch before the pending row is consumed: the
/// identity cache slot, the withdrawal rows, the route advice, and one
/// action per waiter, losing flight, and redeem-only retirement.
fn prepareReady(
    self: *Node,
    pending_view: *const Dialing,
    route_index: usize,
    exporter_peer: PeerHandle,
    selected: bool,
    authenticated_identity: bool,
) !ReadyBatch {
    const state = &self.redeems.dials;
    const losing_flights = pending_view.attempts.losingFlights(route_index);
    const waiter_count = pending_view.waiters.items.len;
    const redeem_only = !pending_view.application_owned and !selected;
    // A session found by a peer's name must have proved that name. A route
    // whose designator names a key caches only on that proof, because hints
    // are outside the cached identity and a give chooses them. A primary
    // route whose designator names no key has only its address to prove,
    // and reaching it is that proof.
    const cache_identity = authenticated_identity or
        (pending_view.plan.source == .peer_locator and route_index == 0 and
            demandedPartnerForPath(self, pending_view.plan, 0) == null);
    // Route advice is scoped to this exact exporter session and becomes live
    // only after that session answers the authenticated withdrawal. A weak
    // carrier still cannot populate the durable-identity cache above, but it
    // may preserve the route that reached the capability for a later give.
    const retain_route_advice = pending_view.plan.source == .id and
        pending_view.exporter_locator != null and
        gift_recipe.needsDiscovered(self, exporter_peer);
    const encoded_route_advice = if (retain_route_advice)
        try codec.signed.encodeLocatorRecord(self.allocator, pending_view.exporter_locator.?)
    else
        null;
    errdefer if (encoded_route_advice) |location| self.allocator.free(location);

    const batch_actions = waiter_count + @intFromBool(redeem_only) + @popCount(losing_flights);
    if (cache_identity) try state.exporters.ensureUnusedCapacity(self.allocator, 1);
    const route_advice = if (retain_route_advice)
        try withdrawals.createEmptyRouteAdvice(self)
    else
        null;
    errdefer withdrawals.finishRouteAdviceSetup(self, route_advice);
    try self.redeems.withdrawals.rows.ensureUnusedCapacity(
        self.allocator,
        std.math.cast(u32, waiter_count) orelse return error.OutOfMemory,
    );
    try actions.reserve(self, batch_actions);
    if (route_advice) |advice| advice.location = encoded_route_advice.?;
    return .{
        .losing_flights = losing_flights,
        .redeem_only = redeem_only,
        .cache_identity = cache_identity,
        .route_advice = route_advice,
    };
}

/// Claim a queued redeem-only exporter retirement at execution time.
pub fn claimExporterRetirement(self: *Node, exporter_peer: PeerHandle) bool {
    const slot = self.peers.getPtr(exporter_peer) orelse return false;
    if (!slot.provisional_exporter or slot.pending_withdraw_count != 0) return false;
    slot.provisional_exporter = false;
    exporter_cache.evictPeer(self, exporter_peer);
    return true;
}

/// Report one route failure. Strong identity routes keep a bounded race window
/// full. Weak fallbacks remain serial. Every waiter settles only after the last
/// eligible route fails.
pub fn failed(self: *Node, pending: PendingId, route_index: usize, failure: RouteFailure, detail: []const u8) !Failure {
    const state = &self.redeems.dials;
    const pending_view = issuedRoute(self, pending, route_index) orelse return .stale;
    const waiter_count = pending_view.waiters.items.len;

    const next: attempts.AfterFailure = switch (pending_view.attempts.previewAfterFailure(pending_view.plan, route_index)) {
        .queue => |next_index| if (!pending_view.abandoned())
            .{ .queue = next_index }
        else if (pending_view.attempts.in_flight & ~attempts.bit(route_index) != 0)
            .waiting
        else
            .exhausted,
        .waiting => .waiting,
        .exhausted => .exhausted,
    };
    switch (next) {
        .queue => try actions.reserve(self, 1),
        .waiting, .exhausted => {},
    }
    pending_view.attempts.commitFailure(route_index);
    pending_view.all_transports_unavailable = pending_view.all_transports_unavailable and failure == .transport_unavailable;
    switch (next) {
        .queue => |next_index| {
            pending_view.attempts.markScheduled(next_index);
            actions.pushReserved(self, .{ .dial = .{
                .pending = pending,
                .route_index = next_index,
            } });
            return .retry;
        },
        .waiting => return .waiting,
        .exhausted => {},
    }

    const terminal: RouteFailure = if (pending_view.all_transports_unavailable) .transport_unavailable else .peer_unreachable;
    const cause = terminal.cause();
    const message = (Broken{ .detail = detail, .cause = cause }).bounded().detail;
    // Preserve transport detail when memory permits. Held action seats still
    // settle the complete batch with the bare name under allocator pressure.
    const owned_reasons: ?[][]u8 = stage_reasons: {
        if (waiter_count == 0) break :stage_reasons null;
        // tolerant: without the reason table every waiter settles with the bare name below, and only the transport detail is lost.
        const reasons = self.allocator.alloc([]u8, waiter_count) catch
            break :stage_reasons null;
        var initialized: usize = 0;
        while (initialized < reasons.len) : (initialized += 1) {
            reasons[initialized] = self.allocator.dupe(u8, message) catch {
                for (reasons[0..initialized]) |owned| self.allocator.free(owned);
                self.allocator.free(reasons);
                break :stage_reasons null;
            };
        }
        break :stage_reasons reasons;
    };
    defer if (owned_reasons) |reasons| self.allocator.free(reasons);

    // The row was found above and nothing since removed it.
    const removed = (state.pending.fetchRemove(pending) orelse unreachable).value;
    var entry = removed.dialing;
    defer freeDialing(self, &entry);
    std.debug.assert(state.by_identity.remove(entry.plan.identity));
    for (entry.waiters.items, 0..) |waiter, index| {
        const failure_reason: Node.FailureReason = if (owned_reasons) |reasons|
            .owned(cause, reasons[index])
        else
            .borrowed(cause, "");
        actions.pushReserved(self, .{ .fail = .{
            .dest = redeem.failureDestination(waiter.dest),
            .reason = failure_reason,
        } });
    }
    return .{ .exhausted = cause };
}
