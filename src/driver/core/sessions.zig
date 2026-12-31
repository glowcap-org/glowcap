//! Session lifecycle for the byte-fed host core: minting a node-registered
//! CapTP session shell, the dialed and accepted open paths over it, the
//! directories that find a live session again (by dialed designator, partner
//! key, or durable peer identity), and the one teardown funnel every release,
//! condemnation, and failed open goes through.
//!
//! One of `host.zig`'s responsibilities.
//! The `Host` owns the state (the session map, the side indexes, the
//! seed counter) and presents `openDialedLocator`,
//! `openAcceptedAdvertised`, `releaseSession`, and their siblings as its own
//! verbs through decl aliases, so a caller reads one `Host` surface.

const std = @import("std");

const model = @import("model");
const engine = @import("engine");
const actors = @import("actors");

const host_mod = @import("host.zig");
const host_close = @import("host/close.zig");
const host_pump = @import("host/pump.zig");
const host_memory = @import("host/memory.zig");
const host_transports = @import("host/transports.zig");
const dial_plan = @import("dial_plan.zig");
const capability_promise = @import("capability_promise.zig");
const publication = @import("sessions/publication.zig");
const served_mod = @import("served.zig");
const directory = @import("sessions/directory.zig");
const secrets = @import("sessions/secrets.zig");
const vow_release = @import("vows/release.zig");
const handoff_mod = @import("handoff.zig");
const interception = @import("host/interception.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;
const SessionReleaseError = host_mod.SessionReleaseError;
const Served = served_mod.Served;
const crypto = @import("crypto");
const sealed = @import("sealed");
/// Who owns the peer a session shell is minted over: the node mints its own,
/// or the embedder pins one at a stable address and the node only routes
/// through it (`engine.Node.registerPeerOver`), never freeing it.
const PeerSource = union(enum) { mint: void, over: *engine.Peer };

/// Mint the dialing half of a session to the peer `locator` names:
/// index the dial target, register the session
/// on the node, and sign and encode `op:start-session` with this session's key,
/// carrying this node's selected acceptable location. The hello
/// is encoded before this returns. The embedder drains it with `takeOutbound`
/// (a flush action is queued) and drives the handshake byte-fed. URI holders
/// parse first (`model.uri.parsePeer`), the same spine as
/// `glowcap_host_session_open_dialed_locator`. The locator is borrowed for
/// the call. The loop-fed bridge adopts with `openDialedOver` after
/// `Loop.dialLocator` completes. This path mints the peer.
pub fn openDialedLocator(self: *Host, locator: model.PeerLocator) !*HostSession {
    // Knowledge is recorded whenever the handed form carries it, whatever
    // this host's own profile: a baseline hello stamps nothing regardless,
    // and the give path still wants to know a partner is glowcap (ADR-0042).
    const knows = engine.Peer.dialedLocatorIdentifiesGlowcap(locator);
    return openDialedKnowing(self, .mint, locator.transport, locator.designator, knows);
}

/// Realize one dial effect the core admitted before its current close barrier.
/// The ticket, not an adapter-side lifecycle exception, is the authority that
/// permits minting its session while Host finish is sealed. A terminating or
/// closed Host refuses with `HostClosing`, because its close already cancels
/// every route. Null means the route is not running or already has its
/// opening session.
pub fn openPendingDial(self: *Host, ticket: engine.Node.PendingId, route_index: usize) !?*HostSession {
    return openPendingDialFrom(self, .mint, ticket, route_index);
}

fn openPendingDialFrom(self: *Host, source: PeerSource, ticket: engine.Node.PendingId, route_index: usize) !?*HostSession {
    try self.refuseReentry();
    if (!self.lifecyclePhase().serving()) return error.HostClosing;
    const view = self.node.pendingDialForOpen(ticket, route_index) orelse return null;
    return try openDialedDefaulted(self, source, view.locator, view);
}

/// `openDialedLocator` after retaining this Host's dial default for the
/// locator's transport (`Host.ensureAdvertisedLocator`), as one verb: a
/// refused open takes back the route and selection the default added, so a
/// retry meets the catalog the caller left.
pub fn openDialedEnsuringLocator(self: *Host, locator: model.PeerLocator) !*HostSession {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    return openDialedDefaulted(self, .mint, locator, null);
}

fn openDialedDefaulted(self: *Host, source: PeerSource, locator: model.PeerLocator, pending: ?engine.Node.PendingDialView) !*HostSession {
    const baseline: host_transports.AdvertisedBaseline = .capture(self, locator.transport);
    if (!baseline.had_selection or !baseline.had_transport)
        try host_transports.ensureDialAdvertisedLocator(self, locator.transport);
    errdefer baseline.restore(self);
    const knows = engine.Peer.dialedLocatorIdentifiesGlowcap(locator);
    return openDialedCommitted(self, source, locator.transport, locator.designator, knows, pending);
}

/// `openDialedLocator` over a peer the embedder owns and pins at a stable
/// address. The wiring is identical (dial target registration, the
/// initiator hello carrying the Node-owned acceptable location, and the key-scheme
/// dial's demand on the partner, `engine.Peer.demandPartnerName`) except for
/// ownership.
/// The node routes through the adopted peer but never frees it: the
/// embedder frees the peer itself, only after `releaseSession`. This is the
/// completion loop's dialed adoption seam, the dial half of
/// `openAcceptedAdvertisedOver` (ADR-0018 loop-side dial executor).
pub fn openDialedOver(
    self: *Host,
    peer: *engine.Peer,
    locator: model.PeerLocator,
) !*HostSession {
    const knows = engine.Peer.dialedLocatorIdentifiesGlowcap(locator);
    return openDialedKnowing(self, .{ .over = peer }, locator.transport, locator.designator, knows);
}

pub fn openDialedOverPending(
    self: *Host,
    peer: *engine.Peer,
    ticket: engine.Node.PendingId,
    route_index: usize,
) !*HostSession {
    return (try openPendingDialFrom(self, .{ .over = peer }, ticket, route_index)) orelse
        error.HandshakeIncomplete;
}

/// Shared dialed-open core: `openDialedLocator` mints a node-owned peer.
/// `openDialedOver` adopts an embedder-owned one. Everything else is one
/// path (crossed-hellos, role, keyed pin, hello), so the two entry
/// points cannot drift.
fn openDialedKnowing(
    self: *Host,
    source: PeerSource,
    transport: []const u8,
    partner_designator: []const u8,
    partner_known_glowcap: bool,
) !*HostSession {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    return openDialedCommitted(self, source, transport, partner_designator, partner_known_glowcap, null);
}

fn openDialedCommitted(
    self: *Host,
    source: PeerSource,
    transport: []const u8,
    partner_designator: []const u8,
    partner_known_glowcap: bool,
    pending: ?engine.Node.PendingDialView,
) !*HostSession {
    const advertised = try requireAcceptableLocator(self);
    // The dial's own admission before anything is minted, so a refusal here
    // has nothing to unwind.
    const admission = try dial_plan.admitDial(try self.transportProfile(transport), partner_designator);
    const demanded_partner = if (pending) |view| view.demanded_partner else null;
    try directory.refuseDuplicateDialForDemand(self, transport, partner_designator, demanded_partner);
    // The designator is borrowed all the way to `mintShell`, which dupes it
    // into the shell. One owner from birth: `freeSessionShell` is the only
    // free, so a refusal below can unwind the mint without this frame
    // holding an obligation to discharge as well.
    const session = try mint(self, source, .{ .dialed = partner_designator }, transport);
    // Before the hello: the stamp reads this when it assembles the signed
    // location (ADR-0042).
    if (partner_known_glowcap) session.served.port.peer.noteKnownGlowcapPartner();
    if (admission.sealed_channel) {
        attachSealedChannel(self, session, .initiator) catch |err| {
            failOpen(self, session);
            return err;
        };
    }
    // The dial's own demand, before the hello. The shared open tail's
    // `errdefer failOpen` covers hello failures.
    if (admission.demanded) |expected|
        session.served.port.peer.demandPartnerName(expected);
    if (demanded_partner) |name|
        session.served.port.peer.demandPartnerName(name);

    return helloAndEnroll(self, session, advertised, pending);
}

/// `openAcceptedAdvertised` after `ensureAcceptAdvertisedLocator`, as one
/// verb: a refused open takes back the route and selection the ensure added.
pub fn openAcceptedEnsuringLocator(
    self: *Host,
    scheme: model.transport.DesignatorScheme,
    server_designator: []const u8,
    accepted_local_addr: []const u8,
    transport: []const u8,
) !*HostSession {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    const baseline: host_transports.AdvertisedBaseline = .capture(self, transport);
    try host_transports.ensureAcceptAdvertisedLocator(self, scheme, server_designator, accepted_local_addr, transport);
    errdefer baseline.restore(self);
    return openAccepted(self, .mint, transport);
}

/// Mint the accepting half of a session using this node's selected acceptable
/// location, which may use another transport (ADR-0028).
pub fn openAcceptedAdvertised(self: *Host, transport: []const u8) !*HostSession {
    return openAccepted(self, .mint, transport);
}

/// `openAcceptedAdvertised` over an embedder-owned, pinned peer. The node
/// routes through the peer but never frees it.
pub fn openAcceptedAdvertisedOver(self: *Host, peer: *engine.Peer, transport: []const u8) !*HostSession {
    return openAccepted(self, .{ .over = peer }, transport);
}

fn openAccepted(self: *Host, source: PeerSource, transport: []const u8) !*HostSession {
    try self.refuseReentry();
    try self.admitApplicationOperation();
    const advertised = try requireAcceptableLocator(self);
    const profile = try self.transportProfile(transport);
    if (profile.dial_shape == .route_bundle) return error.UnknownTransport;
    const session = try mint(self, source, .accepted, transport);
    if (profile.sealed_channel) {
        attachSealedChannel(self, session, .responder) catch |err| {
            failOpen(self, session);
            return err;
        };
    }
    return acceptedHelloAndEnroll(self, session, advertised);
}

/// Box the sealed byte channel onto a freshly minted shell (ADR-0041): derive
/// the handshake's seeds from this session's unique signing seed, each under
/// its own KDF domain, lend the Host's sealed identity to the handshake, and
/// start the role's half. The dialing side reads the responder's name off the
/// shell's own dialed designator, and the Peer borrows that name from the
/// channel as its sealed demand, so the chokepoint weighs the partner's claim
/// against what was dialed. The caller unwinds a refusal with `failOpen`. The
/// shell frees the channel in `freeSessionShell`.
fn attachSealedChannel(self: *Host, session: *HostSession, role: enum { initiator, responder }) !void {
    var seeds: sealed.Seeds = .{
        .ephemeral = secrets.noiseEphemeralSeed(session.session_seed),
        .kem = secrets.noiseKemSeed(session.session_seed),
        .proof = secrets.noiseProofSeed(session.session_seed),
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&seeds));
    const identity = try secrets.sealedIdentity(self);
    const channel = try self.allocator.create(sealed.SealedChannel);
    errdefer self.allocator.destroy(channel);
    channel.* = switch (role) {
        .initiator => blk: {
            const remote = crypto.HybridPeerKey.fromDesignator(session.dialedDesignator().?) orelse
                return error.InvalidAddress;
            break :blk sealed.SealedChannel.initInitiator(
                self.allocator,
                identity,
                remote,
                &seeds,
                session.transportName(),
            ) catch |err| switch (err) {
                // A designator whose key is degenerate for Diffie-Hellman
                // names a peer no handshake can reach: an undialable address.
                error.InvalidRemoteKey, error.IdentityElement => return error.InvalidAddress,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.SealedChannelFailed,
            };
        },
        .responder => sealed.SealedChannel.initResponder(
            self.allocator,
            identity,
            &seeds,
            session.transportName(),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SealedChannelFailed,
        },
    };
    session.sealed = channel;
    if (role == .initiator) session.served.port.peer.demandSealedPartner(channel.remoteName().?);
}

// ── Session directories (`sessions/directory.zig`) ──────────────────────────
// Finding a live session again (by dialed target, proved durable peer, or
// side index), plus the duplicate refusals and index upkeep those lookups
// power. `sessions/directory.zig` owns the bodies.
pub const liveSessionForDial = directory.liveSessionForDial;
pub const refuseDuplicatePartnerKey = directory.refuseDuplicatePartnerKey;
pub const DuplicatePartnerError = directory.DuplicatePartnerError;
pub const unindexSession = directory.unindexSession;
pub const liveIndexedSession = directory.liveIndexedSession;
pub const dialedSessionFor = directory.dialedSessionFor;
const target = directory.target;
const wireHashSalt = secrets.wireHashSalt;

fn resolveSessionSecret(ctx: ?*anyopaque, peer_handle: engine.PeerHandle) ?crypto.SecretKey {
    const self: *Host = @ptrCast(@alignCast(ctx orelse return null));
    const session = self.sessions.get(peer_handle) orelse return null;
    if (session.isTerminating() or !session.sessionOpen()) return null;
    return session.sessionSecret();
}

/// Refuse a durable identity this host does not own. `profile` is a key
/// transport's, and it decides the name's form. Byte shape alone carries no
/// such authority.
pub fn refuseUnheldIdentity(
    self: *Host,
    profile: model.transport.Metadata,
    designator: []const u8,
) (std.mem.Allocator.Error || error{UnheldIdentity})!void {
    const claimed = profile.durableName(designator) orelse return error.UnheldIdentity;
    if (!try ownsDurableName(self, claimed)) return error.UnheldIdentity;
}

/// Whether `name` is this Host's own. A name with a fingerprint is held to
/// the Host's full sealed name (ADR-0082), which makes the sealed identity
/// the first time one is asked about.
pub fn ownsDurableName(self: *Host, name: crypto.DurableName) std.mem.Allocator.Error!bool {
    if (!name.ed25519.eql(self.node.publicKey())) return false;
    if (name.ml_dsa_fingerprint == null) return true;
    return (try secrets.sealedIdentity(self)).key.name().eql(name);
}

fn requireAcceptableLocator(self: *const Host) HostError!model.PeerLocator {
    return self.node.acceptableLocator() orelse
        HostError.MissingAdvertisedLocator;
}

/// Pump a session this open just enrolled. Its hello passes the waterline, so
/// outbound pressure the pump reports belongs to another session and is no
/// failure of this open. Memory pressure still unwinds it.
fn pumpOpened(self: *Host, session: *HostSession) !void {
    host_pump.dirtyThenPump(self, session.peer_handle) catch |err| switch (err) {
        // tolerant: the pressured session stays dirty and the next drain runs it.
        error.OutboundBackpressure => {},
        else => return err,
    };
}

/// Sign exactly one Node-owned locator snapshot, then enroll and pump the
/// session. `errdefer failOpen` unwinds a failed hello.
fn helloAndEnroll(self: *Host, session: *HostSession, advertised: model.PeerLocator, pending: ?engine.Node.PendingDialView) !*HostSession {
    errdefer failOpen(self, session);
    {
        var secret = session.sessionSecret();
        defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
        try session.served.port.peer.sendKeyedStartSessionAdvertised(advertised, secret);
    }
    // The executor still borrows the issued route. Encode only this session's
    // hello and leave other Host work to the next drain.
    if (pending != null) try session.served.port.peer.stepToIdle();
    enroll(self, session);
    if (pending) |view| {
        self.node.recordDialOpening(view.route, session.peer_handle);
        host_pump.markDirty(self, session.peer_handle);
    } else {
        try pumpOpened(self, session);
    }
    return session;
}

/// The accepted-open tail. On onion alone, an acceptor configured for an
/// upgraded profile defers its hello until the initiator's arrives, because
/// only that hello can say whether the partner is glowcap and therefore
/// which preference ours may state (ADR-0042). The before-serve hook
/// answers it (`interception.hostBeforeServe`). A default-profile acceptor gains
/// nothing from waiting: its answer is bare either way, so it keeps the
/// eager hello, and every other transport says hello at accept as
/// the dial side does.
fn acceptedHelloAndEnroll(self: *Host, session: *HostSession, advertised: model.PeerLocator) !*HostSession {
    if (std.mem.eql(u8, session.transportName(), model.transport.onion) and
        session.served.port.peer.session_state.statesUpgradedProfile())
    {
        errdefer failOpen(self, session);
        enroll(self, session);
        try pumpOpened(self, session);
        return session;
    }
    return helloAndEnroll(self, session, advertised, null);
}

/// Release one session: break its still-parked far vows (their
/// resolutions can never arrive), retire it from the node (whose
/// fail-closed sweep queues the fail actions that break *sibling*
/// sessions' answers), and free the shell. The sibling fails fire
/// inside this call, through the same pump every verb ends with. That pump
/// also runs other queued behavior, and a behavior can still name `session`,
/// because its caller learns the handle is dead only when this returns. So the
/// shell and its Peer are freed last, and until then every verb finds the
/// session ended.
pub fn releaseSession(self: *Host, session: *HostSession) SessionReleaseError!void {
    try self.refuseReentry();
    try self.checkOwnedSession(session);
    {
        const hold = self.callback_latch.hold();
        defer hold.release();
        // Retire Vat admission before the one-way session transition. Failure
        // here mutates nothing and leaves the caller's handle valid. Once it
        // succeeds, every remaining release step is infallible or retains its
        // own deferred work, so no error can invite reuse of a freed shell.
        try cancelSessionIngress(self, session, session.served.closeReason("connection released"));
        self.traceClose(session);
        // A release is terminal even when the embedder skipped the explicit
        // close verb. Record that fact before breaking vows so their completion
        // classification comes from core lifecycle, not adapter call order.
        host_close.markSessionTerminating(self, session, session.served.closeReason("connection released"));
        session.served.port.breakFarVows(session.served.closeReason("connection released"));
        // The latch stays held through the whole teardown, so no nested
        // verb pumps while a promise or vow row is held, and every release
        // a fire queues runs at the tail below.
        finishSessionOpen(self, session);
        unindexSession(self, session);
        const peer_handle = session.peer_handle;
        _ = self.capabilities.invalidatePeer(peer_handle);
        capability_promise.sessionReleased(self, peer_handle, session.served.closeReason("connection released"));
        vow_release.dropSessionRows(self, session, session.served.closeReason("connection released"));
        std.debug.assert(self.sessions.remove(peer_handle));
        retireSessionShell(self, session);
    }
    host_pump.finishCommittedVerb(self, "session release cleanup failed");
    freeSessionShell(self, session);
}

pub fn cancelSessionIngress(self: *Host, session: *HostSession, reason: []const u8) actors.IngressCancellationError!void {
    if (session.control.ingress_cancelled) return;
    try self.vat.cancelIngress(session.served.port.ingress, reason);
    session.control.ingress_cancelled = true;
}

/// End every session for a Host failure `err` that no one session owns.
pub fn condemnRemainingSessions(self: *Host, err: anyerror, message: []const u8) void {
    var sessions = self.sessions.valueIterator();
    while (sessions.next()) |remaining|
        host_pump.condemnExhausted(self, remaining.*, err, message);
}

/// What a mint is told about the half being minted. The transport and
/// dialed designator are borrowed here: `mintShell` copies them into one
/// shell-owned identity block, so a caller never transfers ownership.
const RoleSpec = union(enum) {
    dialed: []const u8,
    accepted,
};

/// One node-registered CapTP session shell: register the peer `source`
/// names, apply the host posture, and allocate the `HostSession`. The
/// session's row is reserved here so `enroll` cannot fail. A caller that
/// fails after this unwinds with `failOpen`. A pinned peer is routed through
/// and served but never freed: `releaseSession` and `deinit` only
/// unregister its slot, and the embedder frees it after `releaseSession`,
/// which is how a peer-owning loop with fixed inline slots puts its sessions
/// under one host.
fn mint(self: *Host, source: PeerSource, spec: RoleSpec, transport: []const u8) !*HostSession {
    if (self.opts.max_sessions) |cap| if (self.sessions.count() >= cap) return error.SessionLimitReached;
    // A session is new work: its tables, its buffers and everything its
    // partner sends. A Host that refuses new work refuses it before it
    // costs anything, and the open may be tried again.
    if (host_memory.refusing(self) != null) {
        self.memory_state.counts.sessions_refused +%= 1;
        return error.OutOfMemory;
    }
    try self.held_releases.ensureTotalCapacity(self.allocator, self.sessions.count() + 1);
    // The session being minted owes a flush and a close of its own.
    try self.reserveActions(2);
    if (spec == .dialed) {
        try self.dial_targets.reserve(self.allocator, target(transport, spec.dialed));
    }
    const peer_handle = switch (source) {
        .mint => try self.node.registerPeer(negotiatingOptions(self)),
        .over => |peer| try self.node.registerPeerOver(peer),
    };
    errdefer self.node.removePeer(peer_handle);
    // A refusal must never need memory to mark its session for retry.
    const marks = &self.memory_state;
    try self.sessions.reserveWithMarks(self.allocator, peer_handle, if (self.memory != null)
        &.{ &marks.retries, &marks.observed }
    else
        &.{});
    return mintShell(self, source, peer_handle, spec, transport);
}

/// The host posture imposed on every minted or adopted peer. The export
/// range is not in it: `engine.Node` hands each session one at
/// registration, so no posture can carry one and none can overwrite one.
fn negotiatingOptions(self: *const Host) engine.Peer.NegotiatingOptions {
    return .{
        .codec = self.opts.codec,
        .captp_version = self.opts.captp_version,
        .features = self.opts.features,
        .verify_partner_handshake = self.opts.verify_partner,
        .limits = self.opts.limits,
        .outbound_high_water_bytes = self.opts.outboundHighWaterBytes(),
    };
}

/// The shared mint tail: impose the host's peer posture through the
/// engine's `reposture` verb (asserted negotiating, no bytes moved) and
/// allocate the shell, for minted and adopted peers alike. The export range
/// is not among the knobs: `engine.Node` draws one at registration on both
/// paths, and `reposture` cannot overwrite it because `NegotiatingOptions`
/// does not carry one.
fn mintShell(self: *Host, source: PeerSource, peer_handle: engine.PeerHandle, spec: RoleSpec, transport: []const u8) !*HostSession {
    const peer = switch (source) {
        .mint => self.node.peer(peer_handle).?,
        .over => |pinned| pinned,
    };
    const profile = try self.transportProfile(transport);
    var session_seed = secrets.nextSessionSeed(self);
    defer std.crypto.secureZero(u8, &session_seed);
    var options = negotiatingOptions(self);
    if (profile.max_packet_bytes != 0)
        options.limits.max_frame_bytes = @min(options.limits.max_frame_bytes, profile.max_packet_bytes);
    options.wire_hash_salt = wireHashSalt(session_seed);
    peer.reposture(options);
    const session = try self.allocator.create(HostSession);
    errdefer self.allocator.destroy(session);
    const designator_len = switch (spec) {
        .dialed => |designator| designator.len,
        .accepted => 0,
    };
    // A length no allocation holds is refused as one.
    const identity_len = std.math.cast(u32, std.math.add(usize, transport.len, designator_len) catch return error.OutOfMemory) orelse return error.OutOfMemory;
    const identity = try self.allocator.alloc(u8, identity_len);
    errdefer self.allocator.free(identity);
    @memcpy(identity[0..transport.len], transport);
    if (spec == .dialed) @memcpy(identity[transport.len..], spec.dialed);
    session.* = .{
        .host = self,
        .peer_handle = peer_handle,
        .session_seed = session_seed,
        .served = Served.over(self.allocator, peer),
        .identity = identity.ptr,
        .transport_len = @intCast(transport.len),
        .identity_len = identity_len,
        .flow = .{ .dialed = spec == .dialed, .owns_peer = source == .mint },
        .wire = .{ .framing = profile.wire_framing },
    };
    // A refused mint frees the shell, so its seed is wiped first, as
    // `freeSessionShell` wipes a retired one.
    errdefer std.crypto.secureZero(u8, &session.session_seed);
    // `Host.init` returns by value, so only a live Host method knows the
    // object's stable address. Store the seam once per Node (reassigning
    // the same value on later mints is harmless) rather than in each Peer.
    // The projection and gifter callbacks live with the publication and
    // handoff code in `host.zig`; the wiring is theirs too.
    handoff_mod.wireNodeServices(self);
    self.node.setSessionSecretResolver(.{ .ctx = self, .resolve = resolveSessionSecret });
    self.node.setTransportResolver(.{ .ctx = self, .vtable = &transport_resolver_vtable });
    session.served.port.ingress = try self.vat.openIngress();
    session.served.local_turn_budget = self.opts.local_turn_budget;
    return session;
}

fn resolveTransportProfile(ctx: ?*anyopaque, transport: []const u8) ?model.transport.Metadata {
    const self: *Host = @ptrCast(@alignCast(ctx.?));
    // tolerant: a transport the Host does not speak has no profile, which
    // the engine reads as an unverifiable claim.
    return self.transportProfile(transport) catch null;
}

fn resolveSessionTransport(ctx: ?*anyopaque, peer_handle: engine.PeerHandle) ?[]const u8 {
    const self: *Host = @ptrCast(@alignCast(ctx.?));
    const session = self.sessions.get(peer_handle) orelse return null;
    return session.transportName();
}

const transport_resolver_vtable: engine.Node.TransportResolver.VTable = .{
    .profile = resolveTransportProfile,
    .session_transport = resolveSessionTransport,
};

fn enroll(self: *Host, session: *HostSession) void {
    session.served.serve_options = .{ .hook_ctx = session, .before_serve = interception.hostBeforeServe };
    session.served.port.setResolveInterceptor(.{ .ctx = session, .func = interception.hostResolveInterceptor });
    self.sessions.placeReserved(session.peer_handle, session);
    std.debug.assert(!session.control.open_pending);
    session.control.open_pending = true;
    self.beginSessionOperation(session);
    // Index before the hello leaves. Crossed hellos consult open_pending
    // on this same shell until finishSessionOpen retires the attempt.
    if (session.dialedDesignator() != null) directory.indexDialedSession(self, session);
}

/// Retire one admitted session-open operation after either handshake success
/// or terminal teardown. The shell remains a live resource after success, but
/// it is no longer pending work for Host finish.
pub fn finishSessionOpen(self: *Host, session: *HostSession) void {
    if (!session.control.open_pending) return;
    session.control.open_pending = false;
    self.finishSessionOperation(session);
}

pub const publish = publication.publish;
pub const publishHosted = publication.publishHosted;
pub const spawn = publication.spawn;
pub const spawnHosted = publication.spawnHosted;

/// Take the shell off every queue, tear down its Port, and end its Node
/// membership. What stays readable until `freeSessionShell` is the shell and
/// its closed Peer. Call after `unindexSession`, because the directory borrows
/// the transport and designator from this shell.
pub fn retireSessionShell(self: *Host, session: *HostSession) void {
    host_memory.forgetSession(session);
    finishSessionOpen(self, session);
    // The Peer can outlive this shell, and the name it borrowed cannot.
    if (session.sealed != null) session.served.port.peer.releaseSealedName();
    self.session_finishes.release(self.allocator, session.peer_handle);
    // The export range is not given back here: `engine.Node.removePeer`
    // reclaims it from the peer that held it, so the draw and the return
    // sit on the same side of the boundary.
    host_pump.removeHeldReleases(self, session);
    _ = host_pump.requeueParkedNodeActions(self, session.peer_handle);
    session.served.deinit(&self.vat);
    session.flow.owns_peer = self.node.detachPeer(session.peer_handle) != null;
}

/// Free a retired shell and its Peer. No behavior runs here, and none may name
/// the session afterwards.
pub fn freeSessionShell(self: *Host, session: *HostSession) void {
    self.memory_state.recovery.released(session);
    // The allocation the limit refused may be one this session waited for,
    // which nobody will ask for again. Another that waits asks again at its
    // next offer.
    if (session.room.waiting()) if (self.memory) |memory| memory.forgetUnmet();
    if (session.flow.owns_peer) self.node.freeDetached(session.served.port.peer);
    session.feed_tail.deinit(self.allocator);
    if (session.sealed) |channel| {
        channel.deinit(self.allocator);
        self.allocator.destroy(channel);
        session.sealed = null;
    }
    self.allocator.free(session.identity[0..session.identity_len]);
    std.crypto.secureZero(u8, &session.session_seed);
    self.allocator.destroy(session);
    // A session that ended is use that fell for good.
    if (self.memory) |memory| memory.settle();
}

fn failOpen(self: *Host, session: *HostSession) void {
    unindexSession(self, session);
    // tolerant: enrolled only when the failure came after `enroll`.
    _ = self.sessions.remove(session.peer_handle);
    finishSessionOpen(self, session);
    host_pump.removeFreshSessionActions(self, session);
    self.vat.discardFreshIngress(session.served.port.ingress);
    session.control.ingress_cancelled = true;
    retireSessionShell(self, session);
    freeSessionShell(self, session);
}
