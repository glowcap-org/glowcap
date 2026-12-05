//! Sturdyref enlivenment for the byte-fed host core: turning a complete
//! sturdyref (ADR-0007) into a live capability, and the select-or-dial form
//! (ADR-0007) that stages a dial first when no session to the peer is open yet.
//!
//! Host owns parked rows, vows, and dial actions. Enlivenment selects its
//! completion recipient before admission: ordinary APIs queue public outcomes,
//! while `enlivenCapability` retains an owned result outside the action FIFO.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");
const actors = @import("actors");

const host_mod = @import("host.zig");
const host_action = @import("host/action.zig");
const host_pump = @import("host/pump.zig");
const session_directory = @import("sessions/directory.zig");
const sparse_index = @import("sparse_index.zig");
const vows_mod = @import("vows.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;
const PeerProvenance = host_mod.PeerProvenance;
const fetch_groups = @import("enliven/group.zig");
const identity = @import("enliven/identity.zig");
const observation = @import("enliven/observation.zig");
pub const parking = @import("enliven/parking.zig");
pub const Enliven = observation.Enliven;
const Recipient = observation.Recipient;
const host_admission = @import("host/admission.zig");
const WorkAdmission = host_admission.WorkAdmission;

pub const EnlivenPeerPolicy = identity.EnlivenPeerPolicy;

pub const EnlivenStart = struct {
    vow_id: u64,
    provenance: PeerProvenance,
};

/// One enliven parked before a session exists. The recipient either receives
/// a public action under the pre-minted vow ID or an owned completion. Host
/// owns the complete sturdyref bytes until continuation or cancellation.
pub const PendingEnliven = struct {
    vow_id: u64,
    sturdyref: model.SturdyRef,
    recipient: Recipient = .action,
};

/// One parked waiter's heap node. The Host allocates it when the waiter parks
/// and frees it when the waiter is served, released, or broken. Its address
/// is the waiter's handle: the vow index and an observation name it directly.
pub const ParkedEnliven = struct {
    row: PendingEnliven,
    /// The group that holds this node, so a release can retire it.
    ticket: engine.Node.PendingId,
    link: std.DoublyLinkedList.Node = .{},

    fn of(link: *std.DoublyLinkedList.Node) *ParkedEnliven {
        return @alignCast(@fieldParentPtr("link", link));
    }
};

/// The waiters one dial ticket serves, in arrival order. The list holds only
/// waiting nodes, so its memory follows the live waiters.
pub const PendingEnlivenGroup = struct {
    waiters: std.DoublyLinkedList = .{},
    selected: ?engine.PeerHandle = null,
    next: ?engine.Node.PendingId = null,

    pub fn head(self: *const PendingEnlivenGroup) ?*ParkedEnliven {
        return if (self.waiters.first) |link| ParkedEnliven.of(link) else null;
    }

    pub fn popHead(self: *PendingEnlivenGroup) ?*ParkedEnliven {
        return if (self.waiters.popFirst()) |link| ParkedEnliven.of(link) else null;
    }

    /// Whether every waiter left, so the group retires.
    pub fn drained(self: *const PendingEnlivenGroup) bool {
        return self.waiters.first == null;
    }
};

pub const PendingEnlivenMap = std.AutoHashMapUnmanaged(engine.Node.PendingId, PendingEnlivenGroup);

pub const matchSturdyrefPeer = identity.matchSturdyrefPeer;

/// Enliven the complete sturdyref (ADR-0007), minting a host vow for the live
/// reference. A dedup-cache hit settles the vow before this returns, with its
/// completion already on the action queue. A fresh enliven rides
/// bootstrap-fetch, the host recording the enlivenment itself when the
/// resolution arrives, before the outcome is dispatched. Top-level: refused
/// from inside a callback.
pub fn enliven(self: *Host, session: *HostSession, sturdyref: model.SturdyRef) !u64 {
    return (try enlivenWithPolicy(self, session, sturdyref, .checked)).vow_id;
}

/// Parse and enliven a session-scoped canonical persistent sturdyref URI.
/// Durable authority is application data rather than a rendering of the live
/// session's negotiated profile. Adapters pass bytes and choose no parser.
pub fn enlivenSessionUri(self: *Host, session: *HostSession, uri: []const u8) !u64 {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    try self.admitSessionOperation(session);
    const sturdyref = try model.uri.parseSturdyref(self.allocator, uri);
    defer model.uri.freeSturdyref(self.allocator, sturdyref);
    return self.enliven(session, sturdyref);
}

/// Select-or-dial enlivenment for a byte-fed embedder (ADR-0007): enliven
/// `sturdyref` over a live dialed session to its peer, or stage a dial through
/// the ordinary `dial` action. Reporting a reached exporter starts or joins
/// its fetch. Reporting route exhaustion breaks the waiting vows. Both use
/// the node's pending-dial ticket space.
/// While a dialed session to that peer is still handshaking, the enliven uses
/// what already serves the locator: an open exporter, or a matching pending
/// dial that opened the handshaking session. It waits for the dial's report.
/// With neither it is refused as `HandshakeIncomplete`, because a second dial
/// would race that session. A cached exporter that is finishing refuses it
/// the same way until the session terminates. A pending dial to the peer
/// under other route advice refuses it as `ConflictingDialPlan`. Each refusal
/// commits nothing and clears when the handshake, the close, or the dial ends.
///
/// The returned vow id is minted before any session may exist, so a parked
/// outcome always arrives as that id's `settled` / `failed` action. `vowOn`
/// refuses a parked id (`NoSuchVow`) as it refuses an already-settled one. Peer
/// policy is `.checked`. The accepted-address escape hatch stays on the
/// session-scoped `enlivenWithPolicy`.
pub fn enlivenSelectOrDial(self: *Host, sturdyref: model.SturdyRef) !u64 {
    return selectOrDial(self, sturdyref, .action, .application);
}

/// An owned observation of checked enlivenment. Its result never enters the
/// embedder's action FIFO. The caller's allocator owns this operation. Destroy
/// it before Host destruction. Cancellation detaches observation synchronously.
pub fn enlivenCapability(self: *Host, allocator: std.mem.Allocator, sturdyref: model.SturdyRef) !*Enliven {
    return enlivenAdmitted(self, allocator, sturdyref, .application);
}

/// Internal shared constructor. Retained admission borrows a live parent only
/// until the ordinary parked row or session vow owns the committed work.
pub fn enlivenAdmitted(self: *Host, allocator: std.mem.Allocator, sturdyref: model.SturdyRef, admission: WorkAdmission) !*Enliven {
    try self.refuseReentry();
    try admission.check(self);
    const owned = try allocator.create(Enliven);
    errdefer allocator.destroy(owned);
    owned.* = .{ .host = self, .allocator = allocator };
    _ = try selectOrDial(self, sturdyref, .{ .observed = owned }, admission);
    return owned;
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
    if (authenticatedSessionForKey(self, key)) |session| {
        if (session.sessionOpen()) return session;
    }
    return session_directory.authenticatedShadowedDial(self, peer) orelse dialed;
}

fn selectOrDial(self: *Host, sturdyref: model.SturdyRef, recipient: Recipient, admission: WorkAdmission) !u64 {
    try self.refuseReentry();
    try admission.check(self);
    // Refuse an exhausted id space before staging a dial.
    _ = try vows_mod.peekVowId(self);
    const own_key = self.node.publicKey();
    var prepared = if (std.mem.eql(u8, sturdyref.peer.transport, model.transport.id)) id_route: {
        if (!hostAcceptsRouteVocabulary(self)) return error.PeerIdentityMismatch;
        const demanded = engine.Node.validateIdRouteLocator(sturdyref.peer) catch
            return error.PeerIdentityMismatch;
        if (std.mem.eql(u8, &demanded.bytes, &own_key.bytes))
            return @import("publication_lookup.zig").resolveLocal(self, sturdyref.swissnum, recipient, admission);
        if (authenticatedSessionForKey(self, demanded)) |session|
            return (try withRecipient(self, session, sturdyref, .{ .session = .checked }, recipient, admission)).vow_id;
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
            if (std.mem.eql(u8, sturdyref.peer.designator, &own_designator))
                return @import("publication_lookup.zig").resolveLocal(self, sturdyref.swissnum, recipient, admission);
        }
        if (try concreteEnlivenSession(self, sturdyref.peer)) |session| {
            if (session.sessionOpen())
                return (try withRecipient(self, session, sturdyref, .selected_exporter, recipient, admission)).vow_id;
            // A session still handshaking carries nothing yet, and a second
            // dial to its peer would race it. Whatever already serves the
            // locator takes the enliven, and nothing is staged without it.
            var existing = (try self.node.prepareExistingDialLocator(sturdyref.peer)) orelse
                return error.HandshakeIncomplete;
            errdefer existing.deinit();
            switch (existing.view()) {
                .open => |peer_handle| {
                    // The old exporter's shell can remain until its owner releases.
                    const exporter = self.sessions.get(peer_handle) orelse return error.HandshakeIncomplete;
                    if (exporter.lifecyclePhase() != .active or !exporter.sessionOpen())
                        return error.HandshakeIncomplete;
                },
                .pending => |ticket| if (!session_directory.dialOwnsOpening(self, ticket, sturdyref.peer))
                    return error.HandshakeIncomplete,
                .conflict => return error.ConflictingDialPlan,
                .fresh => unreachable,
            }
            break :concrete existing;
        }
        break :concrete try self.node.prepareDialLocator(sturdyref.peer);
    };
    defer prepared.deinit();
    const target = prepared.view();
    switch (target) {
        .open => |peer_handle| {
            const session = self.sessions.get(peer_handle) orelse return HostError.SessionCondemned;
            // A finishing exporter keeps its cache entry until it terminates,
            // and the next decision dials fresh.
            if (session.lifecyclePhase() != .active or !session.sessionOpen())
                return error.HandshakeIncomplete;
            return (try withRecipient(self, session, sturdyref, .selected_exporter, recipient, admission)).vow_id;
        },
        .conflict => return error.ConflictingDialPlan,
        .pending, .fresh => {
            // Park under a pre-minted id. The sturdyref stays complete:
            // route-bundle validation is part of the later peer check, while
            // the dial's selected concrete path lives in the staged parts.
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
        },
    }
}

/// Parse and select-or-dial a canonical persistent sturdyref URI. Durable
/// authority is application data rather than a rendering of a session or Host
/// preference. Alternate wire spellings use `enlivenUriForVersion` explicitly.
pub fn enlivenUri(self: *Host, uri: []const u8) !u64 {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    const sturdyref = try model.uri.parseSturdyref(self.allocator, uri);
    defer model.uri.freeSturdyref(self.allocator, sturdyref);
    return self.enlivenSelectOrDial(sturdyref);
}

/// Parse and select-or-dial a sturdyref URI under an explicit CapTP profile.
/// This is for authority received on a session whose settled profile may differ
/// from the Host preference. Route selection still belongs to this Host.
pub fn enlivenUriForVersion(
    self: *Host,
    captp_version: model.CaptpVersion,
    uri: []const u8,
) !u64 {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    const sturdyref = try model.uri.parseSturdyrefForProfile(self.allocator, captp_version, uri);
    defer model.uri.freeSturdyref(self.allocator, sturdyref);
    return self.enlivenSelectOrDial(sturdyref);
}

pub const authenticatedSessionForKey = identity.authenticatedSessionForKey;
const hostAcceptsRouteVocabulary = identity.hostAcceptsRouteVocabulary;

/// Remove one observer's parked node without canceling its Host-owned dial.
pub fn cancelParkedObservation(host: *Host, observer: *Enliven, node: *ParkedEnliven) void {
    std.debug.assert(node.row.recipient == .observed and node.row.recipient.observed == observer);
    removeParkedEnliven(host, node);
}

/// Release the public waiter before it acquires a session. The shared dial
/// still belongs to the Host and can serve any remaining waiters.
pub fn releaseParkedVow(host: *Host, id: u64) void {
    removeParkedEnliven(host, host.pending_enliven_vows.get(id) orelse return);
}

/// Unlink and free one waiting node, retiring a group it leaves empty.
fn removeParkedEnliven(host: *Host, node: *ParkedEnliven) void {
    const ticket = node.ticket;
    const group = host.pending_enlivens.getPtr(ticket) orelse unreachable;
    group.waiters.remove(&node.link);
    freeParkedEnliven(host, node);
    if (group.drained()) parking.removeGroup(host, ticket);
}

/// Free a node already unlinked from its group.
pub fn freeParkedEnliven(self: *Host, node: *ParkedEnliven) void {
    const parked = node.row;
    if (parked.recipient == .action) {
        std.debug.assert(self.pending_enliven_vows.remove(parked.vow_id));
        if (self.pending_enliven_vows.count() == 0) sparse_index.settleEmptied(&self.pending_enliven_vows, self.allocator);
    }
    self.pending_enliven_count -= 1;
    model.uri.freeSturdyref(self.allocator, parked.sturdyref);
    self.allocator.destroy(node);
}

/// Settle a parked enliven's vow broken. The message must be host-owned by the
/// action contract. A failed retain uses the action layer's static allocation
/// diagnostic rather than losing either the settle or its reason category.
pub fn failParkedEnliven(
    self: *Host,
    parked: PendingEnliven,
    session_peer: ?engine.PeerHandle,
    failure: host_action.VowFailure,
    reason: engine.Broken,
    zig_dial_error: ?anyerror,
) void {
    if (parked.recipient == .observed) {
        parked.recipient.observed.failWithZigError(failure, reason, zig_dial_error);
        return;
    }
    const retained = host_action.retainFailureMessage(self.allocator, reason.detail);
    self.actions.pushReserved(.{ .failed = .{
        .peer_handle = session_peer,
        .vow_id = parked.vow_id,
        .failure = failure,
        .message = retained,
        .cause = reason.cause.withFetch(),
    } });
}

/// Run one parked enliven against the session its ticket opened, settling
/// the pre-minted vow on every path: the dedup-cache hit settles now, a
/// wire-riding fetch bridges the parked id onto its answer. A temporary
/// waterline refusal keeps the row for the next outbound drain.
pub fn continueParkedEnliven(
    self: *Host,
    session: *HostSession,
    parked: PendingEnliven,
) bool {
    // The winning route belongs to the dial plan. Each parked reference must
    // still prove its own peer before sending its swiss name.
    const provenance = identity.matchSelectedExporter(self, session, parked.sturdyref) catch |err| {
        const reason: engine.Broken = switch (err) {
            error.PeerIdentityMismatch, error.PeerIdentityUnverified => .{ .detail = "", .cause = engine.BreakCause.local(.identity_unverified) },
            else => engine.Broken.unnamed(@errorName(err)),
        };
        failParkedEnliven(self, parked, session.peer_handle, .broken, reason, null);
        return true;
    };
    host_admission.admitSessionContinuation(self, session) catch |err| {
        failParkedEnliven(self, parked, session.peer_handle, .broken, engine.Broken.unnamed(@errorName(err)), null);
        return true;
    };
    if (session.outboundPressured() and session.served.queuedOutboundBytes() != 0) return false;
    const progress = admitSturdyrefFetch(self, session, parked.sturdyref, parked.vow_id, parked.recipient, provenance) catch |err| {
        if (err == error.OutboundBackpressure and session.served.queuedOutboundBytes() != 0)
            return false;
        failParkedEnliven(self, parked, session.peer_handle, .broken, engine.Broken.unnamed(@errorName(err)), null);
        return true;
    };
    if (progress == .sent) host_pump.markDirty(self, session.peer_handle);
    return true;
}

/// Cancel every select-or-dial operation that has not reached a session. Each
/// pre-minted vow already reserved one completion seat, so cancellation cannot
/// strand an outcome under allocator pressure.
pub fn cancelParkedEnlivens(self: *Host, reason: []const u8) void {
    var groups = self.pending_enlivens.valueIterator();
    while (groups.next()) |group| parking.breakGroup(self, group, .closed, engine.Broken.unnamed(reason), null);
    self.pending_enlivens.clearRetainingCapacity();
    var peers = self.pending_enliven_sessions.keyIterator();
    while (peers.next()) |peer| self.sessions.get(peer.*).?.flow.enliven = .idle;
    self.pending_enliven_sessions.clearRetainingCapacity();
}

pub fn deinitParkedEnlivens(self: *Host) void {
    var groups = self.pending_enlivens.valueIterator();
    while (groups.next()) |group| {
        while (group.popHead()) |node| freeParkedEnliven(self, node);
    }
    self.pending_enlivens.deinit(self.allocator);
    self.pending_enliven_sessions.deinit(self.allocator);
    std.debug.assert(self.pending_enliven_vows.count() == 0);
    self.pending_enliven_vows.deinit(self.allocator);
    std.debug.assert(self.enliven_groups.count() == 0);
    self.enliven_groups.deinit(self.allocator);
}

/// Low-level accepted-TCP escape hatch. The result reports whether a durable
/// identity was authenticated, the locator was selected as this side's dial
/// target, or the locator remains only a partner assertion. No caller can
/// silently collapse those cases.
pub fn enlivenWithPolicy(
    self: *Host,
    session: *HostSession,
    sturdyref: model.SturdyRef,
    policy: EnlivenPeerPolicy,
) !EnlivenStart {
    return withRecipient(self, session, sturdyref, .{ .session = policy }, .action, .application);
}

const Exporter = union(enum) {
    session: EnlivenPeerPolicy,
    selected_exporter,
};

fn withRecipient(self: *Host, session: *HostSession, sturdyref: model.SturdyRef, exporter: Exporter, recipient: Recipient, admission: WorkAdmission) !EnlivenStart {
    try self.refuseReentry();
    try admission.check(self);
    try self.admitSessionOperation(session);
    const provenance = switch (exporter) {
        .session => |policy| try matchSturdyrefPeer(self, session, sturdyref, policy),
        .selected_exporter => try identity.matchSelectedExporter(self, session, sturdyref),
    };
    // Admission precedes `prepareEnliven`: its fresh arm records the in-flight
    // marker and retains bootstrap authority, so refusing afterward would need
    // a protocol rollback. Cache hits are cheap but remain retryable under the
    // same application-verb contract rather than duplicating the core's dedup
    // decision at this adapter layer.
    try self.checkOutboundAdmission(session);
    // The peer check above fixes the namespace before this session-local
    // swiss cache is consulted or any bootstrap fetch can be emitted.
    const id = try vows_mod.peekVowId(self);
    const progress = try admitSturdyrefFetch(self, session, sturdyref, id, recipient, provenance);
    self.vow_ids.commit(id);
    self.node.exporterApplicationOwned(session.peer_handle);
    switch (progress) {
        .cached => host_pump.finishCommittedWork(self, session),
        .following, .sent => host_pump.finishCommittedVow(self, session),
    }
    return .{ .vow_id = id, .provenance = provenance };
}

/// The caller owns public ID advancement and progress. This boundary owns all
/// remote fetch admission, including rollback of an unsent fresh swissnum.
/// Following an existing producer emits nothing, unlike a fresh send.
const RemoteFetchProgress = enum { cached, following, sent };

fn admitSturdyrefFetch(self: *Host, session: *HostSession, sturdyref: model.SturdyRef, id: u64, recipient: Recipient, provenance: PeerProvenance) !RemoteFetchProgress {
    // Prepare the verified route advice for later gives. A refused fetch
    // leaves the session's previous advice in place.
    const location = try self.node.prepareDiscoveredExporterLocation(session.peer_handle, sturdyref.peer);
    errdefer self.allocator.free(location);
    const progress = try admitRemoteFetch(self, session, sturdyref.swissnum, id, recipient, provenance);
    self.node.installDiscoveredExporterLocation(session.peer_handle, location);
    return progress;
}

fn admitRemoteFetch(self: *Host, session: *HostSession, swissnum: []const u8, id: u64, recipient: Recipient, provenance: PeerProvenance) !RemoteFetchProgress {
    const peer = session.served.port.peer;
    const reservation = try fetch_groups.reserve(self, session, id, recipient, provenance);
    var reservation_live = true;
    defer if (reservation_live) fetch_groups.cancel(self, session, reservation);
    const start = try engine.sturdyref.prepareEnliven(peer.allocator, &peer.session_state, swissnum);
    switch (start) {
        .cached => |reference| {
            fetch_groups.cancel(self, session, reservation);
            reservation_live = false;
            recipient.cached(self, session, id, reference, provenance);
            return .cached;
        },
        .in_flight => |answer| {
            if (!fetch_groups.hasProducer(self, session, answer)) return error.AlreadyListening;
            _ = fetch_groups.commit(self, session, answer, reservation);
            reservation_live = false;
            return .following;
        },
        .fresh => |prepared| {
            peer.sendPreparedFetch(prepared) catch |err| {
                peer.finishPendingEnliven(swissnum);
                return err;
            };
            _ = fetch_groups.commit(self, session, prepared.answer, reservation);
            reservation_live = false;
            return .sent;
        },
    }
}
