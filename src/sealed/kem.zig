//! ML-KEM-1024 for the handshake's hybrid forward secrecy tokens (ADR-0081).
//!
//! Each side does its lattice work once and holds only what its next
//! message needs. The dialer derives its key pair for message one and keeps
//! the encoded secret key. The answerer encapsulates as it reads that
//! message and keeps the ciphertext and the shared secret for message two.
//! `noise.zig` owns where each value enters the transcript.

const std = @import("std");

const MlKem = std.crypto.kem.ml_kem.MLKem1024;

pub const public_bytes: usize = MlKem.PublicKey.encoded_length;
pub const ciphertext_bytes: usize = MlKem.ciphertext_length;
pub const shared_bytes: usize = MlKem.shared_length;

/// Width of the seed one side's ML-KEM randomness comes from. The dialer's
/// key pair uses all of it, and an encapsulation its first
/// `MlKem.encaps_seed_length` bytes.
pub const seed_bytes: usize = MlKem.seed_length;

/// What one side holds between its handshake steps. The handshake's role
/// and stage say which field is live, and `wipe` zeroes them all.
pub const Held = extern union {
    /// Either side, before message one.
    seed: [seed_bytes]u8,
    /// The dialer, until message two arrives: its encoded secret key.
    secret: [MlKem.SecretKey.encoded_length]u8,
    /// The answerer, until it writes message two.
    reply: extern struct {
        ciphertext: [ciphertext_bytes]u8,
        shared: [shared_bytes]u8,
    },

    /// The dialer's message one: derive the pair from the seed, keep the
    /// secret key, and return the public key to send.
    pub fn offer(self: *Held) [public_bytes]u8 {
        var pair = MlKem.KeyPair.generateDeterministic(self.seed) catch |err| switch (err) {};
        defer std.crypto.secureZero(u8, std.mem.asBytes(&pair));
        self.secret = pair.secret_key.toBytes();
        return pair.public_key.toBytes();
    }

    /// The answerer reading message one: encapsulate to the dialer's key
    /// with the seed's randomness, and keep the reply.
    pub fn answer(self: *Held, public: *const [public_bytes]u8) error{KemKeyNonCanonical}!void {
        const key = MlKem.PublicKey.fromBytes(public) catch return error.KemKeyNonCanonical;
        var secret = key.encapsDeterministic(self.seed[0..MlKem.encaps_seed_length]);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
        self.reply = .{ .ciphertext = secret.ciphertext, .shared = secret.shared_secret };
    }

    /// The dialer reading message two: the shared secret `ciphertext`
    /// carries. ML-KEM answers a damaged ciphertext with an unrelated
    /// secret, never a refusal. Nothing is held after. The caller wipes
    /// the result.
    pub fn open(self: *Held, ciphertext: *const [ciphertext_bytes]u8) [shared_bytes]u8 {
        // The bytes are this side's own encoding from `offer`.
        var secret = MlKem.SecretKey.fromBytes(&self.secret) catch unreachable;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
        defer self.wipe();
        return secret.decaps(ciphertext) catch |err| switch (err) {};
    }

    pub fn wipe(self: *Held) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};
