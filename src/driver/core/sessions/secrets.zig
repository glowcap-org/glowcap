//! The secrets a session shell is minted from: the seed it signs with, the
//! salt its wire-keyed tables hash under, and the seed the sealed channel's
//! Noise ephemeral starts from. Each is derived under its own domain, so
//! none is recoverable from another and no two uses of the root share bytes.
//! Split from `sessions.zig` by subject.

const std = @import("std");
const foundation = @import("foundation");

const host_mod = @import("../host.zig");

const Host = host_mod.Host;
const crypto = foundation.crypto;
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
pub fn noiseKemSeed(session_seed: [crypto.seed_bytes]u8) [foundation.noise.kem_seed_bytes]u8 {
    return derived(foundation.noise.kem_seed_bytes, "glowcap noise kem v1", session_seed);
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
