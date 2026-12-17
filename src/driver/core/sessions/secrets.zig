//! The secrets a session shell is minted from: the seed it signs with, the
//! salt its wire-keyed tables hash under, and the seeds and signing keys the
//! sealed channel's handshake draws on. Each is derived under its own domain, so
//! none is recoverable from another and no two uses of the root share bytes.
//! Split from `sessions.zig` by subject.

const std = @import("std");

const host_mod = @import("../host.zig");

const Host = host_mod.Host;
const crypto = @import("crypto");
const sealed = @import("sealed");
const session_seed_domain = host_mod.session_seed_domain;

/// Each call derives a distinct seed from the host's root and a
/// monotonic counter, so two sessions never sign with the same key and a
/// host restarted with a fresh root cannot recreate a prior session's
/// handoff names. The derivation is keyed and domain-separated, so the
/// root is not recoverable from a session key and these bytes cannot
/// collide with another use of the same material.
pub fn nextSessionSeed(self: *Host) [crypto.seed_bytes]u8 {
    self.session_seed_counter += 1;
    var counter_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &counter_bytes, self.session_seed_counter, .little);
    var out: [crypto.seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &out);
    var hasher = std.crypto.hash.Blake3.initKdf(session_seed_domain, .{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hasher));
    hasher.update(&self.session_seed_root);
    hasher.update(&counter_bytes);
    hasher.final(&out);
    return out;
}

/// The salt a session's wire-keyed tables hash under, derived from the
/// session's seed under its own domain so the seed is not recoverable from
/// a table's layout and the salt never equals a session key's bytes.
pub fn wireHashSalt(session_seed: [crypto.seed_bytes]u8) u64 {
    var out: [8]u8 = undefined;
    var hasher = std.crypto.hash.Blake3.initKdf("glowcap wire hash salt v1", .{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hasher));
    hasher.update(&session_seed);
    hasher.final(&out);
    return std.mem.readInt(u64, &out, .little);
}

/// The seed the sealed channel's Noise ephemeral starts from, under its own
/// domain, so the session's signing seed is not recoverable from a
/// handshake. The caller wipes it once the channel holds its keys.
pub fn noiseEphemeralSeed(session_seed: [crypto.seed_bytes]u8) [crypto.seed_bytes]u8 {
    return derived(crypto.seed_bytes, "glowcap noise ephemeral v1", session_seed);
}

/// The seed the sealed channel's ML-KEM key pair or encapsulation starts
/// from, under its own domain. The caller wipes it.
pub fn noiseKemSeed(session_seed: [crypto.seed_bytes]u8) [sealed.noise.kem_seed_bytes]u8 {
    return derived(sealed.noise.kem_seed_bytes, "glowcap noise kem v1", session_seed);
}

/// The fresh randomness the sealed channel's one hedged ML-DSA signature
/// takes (ADR-0082), under its own domain. The caller wipes it.
pub fn noiseProofSeed(session_seed: [crypto.seed_bytes]u8) [sealed.identity.ml_dsa_rnd_bytes]u8 {
    return derived(sealed.identity.ml_dsa_rnd_bytes, "glowcap noise proof v1", session_seed);
}

/// The designator a durable seed is named by on a sealed transport: its
/// Ed25519 key, then the fingerprint of the ML-DSA-87 key derived from the
/// same seed (ADR-0082). It derives that key in a block it allocates, wipes,
/// and frees, so a caller without a Host keeps the result.
pub fn sealedDesignatorFromSeed(
    gpa: std.mem.Allocator,
    seed: [crypto.seed_bytes]u8,
) std.mem.Allocator.Error![crypto.HybridPeerKey.designator_len]u8 {
    var secret = crypto.SecretKey.fromSeed(seed);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
    const identity = try sealed.identity.SealedIdentity.create(gpa, &secret);
    defer identity.destroy(gpa);
    return identity.key.toDesignator();
}

/// The Host's two signing keys on the sealed transports (ADR-0082), made the
/// first time a sealed channel or the Host's own sealed designator needs
/// them. `host/ownership.zig` frees them after every session. An allocation
/// refusal has committed nothing.
pub fn sealedIdentity(self: *Host) std.mem.Allocator.Error!*sealed.identity.SealedIdentity {
    if (self.sealed_identity) |held| return held;
    var identity = self.node.secretKey();
    defer std.crypto.secureZero(u8, std.mem.asBytes(&identity));
    const made = try sealed.identity.SealedIdentity.create(self.allocator, &identity);
    self.sealed_identity = made;
    return made;
}

/// `len` secret bytes drawn from the session seed under `domain`.
fn derived(comptime len: usize, comptime domain: []const u8, session_seed: [crypto.seed_bytes]u8) [len]u8 {
    var out: [len]u8 = undefined;
    defer std.crypto.secureZero(u8, &out);
    var hasher = std.crypto.hash.Blake3.initKdf(domain, .{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hasher));
    hasher.update(&session_seed);
    hasher.final(&out);
    return out;
}
