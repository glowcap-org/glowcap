//! Sealed channel ends for tests: the two identities a handshake borrows,
//! the seeds each end draws, and the three-message handshake itself.
//!
//! A `sealed.SealedChannel` borrows its `SealedIdentity` until its handshake
//! completes, so a test declares `Identities` first and defers its `deinit`
//! first. Deferred calls run last-first, which frees the channels before the
//! identities they borrow.

const std = @import("std");
const glowcap = @import("glowcap");

const crypto = glowcap.crypto;
const sealed = glowcap.sealed;

pub const transport = "noise-tcp";

/// A sealed transport's designator for `key` with a stand-in fingerprint, for
/// a test that parses, stages, or routes the name and never runs a handshake.
pub fn nameOnlyDesignator(key: crypto.PeerKey) [crypto.HybridPeerKey.designator_len]u8 {
    return (crypto.HybridPeerKey{ .ed25519 = key, .ml_dsa_fingerprint = @splat(0x5e) }).toDesignator();
}

/// The sealed identity of the peer whose stored seed is `byte` repeated.
pub fn identityFromSeed(gpa: std.mem.Allocator, byte: u8) !*sealed.identity.SealedIdentity {
    const secret = crypto.SecretKey.fromSeed(@splat(byte));
    return sealed.identity.SealedIdentity.create(gpa, &secret);
}

/// One end's handshake seeds, all drawn from `byte` and distinct from each
/// other so no test depends on two secrets being equal.
pub fn seeds(byte: u8) sealed.Seeds {
    return .{ .ephemeral = @splat(byte), .kem = @splat(byte ^ 0x70), .proof = @splat(byte ^ 0xb0) };
}

/// Which name an opponent's proof signs.
pub const OpponentClaim = enum {
    /// The victim's whole name, so the handshake's prologue matches a dial
    /// that names the victim.
    victims_name,
    /// The victim's Ed25519 key beside the fingerprint of the opponent's own
    /// ML-DSA-87 key, which is a name the opponent can prove.
    own_name,
};

/// What an opponent that broke Ed25519 holds of the peer seeded `victim`:
/// that peer's Ed25519 secret, beside an ML-DSA-87 pair drawn from `own`
/// because the victim's is out of its reach (ADR-0082).
pub fn ed25519OnlyOpponent(gpa: std.mem.Allocator, victim: u8, own: u8, claim: OpponentClaim) !*sealed.identity.SealedIdentity {
    const victims = try identityFromSeed(gpa, victim);
    defer victims.destroy(gpa);
    const opponent = try identityFromSeed(gpa, own);
    opponent.ed25519 = victims.ed25519;
    opponent.key = switch (claim) {
        .victims_name => victims.key,
        .own_name => .{
            .ed25519 = victims.key.ed25519,
            .ml_dsa_fingerprint = sealed.identity.fingerprint(victims.key.ed25519, &opponent.ml_dsa_public),
        },
    };
    return opponent;
}

pub const Identities = struct {
    initiator: *sealed.identity.SealedIdentity,
    responder: *sealed.identity.SealedIdentity,

    pub fn init(gpa: std.mem.Allocator, initiator_seed: u8, responder_seed: u8) !Identities {
        const initiator_identity = try identityFromSeed(gpa, initiator_seed);
        errdefer initiator_identity.destroy(gpa);
        return .{ .initiator = initiator_identity, .responder = try identityFromSeed(gpa, responder_seed) };
    }

    pub fn deinit(self: *const Identities, gpa: std.mem.Allocator) void {
        self.initiator.destroy(gpa);
        self.responder.destroy(gpa);
    }

    /// The dialing end, naming the answering identity.
    pub fn dial(self: *const Identities, gpa: std.mem.Allocator, seed: u8) !sealed.SealedChannel {
        return sealed.SealedChannel.initInitiator(gpa, self.initiator, self.responder.key, &seeds(seed), transport);
    }

    /// The answering end.
    pub fn answer(self: *const Identities, gpa: std.mem.Allocator, seed: u8) !sealed.SealedChannel {
        return sealed.SealedChannel.initResponder(gpa, self.responder, &seeds(seed), transport);
    }
};

/// Run the three handshake messages between a fresh dialing end and a fresh
/// answering end, and hold each step to consuming its whole message.
pub fn open(gpa: std.mem.Allocator, initiator: *sealed.SealedChannel, responder: *sealed.SealedChannel) !void {
    var msg1 = (try initiator.takeWire(gpa)).?;
    defer msg1.deinit();
    const step1 = try responder.ingest(gpa, msg1.bytes());
    try std.testing.expectEqual(msg1.bytes().len, step1.consumed);
    try std.testing.expect(step1.event == .handshake);

    var msg2 = (try responder.takeWire(gpa)).?;
    defer msg2.deinit();
    const step2 = try initiator.ingest(gpa, msg2.bytes());
    try std.testing.expectEqual(msg2.bytes().len, step2.consumed);
    try std.testing.expect(step2.event == .completed);

    var msg3 = (try initiator.takeWire(gpa)).?;
    defer msg3.deinit();
    const step3 = try responder.ingest(gpa, msg3.bytes());
    try std.testing.expectEqual(msg3.bytes().len, step3.consumed);
    try std.testing.expect(step3.event == .completed);
}
