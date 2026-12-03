//! Durable peer identity checks and live session selection for sturdyrefs.
const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");
const host_mod = @import("../host.zig");
const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostError = host_mod.HostError;
const PeerProvenance = host_mod.PeerProvenance;
const crypto = foundation.crypto;

pub const EnlivenPeerPolicy = enum {
    /// Require an authenticated durable key designator or the exact address
    /// this side dialed. An accepted address-session assertion is refused.
    checked,
    /// Permit an accepted address transport's session-signed but unproved
    /// locator claim. The returned provenance remains explicit.
    assertion_only,
};

pub fn matchSturdyrefPeer(
    self: *Host,
    session: *HostSession,
    sturdyref: model.SturdyRef,
    policy: EnlivenPeerPolicy,
) !PeerProvenance {
    try self.checkSession(session);
    const locator = sturdyref.peer;
    if (std.mem.eql(u8, locator.transport, model.transport.id)) {
        if (!hostAcceptsRouteVocabulary(self)) return error.PeerIdentityMismatch;
        const demanded = engine.Node.validateIdRouteLocator(locator) catch
            return error.PeerIdentityMismatch;
        return matchIdSturdyrefPeer(session, demanded);
    }
    if (!std.mem.eql(u8, locator.transport, session.transport)) return error.PeerIdentityMismatch;

    if (try self.designatorScheme(session.transport) == .key) {
        const identity = try self.partnerIdentity(session);
        // The sturdyref names a durable key, and only authenticated channel
        // evidence proves it (ADR-0028). The hello's signed locator claim may
        // advertise another of the peer's transports, so it decides nothing
        // here beyond telling an unproved claim of this key from another peer.
        const peer = session.served.port.peer;
        if (peer.partnerDurableProvenance(locator.designator) == .authenticated_transport) return .verified;
        if (!std.mem.eql(u8, locator.designator, identity.designator)) return error.PeerIdentityMismatch;
        return error.PeerIdentityUnverified;
    }

    switch (session.role) {
        .dialed => |target| {
            if (!std.mem.eql(u8, locator.designator, target)) return error.PeerIdentityMismatch;
            return .dial_target;
        },
        .accepted => {
            const claimed = session.served.port.peer.session_state.partnerDesignator() orelse
                return error.HandshakeIncomplete;
            if (!std.mem.eql(u8, locator.designator, claimed)) return error.PeerIdentityMismatch;
            if (policy != .assertion_only) return error.PeerIdentityUnverified;
            return .assertion_only;
        },
    }
}

/// A selected exporter can carry a concrete key over a different transport.
/// The channel must prove that key. Session-scoped calls still check the
/// physical transport.
pub fn matchSelectedExporter(self: *Host, session: *HostSession, sturdyref: model.SturdyRef) !PeerProvenance {
    const locator = sturdyref.peer;
    if (std.mem.eql(u8, locator.transport, model.transport.id) or std.mem.eql(u8, locator.transport, session.transport))
        return matchSturdyrefPeer(self, session, sturdyref, .checked);
    if (try self.designatorScheme(locator.transport) != .key) return error.PeerIdentityMismatch;
    const key = crypto.PeerKey.fromDesignator(locator.designator) orelse return error.PeerIdentityMismatch;
    return matchIdSturdyrefPeer(session, key);
}

fn matchIdSturdyrefPeer(session: *HostSession, key: crypto.PeerKey) !PeerProvenance {
    const designator = key.toDesignator();
    const partner = session.served.port.peer;
    if (!partner.verify_partner_handshake or partner.partnerDurableProvenance(designator[0..]) != .authenticated_transport)
        return error.PeerIdentityUnverified;
    return .verified;
}

pub fn hostAcceptsRouteVocabulary(self: *const Host) bool {
    return self.opts.captp_version == .next and self.opts.features.multi_location;
}

pub fn authenticatedSessionForKey(self: *const Host, key: foundation.crypto.PeerKey) ?*HostSession {
    const session = self.sessions.get(self.peer_by_durable.get(key.bytes) orelse return null) orelse return null;
    if (session.lifecyclePhase() != .active) return null;
    const designator = key.toDesignator();
    if (session.served.port.peer.partnerDurableProvenance(designator[0..]) != .authenticated_transport)
        return null;
    return session;
}
