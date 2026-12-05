//! The select-or-dial decision (ADR-0007), prepared without effects and then
//! committed. Preparation chooses where a sturdyref's fetch runs: this Host's
//! own publications, a live session, or a staged dial. When a dial or session
//! already in flight must settle first, it names that blocker instead, and a
//! caller can wait for exactly it before deciding again.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const enliven_mod = @import("../enliven.zig");
const identity = @import("identity.zig");
const observation = @import("observation.zig");
const publication_lookup = @import("../publication_lookup.zig");
const session_directory = @import("../sessions/directory.zig");
const vows_mod = @import("../vows.zig");
const WorkAdmission = @import("../host/admission.zig").WorkAdmission;

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;
const Enliven = observation.Enliven;
const Recipient = observation.Recipient;
const ParkedEnliven = enliven_mod.ParkedEnliven;
const PreparedStage = engine.Node.PreparedStage;

/// What a decision waits on before it can run again.
pub const Blocked = union(enum) {
    /// The ticket that serves this identity under another plan.
    dial: engine.Node.PendingId,
    /// A session the decision must wait on, with the state it was seen in.
    session: struct { peer: engine.PeerHandle, phase: HostSession.LifecyclePhase, open: bool },

    fn on(session: *const HostSession) Blocked {
        return .{ .session = .{
            .peer = session.peer_handle,
            .phase = session.lifecyclePhase(),
            .open = session.sessionOpen(),
        } };
    }

    /// The refusal a caller that does not wait receives. It commits nothing.
    pub fn refusal(self: Blocked) error{ ConflictingDialPlan, HandshakeIncomplete } {
        return switch (self) {
            .dial => error.ConflictingDialPlan,
            .session => error.HandshakeIncomplete,
        };
    }
};

/// One select-or-dial decision. It borrows the caller's sturdyref and holds
/// at most a prepared dial plan. Commit or deinit it before the Host runs
/// again: a pump can change every fact the decision read.
pub const PreparedEnliven = struct {
    host: *Host,
    /// Owns the observation `commit` creates.
    allocator: std.mem.Allocator,
    sturdyref: model.SturdyRef,
    admission: WorkAdmission,
    route: union(enum) {
        /// The sturdyref names this Host's own publication.
        local,
        session: struct { session: *HostSession, exporter: enliven_mod.Exporter },
        stage: PreparedStage,
        blocked: Blocked,
    },

    /// The live session the fetch would run over, before anything commits.
    /// A staged dial selects its session later.
    pub fn selectedSession(self: *const PreparedEnliven) ?*HostSession {
        return switch (self.route) {
            .session => |selected| selected.session,
            .local, .stage, .blocked => null,
        };
    }

    pub fn blocker(self: *const PreparedEnliven) ?Blocked {
        return switch (self.route) {
            .blocked => |blocked| blocked,
            .local, .session, .stage => null,
        };
    }

    /// Commit to an owned observation. A blocked decision refuses as
    /// `ConflictingDialPlan` or `HandshakeIncomplete` and commits nothing.
    pub fn commit(self: *PreparedEnliven) !*Enliven {
        const owned = try self.allocator.create(Enliven);
        errdefer self.allocator.destroy(owned);
        owned.* = .{ .host = self.host, .allocator = self.allocator };
        _ = try self.commitTo(.{ .observed = owned });
        return owned;
    }

    /// Commit with the outcome queued as a public action under the returned
    /// vow id.
    pub fn commitAction(self: *PreparedEnliven) !u64 {
        return self.commitTo(.action);
    }

    fn commitTo(self: *PreparedEnliven, recipient: Recipient) !u64 {
        const host = self.host;
        return switch (self.route) {
            .local => publication_lookup.resolveLocal(host, self.sturdyref.swissnum, recipient, self.admission),
            .session => |selected| (try enliven_mod.withRecipient(host, selected.session, self.sturdyref, selected.exporter, recipient, self.admission)).vow_id,
            .stage => |*stage| park(host, stage, self.sturdyref, recipient),
            .blocked => |blocked| return blocked.refusal(),
        };
    }

    pub fn deinit(self: *PreparedEnliven) void {
        if (self.route == .stage) self.route.stage.deinit();
    }
};

/// Decide where `sturdyref` would be fetched, with no effect. Peer policy is
/// `.checked`. The caller's allocator owns the observation a commit creates.
pub fn prepareEnlivenCapability(self: *Host, allocator: std.mem.Allocator, sturdyref: model.SturdyRef) !PreparedEnliven {
    return prepare(self, allocator, sturdyref, .application);
}

/// Whether the facts `blocker` waited on have changed, so a new decision can
/// differ: the dial stopped serving its identity, or the session left the
/// phase or open state it was seen in.
pub fn enlivenBlockerCleared(self: *const Host, blocker: Blocked) bool {
    return switch (blocker) {
        .dial => |ticket| !self.node.dialServesIdentity(ticket),
        .session => |seen| {
            const session = self.sessions.get(seen.peer) orelse return true;
            return session.lifecyclePhase() != seen.phase or session.sessionOpen() != seen.open;
        },
    };
}

/// Select a live address channel or a channel that proves the named key.
/// A proved key can reach the same peer over a different transport.
/// An opening dial remains relevant when neither is ready.
pub fn concreteEnlivenSession(self: *Host, peer: model.PeerLocator) HostError!?*HostSession {
    const dialed = self.dialedSessionFor(peer.transport, peer.designator);
    if ((try self.designatorScheme(peer.transport)) != .key) return dialed;
    if (dialed) |session| {
        const partner = session.served.port.peer;
        if (session.sessionOpen() and partner.provesDurableKey(peer.designator))
            return session;
    }
    const key = foundation.crypto.PeerKey.fromDesignator(peer.designator) orelse return dialed;
    if (identity.authenticatedSessionForKey(self, key)) |session| {
        if (session.sessionOpen()) return session;
    }
    return session_directory.authenticatedShadowedDial(self, peer) orelse dialed;
}

pub fn prepare(self: *Host, allocator: std.mem.Allocator, sturdyref: model.SturdyRef, admission: WorkAdmission) !PreparedEnliven {
    try self.refuseReentry();
    try admission.check(self);
    // Refuse an exhausted id space before staging a dial.
    _ = try vows_mod.peekVowId(self);
    return .{
        .host = self,
        .allocator = allocator,
        .sturdyref = sturdyref,
        .admission = admission,
        .route = try decide(self, sturdyref),
    };
}

fn decide(self: *Host, sturdyref: model.SturdyRef) !@FieldType(PreparedEnliven, "route") {
    const own_key = self.node.publicKey();
    var prepared = if (std.mem.eql(u8, sturdyref.peer.transport, model.transport.id)) id_route: {
        if (!identity.hostAcceptsRouteVocabulary(self)) return error.PeerIdentityMismatch;
        const demanded = engine.Node.validateIdRouteLocator(sturdyref.peer) catch
            return error.PeerIdentityMismatch;
        if (std.mem.eql(u8, &demanded.bytes, &own_key.bytes)) return .local;
        if (identity.authenticatedSessionForKey(self, demanded)) |session|
            return .{ .session = .{ .session = session, .exporter = .{ .session = .checked } } };
        var bundle = engine.Node.parseIdSturdyrefLocator(self.allocator, sturdyref.peer) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PeerIdentityMismatch,
        };
        var bundle_owned = true;
        defer if (bundle_owned) bundle.deinit(self.allocator);
        bundle_owned = false;
        break :id_route try self.node.prepareIdRouteBundle(bundle);
    } else concrete: {
        if ((try self.designatorScheme(sturdyref.peer.transport)) == .key) {
            const own_designator = own_key.toDesignator();
            if (std.mem.eql(u8, sturdyref.peer.designator, &own_designator)) return .local;
        }
        if (try concreteEnlivenSession(self, sturdyref.peer)) |session| {
            if (session.sessionOpen())
                return .{ .session = .{ .session = session, .exporter = .selected_exporter } };
            // A session still handshaking carries nothing yet, and a second
            // dial to its peer would race it. Whatever already serves the
            // locator takes the enliven, and nothing is staged without it.
            var existing = (try self.node.prepareExistingDialLocator(sturdyref.peer)) orelse
                return .{ .blocked = .on(session) };
            const blocked: ?Blocked = switch (existing.view()) {
                // The old exporter's shell can remain until its owner releases.
                .open => |peer_handle| if (self.sessions.get(peer_handle)) |exporter|
                    if (exporter.lifecyclePhase() != .active or !exporter.sessionOpen()) .on(exporter) else null
                else
                    .on(session),
                .pending => |ticket| if (!session_directory.dialOwnsOpening(self, ticket, sturdyref.peer)) .on(session) else null,
                .conflict => |ticket| .{ .dial = ticket },
                .fresh => unreachable,
            };
            if (blocked) |waits| {
                existing.deinit();
                return .{ .blocked = waits };
            }
            break :concrete existing;
        }
        break :concrete try self.node.prepareDialLocator(sturdyref.peer);
    };
    switch (prepared.view()) {
        .open => |peer_handle| {
            // The fetch runs over the cached exporter, so the staged plan is
            // not needed past this check.
            prepared.deinit();
            const session = self.sessions.get(peer_handle) orelse return HostError.SessionCondemned;
            // A finishing exporter keeps its cache entry until it terminates,
            // and the next decision dials fresh.
            if (session.lifecyclePhase() != .active or !session.sessionOpen())
                return .{ .blocked = .on(session) };
            return .{ .session = .{ .session = session, .exporter = .selected_exporter } };
        },
        .conflict => |ticket| {
            prepared.deinit();
            return .{ .blocked = .{ .dial = ticket } };
        },
        .pending => return .{ .stage = prepared },
        .fresh => {
            errdefer prepared.deinit();
            // A session open refuses a route beside a live session that
            // already reaches its partner, a finishing one included.
            if (try sessionRefusingFreshDial(self, &prepared)) |live| {
                prepared.deinit();
                return .{ .blocked = .on(live) };
            }
            return .{ .stage = prepared };
        },
    }
}

/// The live session beside which a session open would refuse one of the
/// routes this fresh dial opens first, or null when none would.
fn sessionRefusingFreshDial(self: *Host, prepared: *const PreparedStage) HostError!?*HostSession {
    var routes: [engine.Node.DialOpeningRoute.limit]engine.Node.DialOpeningRoute = undefined;
    for (prepared.openingRoutes(&routes)) |route| {
        const peer = route.locator;
        session_directory.refuseDuplicateDialForDemand(self, peer.transport, peer.designator, route.demand) catch |err| switch (err) {
            error.SessionPairExists => return session_directory.liveSessionForDial(self, peer.transport, peer.designator),
            else => |e| return e,
        };
    }
    return null;
}

/// Park under a pre-minted id. The sturdyref stays complete: route-bundle
/// validation is part of the later peer check, while the dial's selected
/// concrete path lives in the staged parts.
fn park(self: *Host, prepared: *PreparedStage, sturdyref: model.SturdyRef, recipient: Recipient) !u64 {
    const target = prepared.view();
    const joins_group = target == .pending and self.pending_enlivens.contains(target.pending);
    if (!joins_group) try self.pending_enlivens.ensureUnusedCapacity(self.allocator, 1);
    const node = try self.allocator.create(ParkedEnliven);
    errdefer self.allocator.destroy(node);
    const id = try vows_mod.peekVowId(self);
    if (recipient == .action) try self.pending_enliven_vows.ensureUnusedCapacity(self.allocator, 1);
    // One completion slot per parked enliven, reserved now, so the
    // continuation's settle can never fail to land.
    // This parked enliven's own settle, plus the dial action.
    try self.reserveActions(2);
    const peer = try model.clonePeerLocator(self.allocator, sturdyref.peer);
    errdefer model.freePeerLocator(self.allocator, peer);
    const swissnum = try self.allocator.dupe(u8, sturdyref.swissnum);
    errdefer self.allocator.free(swissnum);
    const ticket = (try prepared.commit()).pending;
    self.vow_ids.commit(id);
    node.* = .{
        .ticket = ticket,
        .row = .{
            .vow_id = id,
            .recipient = recipient,
            .sturdyref = .{
                .peer = peer,
                .swissnum = swissnum,
            },
        },
    };
    const group = self.pending_enlivens.getOrPutAssumeCapacity(ticket);
    if (!group.found_existing) group.value_ptr.* = .{};
    group.value_ptr.waiters.append(&node.link);
    if (recipient == .action) self.pending_enliven_vows.putAssumeCapacityNoClobber(id, node);
    self.pending_enliven_count += 1;
    recipient.park(node);
    return id;
}
