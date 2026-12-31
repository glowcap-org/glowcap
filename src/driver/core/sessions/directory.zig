//! Session directories for the byte-fed host core: the lookups that find a
//! live session again (by the dial target this host chose, by a partner's
//! proved durable name, or by a side index) and the duplicate refusals and
//! index upkeep those lookups power (ADR-0007, ADR-0026, ADR-0028). Split
//! from `sessions.zig` by responsibility. The `Host` presents
//! each verb through decl aliases there and in `host.zig`.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const host_pump = @import("../host/pump.zig");
const crossed_hellos = @import("../crossed_hellos.zig");
const sparse_index = @import("../sparse_index.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;
const crypto = @import("crypto");

pub const DialTarget = struct {
    transport: []const u8,
    designator: []const u8,

    pub fn eql(a: DialTarget, b: DialTarget) bool {
        return std.mem.eql(u8, a.transport, b.transport) and
            std.mem.eql(u8, a.designator, b.designator);
    }

    /// The directory links newest to oldest. A stricter identity demand
    /// can shadow an earlier pending dial. The first enrolled attempt
    /// decides the race until its open completes or is cancelled.
    pub fn oldestOpening(self: DialTarget, host: *Host) ?*HostSession {
        host.assertOwner();
        var dials = targetDials(host, self);
        var oldest: ?*HostSession = null;
        while (dials.next()) |dial| {
            if (dial.control.open_pending) oldest = dial;
        }
        const candidate = oldest orelse return null;
        return if (candidate.lifecyclePhase().condemned()) null else candidate;
    }
};

// Opening a reference can bring a peer's choice of designator into the
// live directory. Key the pair once per Host under its own domain (ADR-0037).
const DialTargetContext = struct {
    const Hash = std.hash.SipHash64(1, 3);
    key: [Hash.key_length]u8,

    pub fn hash(self: DialTargetContext, dial_target: DialTarget) u64 {
        var hasher = Hash.init(&self.key);
        const length: u64 = dial_target.transport.len;
        hasher.update(std.mem.asBytes(&length));
        hasher.update(dial_target.transport);
        hasher.update(dial_target.designator);
        return hasher.finalInt();
    }

    pub fn eql(_: DialTargetContext, a: DialTarget, b: DialTarget) bool {
        return a.eql(b);
    }
};

const DialTargetMap = std.HashMapUnmanaged(
    DialTarget,
    engine.PeerHandle,
    DialTargetContext,
    std.hash_map.default_max_load_percentage,
);

/// Each target includes its transport. Keys borrow the newest enrolled shell's
/// bytes and are rebound before that shell is freed. Only overlapping dials
/// allocate a predecessor link.
pub const DialTargets = struct {
    context: DialTargetContext,
    heads: DialTargetMap = .empty,
    predecessors: std.AutoHashMapUnmanaged(engine.PeerHandle, engine.PeerHandle) = .empty,

    pub fn init(root: [crypto.seed_bytes]u8) DialTargets {
        var context: DialTargetContext = undefined;
        var kdf = std.crypto.hash.Blake3.initKdf("glowcap host dial target hash v1", .{});
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kdf));
        kdf.update(&root);
        kdf.final(&context.key);
        return .{ .context = context };
    }

    fn head(self: *const DialTargets, dial_target: DialTarget) ?engine.PeerHandle {
        return self.heads.getContext(dial_target, self.context);
    }

    pub fn reserve(self: *DialTargets, allocator: std.mem.Allocator, dial_target: DialTarget) !void {
        if (self.head(dial_target) != null) {
            try self.predecessors.ensureUnusedCapacity(allocator, 1);
        } else {
            try self.heads.ensureUnusedCapacityContext(allocator, 1, self.context);
        }
    }

    pub fn deinit(self: *DialTargets, allocator: std.mem.Allocator) void {
        std.debug.assert(self.heads.count() == 0);
        std.debug.assert(self.predecessors.count() == 0);
        self.predecessors.deinit(allocator);
        self.heads.deinit(allocator);
        std.crypto.secureZero(u8, &self.context.key);
    }
};

/// The live, non-condemned session that already reaches `partner_designator`
/// (ADR-0007), or null. One authority two callers read: this host refuses a
/// duplicate app dial against a non-null result, and the node-action pump
/// reuses that session to redeem a give rather than dial a duplicate it would
/// then refuse. Match set: our dialed designator (bytes we chose), or a live
/// session whose partner proved that same *durable* key. Never the partner's
/// signing key, which every session draws fresh and which names an
/// incarnation rather than a peer.
///
/// A partner-declared `acceptable_location.designator`
/// on an address transport is never a match key: the hello signature proves
/// the claim, not ownership of a tcp `host:port`, so trusting it would let an
/// inbound peer squat dial availability. Dedup against an accepted tcp session
/// still runs after the newcomer's start-session via `refuseDuplicatePartnerKey`
/// (verified key). An accepted session racing an in-flight dial stays legal
/// for crossed hellos until start-session (ADR-0026).
pub fn liveSessionForDial(self: *const Host, transport: []const u8, partner_designator: []const u8) HostError!?*HostSession {
    if (self.dial_targets.head(target(transport, partner_designator))) |head| {
        if (liveIndexedSession(self, head)) |session| return session;
        // A deferred cancellation can condemn the newest session before
        // the pump removes it. Its live predecessors still own the target.
        var dials: DialChain = .{ .host = self, .head = self.dial_targets.predecessors.get(head) };
        while (dials.next()) |session| {
            if (!session.lifecyclePhase().condemned()) return session;
        }
    }
    // The durable-peer directory, never the side index (ADR-0028): this
    // asks "which live session reaches peer P", and P is a durable
    // identity. Deriving a side name from P instead would be asking the
    // session-incarnation directory a question it only answers while
    // every session reuses its host's key.
    const want = (try self.transportProfile(transport)).durableName(partner_designator) orelse return null;
    return liveIndexedSession(self, self.durable_peers.reaching(want));
}

/// Refuse a new dial unless the caller is trying to prove a stricter durable
/// identity than the live concrete session proves. Identity-routed
/// pending dials may share a concrete route with an unverified session. The
/// demanded name, not the route string, is the authority the new session
/// exists to establish.
pub fn refuseDuplicateDialForDemand(
    self: *const Host,
    transport: []const u8,
    partner_designator: []const u8,
    demanded_partner: ?crypto.DurableName,
) HostError!void {
    const existing = try liveSessionForDial(self, transport, partner_designator) orelse return;
    const demanded = demanded_partner orelse return HostError.SessionPairExists;
    if (!existing.served.port.peer.provesDurableName(demanded)) return;
    return error.SessionPairExists;
}

/// After crossed-hellos tiebreak, keep at most one non-condemned session to
/// the same CapTP partner (dual-accept settlement, or a dial that
/// slipped past pre-identity refuse). Survivor choice follows the ADR-0026
/// / crossed-hellos key order (`crossed_hellos.preferAccepted`): both peers
/// independently keep the session with the higher initiator identifier. A
/// crossed pair that missed the designator tiebreak still collapses to the
/// same session on both ends rather than condemning by local arrival order. A proved
/// durable peer that opens a second accepted session has reconnected: a
/// peer reuses a live session rather than dial another (the draft's session
/// rule), so the older session belongs to an incarnation that ended and is
/// the one condemned. Other same-role duplicates keep the already-indexed
/// session and condemn the newcomer.
pub const DuplicatePartnerError = error{SessionPairExists} ||
    foundation.error_sets.Of(crypto.PeerKey.fromSlice) ||
    IndexPartnerKeyError ||
    host_pump.CondemnError;

pub fn refuseDuplicatePartnerKey(self: *Host, session: *HostSession, ss: model.view.StartSession) DuplicatePartnerError!void {
    if (session.isTerminating()) return;
    // With signature verification disabled, `session_pubkey` is only a
    // partner assertion. It cannot identify a peer for deduplication or
    // authorize early handoff verification.
    if (!session.served.port.peer.verify_partner_handshake) return;
    const partner_key = try crypto.PeerKey.fromSlice(ss.session_pubkey);
    const side = engine.handoff_names.sideNameForKey(partner_key);
    // Two questions, and only the second identifies a *peer* once each
    // session draws its own key (ADR-0028). A matching session key means
    // the same session incarnation, which is a duplicate of the narrowest
    // kind. A matching proved durable identity means the same peer reached
    // twice, which is the duplicate ADR-0026 exists to collapse. It is
    // the only one that survives fresh keys, because two sessions with one
    // peer no longer share a session key.
    //
    // Only a *proved* durable identity counts: `durable_peers` indexes
    // nothing else, so a partner that merely asserts a name cannot use this
    // to condemn a session, which is the same refusal `liveSessionForDial`
    // makes. A transport that proves no durable identity therefore has no
    // collapse here, and the crossed-hellos declared-location match remains
    // its only one, with the weakness ADR-0012 already states.
    const proved = provedNameFor(self, session, ss.acceptable_location.transport, ss.acceptable_location.designator);
    const durable_dup: ?engine.PeerHandle = if (proved) |name| self.durable_peers.get(name) else null;
    const existing_pid = durable_dup orelse self.partner_by_side.get(side) orelse {
        try indexPartnerKey(self, session, partner_key.bytes, proved);
        return;
    };
    const other = liveIndexedSession(self, existing_pid) orelse {
        // Stale index row (session released without unindex); replace.
        try indexPartnerKey(self, session, partner_key.bytes, proved);
        return;
    };
    if (other == session) {
        try indexPartnerKey(self, session, partner_key.bytes, proved);
        return;
    }
    // A side-name match must still be exact-key equality; a durable-peer
    // match spans different session keys, so it skips the
    // check that would reject the very case it exists to catch.
    if (durable_dup == null and (other.indexed_partner_key == null or
        !std.mem.eql(u8, &other.indexed_partner_key.?, &partner_key.bytes)))
    {
        // A side-name collision is not partner-key equality. Refuse the
        // newcomer rather than replacing an unrelated live index row.
        return error.SessionPairExists;
    }
    // A session's public key is no secret: it is as private as the weakest
    // session a certificate naming it crossed. A hello that repeats a live
    // session's key over a channel with other evidence is someone else
    // presenting it, so the newcomer is refused before it can condemn or
    // replace the session that holds the key (ADR-0082).
    if (durable_dup == null and !evidenceEql(
        session.served.port.peer.verifiedChannelName(),
        other.served.port.peer.verifiedChannelName(),
    )) return error.SessionPairExists;

    // Only the proved peer can open an accepted session under its durable
    // key, so a second one is its reconnect, and the older session is what
    // an ended incarnation left open.
    if (durable_dup != null and session.dialedDesignator() == null and other.dialedDesignator() == null) {
        try host_pump.condemn(self, other, .connection_lost, "superseded by the peer's newer session");
        return indexPartnerKey(self, session, partner_key.bytes, proved);
    }

    const loser: *HostSession = blk: {
        const session_accepted = session.dialedDesignator() == null;
        const other_accepted = other.dialedDesignator() == null;
        if (session_accepted != other_accepted) {
            // Both endpoints must compare the same two initiators, as
            // crossed hellos do (ADR-0028). Comparing this connection's
            // endpoints instead can use unrelated fresh keys at each Host.
            const dialed = if (session_accepted) other else session;
            const accepted_partner = if (session_accepted)
                partner_key
            else
                crypto.PeerKey.fromBytes(other.indexed_partner_key.?);
            const prefer_accepted = crossed_hellos.preferAccepted(dialed.sessionPublicKey(), accepted_partner);
            const session_preferred = session_accepted == prefer_accepted;
            break :blk if (session_preferred) other else session;
        }
        // Same role: keep the already-indexed session (stable under dual-accept).
        break :blk session;
    };
    try host_pump.condemn(self, loser, .protocol_error, "session pair exists: duplicate CapTP partner identity");
    if (loser == other) try indexPartnerKey(self, session, partner_key.bytes, proved);
}

fn evidenceEql(left: ?crypto.DurableName, right: ?crypto.DurableName) bool {
    const a = left orelse return right == null;
    const b = right orelse return false;
    return a.eql(b);
}

/// Index a live session under its verified session key and, when its channel
/// proved the hello's claim, under the name the channel proved
/// (`provedNameFor`). Both maps reserve before either publishes, so
/// allocation failure leaves no partial identity authority.
pub const IndexPartnerKeyError = std.mem.Allocator.Error;

fn indexPartnerKey(self: *Host, session: *HostSession, key: [crypto.peer_key_bytes]u8, proved: ?crypto.DurableName) IndexPartnerKeyError!void {
    const side = engine.handoff_names.sideNameForKey(.fromBytes(key));
    try self.partner_by_side.ensureUnusedCapacity(self.allocator, 1);
    if (proved != null) try self.durable_peers.reserve(self.allocator);

    self.partner_by_side.putAssumeCapacity(side, session.peer_handle);
    if (proved) |name| self.durable_peers.putReserved(name, session.peer_handle);
    session.indexed_partner_key = key;
}

/// The name `session`'s channel proved, when that evidence proves the name
/// a hello's locator claims, or null when it proves no such claim
/// (ADR-0028, ADR-0082). This is the durable-peer index's key. It takes the
/// claim explicitly so the duplicate check can pass a borrowed hello before
/// apply.
///
/// Unindexing needs no claim. A session's evidence is settled before its
/// partner's hello is weighed and never moves afterward, so the row under
/// that evidence that points at the session is the row this wrote.
pub fn provedNameFor(self: *const Host, session: *const HostSession, transport: []const u8, designator: []const u8) ?crypto.DurableName {
    // tolerant: a locator on a transport this Host does not speak claims no
    // durable name the Host can read.
    const profile = self.transportProfile(transport) catch return null;
    const claimed = profile.durableName(designator) orelse return null;
    const peer = session.served.port.peer;
    if (!peer.provesDurableName(claimed)) return null;
    return peer.verifiedChannelName();
}

/// Point the target row at the newest dial and retain its predecessor. The
/// map borrows its key bytes from the same shell it points to. Unique dials
/// allocate no links, and unindexing splices the chain before freeing a shell.
pub fn indexDialedSession(self: *Host, session: *HostSession) void {
    const dial_target = target(session.transportName(), session.dialedDesignator().?);
    const entry = self.dial_targets.heads.getOrPutAssumeCapacityContext(dial_target, self.dial_targets.context);
    if (entry.found_existing) self.dial_targets.predecessors.putAssumeCapacityNoClobber(session.peer_handle, entry.value_ptr.*);
    entry.key_ptr.* = dial_target;
    entry.value_ptr.* = session.peer_handle;
}

/// Drop this session from the partner-identity and dialed-designator indexes.
/// Idempotent: safe when the session was never indexed.
pub fn unindexSession(self: *Host, session: *HostSession) void {
    if (session.indexed_partner_key) |key| {
        const side = engine.handoff_names.sideNameForKey(.fromBytes(key));
        if (self.partner_by_side.get(side)) |pid| {
            if (pid == session.peer_handle) {
                std.debug.assert(self.partner_by_side.remove(side));
            }
        }
        session.indexed_partner_key = null;
    }
    if (session.served.port.peer.verifiedChannelName()) |name|
        self.durable_peers.removeOwned(name, session.peer_handle);
    if (session.dialedDesignator()) |designator| {
        const dial_target = target(session.transportName(), designator);
        const entry = self.dial_targets.heads.getEntryContext(dial_target, self.dial_targets.context) orelse return;
        const peer = session.peer_handle;
        const predecessors = &self.dial_targets.predecessors;
        const links_before = predecessors.count();
        const head = entry.value_ptr.*;
        if (head == peer) {
            if (self.dial_targets.predecessors.fetchRemove(peer)) |link| {
                const previous = self.sessions.get(link.value).?;
                entry.key_ptr.* = target(previous.transportName(), previous.dialedDesignator().?);
                entry.value_ptr.* = link.value;
            } else {
                self.dial_targets.heads.removeByPtr(entry.key_ptr);
            }
        } else {
            var newer = head;
            while (self.dial_targets.predecessors.getPtr(newer)) |link| {
                if (link.* != peer) {
                    newer = link.*;
                    continue;
                }
                if (self.dial_targets.predecessors.fetchRemove(peer)) |previous| {
                    link.* = previous.value;
                } else {
                    const removed = self.dial_targets.predecessors.remove(newer);
                    std.debug.assert(removed);
                }
                break;
            }
        }
        if (links_before != 0 and predecessors.count() == 0) sparse_index.settleEmptied(predecessors, self.allocator);
    }
}

pub fn liveIndexedSession(self: *const Host, peer_handle: ?engine.PeerHandle) ?*HostSession {
    const pid = peer_handle orelse return null;
    const session = self.sessions.get(pid) orelse return null;
    if (session.lifecyclePhase().condemned()) return null;
    return session;
}

/// The live dialed session whose selected peer matches `(transport,
/// designator)`, for Host-level select-or-dial (ADR-0007). Dialed
/// sessions only: an accepted address session cannot prove its claimed
/// designator, and the enliven path re-verifies whatever this returns
/// through the complete sturdyref peer check.
pub fn dialedSessionFor(self: *Host, transport: []const u8, designator: []const u8) ?*HostSession {
    self.assertOwner();
    var dials = targetDials(self, target(transport, designator));
    while (dials.next()) |session| {
        if (session.lifecyclePhase() == .active) return session;
    }
    return null;
}

/// Find the issued attempt that owns an opening at this target. A different
/// ticket can be the newest dial to the same transport and designator.
pub fn dialOwnsOpening(self: *const Host, ticket: engine.Node.PendingId, peer: model.PeerLocator) bool {
    for (self.node.openingPeersForTarget(ticket, peer)) |opening| {
        const candidate = self.sessions.get(opening orelse continue) orelse continue;
        if (candidate.lifecyclePhase() == .active) return true;
    }
    return false;
}

/// An open predecessor with a verified channel can serve the concrete
/// locator this Host chose, even if the peer advertised a different locator.
/// Accepted relayed channels have no such selected target.
pub fn authenticatedShadowedDial(self: *const Host, peer: model.PeerLocator, name: crypto.DurableName) ?*HostSession {
    var dials = targetDials(self, target(peer.transport, peer.designator));
    _ = dials.next(); // The caller already considered the newest dial.
    while (dials.next()) |candidate| {
        if (candidate.lifecyclePhase() != .active or !candidate.sessionOpen()) continue;
        if (candidate.served.port.peer.provesDurableName(name)) return candidate;
    }
    return null;
}

const DialChain = struct {
    host: *const Host,
    head: ?engine.PeerHandle,

    fn next(self: *DialChain) ?*HostSession {
        const peer = self.head orelse return null;
        self.head = self.host.dial_targets.predecessors.get(peer);
        return self.host.sessions.get(peer).?;
    }
};

fn targetDials(self: *const Host, dial_target: DialTarget) DialChain {
    return .{ .host = self, .head = self.dial_targets.head(dial_target) };
}

pub fn target(transport: []const u8, designator: []const u8) DialTarget {
    return .{ .transport = transport, .designator = designator };
}
