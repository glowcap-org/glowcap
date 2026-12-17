//! Connection-scoped durable identity evidence for one Peer (ADR-0028).
//!
//! A dial target and a verified byte-channel endpoint are separate facts. This
//! module owns both writes, both direct reads, and the one provenance
//! derivation, so transport symbols and partner claims cannot manufacture
//! authentication by being interpreted elsewhere.

const std = @import("std");
const crypto = @import("crypto");

const engine = @import("../mod.zig");

const Peer = engine.Peer;

pub const DurablePin = struct {
    /// A dial target requirement, not evidence that the connection proved it.
    demanded_partner: ?crypto.PeerKey = null,
    /// Durable key verified for the byte channel's far endpoint. Under a relay,
    /// this endpoint and the CapTP partner can be different nodes.
    channel: ?crypto.PeerKey = null,
};

/// What authenticated the durable identity a partner advertised.
pub const DurableProvenance = enum {
    /// A lower layer proved the partner's claimed key is also the byte
    /// channel's far endpoint.
    authenticated_transport,
    /// No held evidence proves the claimed durable identity.
    unauthenticated,
};

/// Record the durable name a dial asked for, before partner bytes arrive.
/// This is a target requirement, never proof. A partner hello selecting a key
/// route must claim a name that agrees with it. An address route makes no
/// durable claim and is weighed on the realizer/netlayer evidence. Repeating a
/// demand for the same key is idempotent. Naming another key is a caller bug
/// because no peer input reaches here. A name with a fingerprint is demanded
/// only of a sealed dial, whose channel lends the same name through
/// `demandSealedPartner` first.
pub fn demandPartnerName(self: *Peer, name: crypto.DurableName) void {
    if (self.durable_pin.demanded_partner) |existing| std.debug.assert(existing.eql(name.ed25519));
    if (name.ml_dsa_fingerprint != null) std.debug.assert(self.sealed_name.?.name().eql(name));
    self.durable_pin.demanded_partner = name.ed25519;
}

/// Record the name a sealed dial asked for. `name` is the sealed channel's
/// own copy and outlives this Peer's use of it, because the session frees its
/// Peer's evidence with its channel.
pub fn demandSealedPartner(self: *Peer, name: *const crypto.HybridPeerKey) void {
    std.debug.assert(self.sealed_name == null);
    self.sealed_name = name;
    demandPartnerName(self, name.name());
}

/// Record the durable key the connection realizer proved for the byte-channel
/// endpoint. Zig iroh/WebRTC residents, the completion bridge, or a foreign
/// realizer through the C ABI may make this assertion. The transport symbol
/// itself is never proof. The key names the channel endpoint, not necessarily
/// the CapTP partner across a transparent relay. Repeating the same proof is
/// idempotent. Another key is a caller bug. A sealed session takes its
/// evidence from its handshake alone, through `bindVerifiedSealedChannel`.
pub fn bindVerifiedChannelKey(self: *Peer, key: crypto.PeerKey) void {
    std.debug.assert(self.sealed_name == null);
    if (self.durable_pin.channel) |existing| std.debug.assert(existing.eql(key));
    self.durable_pin.channel = key;
}

/// Record the name a completed sealed handshake proved for the byte channel's
/// far end. `name` is the sealed channel's own copy, the same one a sealed
/// dial lent as its demand.
pub fn bindVerifiedSealedChannel(self: *Peer, name: *const crypto.HybridPeerKey) void {
    if (self.sealed_name) |held| std.debug.assert(held == name);
    if (self.durable_pin.channel) |existing| std.debug.assert(existing.eql(name.ed25519));
    self.sealed_name = name;
    self.durable_pin.channel = name.ed25519;
}

/// The durable name demanded of the CapTP partner, if the dial named one. This
/// answers who the session intended to reach, not who the channel authenticated.
pub fn demandedPartnerName(self: *const Peer) ?crypto.DurableName {
    const key = self.durable_pin.demanded_partner orelse return null;
    return .{ .ed25519 = key, .ml_dsa_fingerprint = sealedFingerprint(self) };
}

/// The durable name proved for the byte channel's far endpoint, if any. This
/// answers what the realizer authenticated, not who the CapTP partner claimed
/// to be. Only a completed sealed handshake yields a fingerprint.
pub fn verifiedChannelName(self: *const Peer) ?crypto.DurableName {
    const key = self.durable_pin.channel orelse return null;
    return .{ .ed25519 = key, .ml_dsa_fingerprint = sealedFingerprint(self) };
}

fn sealedFingerprint(self: *const Peer) ?[crypto.ml_dsa_fingerprint_bytes]u8 {
    return if (self.sealed_name) |name| name.ml_dsa_fingerprint else null;
}

/// Forget the sealed channel's name because the channel is being freed. The
/// session's shell calls this before it frees the channel. The Ed25519 half
/// of the evidence stays in the pin.
pub fn releaseSealedName(self: *Peer) void {
    self.sealed_name = null;
}

/// Derive provenance for exactly the durable name `claimed`. Channel evidence
/// authenticates the partner only when it proves that name. A byte-transparent
/// relay permits the channel's far end and the partner to differ.
pub fn partnerDurableProvenance(self: *const Peer, claimed: crypto.DurableName) DurableProvenance {
    const evidence = verifiedChannelName(self) orelse return .unauthenticated;
    return if (evidence.proves(claimed)) .authenticated_transport else .unauthenticated;
}

/// Whether this session proves its partner holds the durable name `name`:
/// partner verification is on and the byte channel's evidence proves it. A
/// session with verification off proves nothing about its partner, whatever
/// its channel evidence.
pub fn provesDurableName(self: *const Peer, name: crypto.DurableName) bool {
    return self.verify_partner_handshake and
        partnerDurableProvenance(self, name) == .authenticated_transport;
}
