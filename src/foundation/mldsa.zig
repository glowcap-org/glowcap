//! ML-DSA-87 (FIPS 204) through mldsa-native, the C implementation
//! `build.zig.zon` pins and `mldsa/glowcap_mldsa_config.h` configures.
//!
//! Zig's standard library also implements ML-DSA-87 and produces the same
//! bytes. It keeps its expanded keys and working vectors on the caller's
//! stack, several hundred kilobytes of it, and glowcap runs on whatever
//! thread an application calls it from. This implementation takes that
//! memory from a `Scratch` the caller owns, so a call needs a few kilobytes
//! of stack and allocates nothing.

const std = @import("std");

pub const seed_bytes: usize = 32;
pub const nonce_bytes: usize = 32;
pub const public_bytes: usize = 2592;
pub const secret_bytes: usize = 4896;
pub const signature_bytes: usize = 4627;

/// Working memory for one call at a time. The library takes its large
/// buffers from the block, wipes each before giving it back, and leaves
/// nothing held between calls. A `Scratch` is not safe to share between
/// threads that call at the same time.
pub const Scratch = struct {
    block: [bytes]u8 align(alignment),
    /// The most any call has held, for the test that proves `bytes` holds
    /// every operation.
    peak: usize,

    /// Room for the largest operation, signing, whose buffers total
    /// `MLD_TOTAL_ALLOC_87_SIGN` (107,200) before alignment padding.
    pub const bytes: usize = 108 * 1024;
    const alignment = 32;

    /// Write an unused scratch into `self`, which is too large to return
    /// by value on a small stack.
    pub fn init(self: *Scratch) void {
        self.peak = 0;
    }

    fn lend(self: *Scratch) Lent {
        return .{ .base = &self.block, .len = bytes, .used = 0, .peak = self.peak };
    }

    fn settle(self: *Scratch, lent: Lent) void {
        std.debug.assert(lent.used == 0);
        self.peak = lent.peak;
    }
};

/// `struct glowcap_mldsa_scratch` in `mldsa/glowcap_mldsa_config.h`.
const Lent = extern struct {
    base: [*]u8,
    len: usize,
    used: usize,
    peak: usize,
};

/// The domain prefix FIPS 204 puts before a message signed with no context
/// string: the pure-signing marker, then a zero context length.
const no_context = [2]u8{ 0, 0 };

extern fn glowcapmldsa_keypair_internal(public: *[public_bytes]u8, secret: *[secret_bytes]u8, seed: *const [seed_bytes]u8, lent: *Lent) c_int;
extern fn glowcapmldsa_signature_internal(signature: *[signature_bytes]u8, message: [*]const u8, message_len: usize, prefix: [*]const u8, prefix_len: usize, nonce: *const [nonce_bytes]u8, secret: *const [secret_bytes]u8, external_mu: c_int, lent: *Lent) c_int;
extern fn glowcapmldsa_verify_internal(signature: *const [signature_bytes]u8, message: [*]const u8, message_len: usize, prefix: [*]const u8, prefix_len: usize, public: *const [public_bytes]u8, external_mu: c_int, lent: *Lent) c_int;

/// Derive the key pair `seed` names. The same seed always gives the same
/// pair. The caller wipes `secret`.
pub fn keyPair(scratch: *Scratch, seed: *const [seed_bytes]u8, public: *[public_bytes]u8, secret: *[secret_bytes]u8) void {
    var lent = scratch.lend();
    const status = glowcapmldsa_keypair_internal(public, secret, seed, &lent);
    scratch.settle(lent);
    // The only refusal is a scratch too small, and `Scratch.bytes` is fixed.
    std.debug.assert(status == 0);
}

/// Sign `message` with no context string. `nonce` is fresh secret randomness
/// that hedges the signature. The same key, message, and nonce give the same
/// signature.
pub fn sign(scratch: *Scratch, secret: *const [secret_bytes]u8, message: []const u8, nonce: *const [nonce_bytes]u8, signature: *[signature_bytes]u8) void {
    var lent = scratch.lend();
    const status = glowcapmldsa_signature_internal(signature, message.ptr, message.len, &no_context, no_context.len, nonce, secret, 0, &lent);
    scratch.settle(lent);
    // A scratch too small cannot happen with a fixed `Scratch.bytes`, and
    // the library's bound on signing attempts fails less than once in 2^256.
    std.debug.assert(status == 0);
}

/// Check `signature` over `message` under `public`. Any byte string of the
/// right lengths is accepted as input and refused unless it verifies.
pub fn verify(scratch: *Scratch, public: *const [public_bytes]u8, message: []const u8, signature: *const [signature_bytes]u8) error{SignatureVerificationFailed}!void {
    var lent = scratch.lend();
    const status = glowcapmldsa_verify_internal(signature, message.ptr, message.len, &no_context, no_context.len, public, 0, &lent);
    scratch.settle(lent);
    if (status != 0) return error.SignatureVerificationFailed;
}
