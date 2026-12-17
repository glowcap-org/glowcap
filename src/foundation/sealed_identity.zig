//! Identity binding for ADR-0041's Noise channel.
//!
//! Noise authenticates X25519 static keys. Glowcap names peers with Ed25519, so
//! the handshake payload proves the exact Ed25519 encoding, role, initial
//! transcript, and authenticated X25519 static together. This module owns that
//! statement and the transport/designator prologue that frames it (`buildPrologue`).
//! `sealed.zig` owns stream progression and record storage.

const std = @import("std");

const crypto = @import("crypto.zig");
const mldsa = @import("mldsa.zig");
const noise = @import("noise.zig");

/// The byte joining transport symbol and responder designator in the Noise
/// prologue. Neither input may contain zero, so the split is unambiguous.
const prologue_separator: u8 = 0;

pub const proof_bytes: usize = crypto.peer_key_bytes + crypto.signature_bytes;

/// The longest transport symbol a prologue holds. A Host refuses a
/// sealed-channel transport profile past this bound when it is defined, so
/// `TransportTooLong` names a symbol that never passed that door.
pub const max_transport_bytes: usize = 32;

/// A transport symbol at its bound, the separator, and a designator.
pub const prologue_max_bytes: usize = max_transport_bytes + 1 + crypto.PeerKey.designator_len;

const proof_domain = "glowcap sealed identity proof v1";
const statement_bytes = proof_domain.len + 1 + noise.key_bytes +
    crypto.peer_key_bytes + noise.key_bytes;

fn statement(
    role: noise.Role,
    context: [noise.key_bytes]u8,
    identity: crypto.PeerKey,
    static: [noise.key_bytes]u8,
) [statement_bytes]u8 {
    var out: [statement_bytes]u8 = undefined;
    var at: usize = 0;
    @memcpy(out[at..][0..proof_domain.len], proof_domain);
    at += proof_domain.len;
    out[at] = @backingInt(role);
    at += 1;
    @memcpy(out[at..][0..context.len], &context);
    at += context.len;
    @memcpy(out[at..][0..identity.bytes.len], &identity.bytes);
    at += identity.bytes.len;
    @memcpy(out[at..][0..static.len], &static);
    return out;
}

pub fn makeProof(
    identity: *const crypto.SecretKey,
    role: noise.Role,
    static: [noise.key_bytes]u8,
    context: [noise.key_bytes]u8,
) [proof_bytes]u8 {
    const public = identity.publicKey();
    const signed = statement(role, context, public, static);
    const signature = crypto.sign(identity, &signed);
    var out: [proof_bytes]u8 = undefined;
    out[0..crypto.peer_key_bytes].* = public.bytes;
    out[crypto.peer_key_bytes..].* = signature.bytes;
    return out;
}

pub fn verifyProof(
    proof: []const u8,
    role: noise.Role,
    context: [noise.key_bytes]u8,
    static: [noise.key_bytes]u8,
    expected: ?crypto.PeerKey,
) error{IdentityMismatch}!crypto.PeerKey {
    if (proof.len != proof_bytes) return error.IdentityMismatch;
    const peer = crypto.PeerKey.fromBytes(proof[0..crypto.peer_key_bytes].*);
    if (expected) |key| {
        if (!peer.eql(key)) return error.IdentityMismatch;
    }
    const mapped = crypto.x25519FromPeerKey(peer) orelse return error.IdentityMismatch;
    if (!std.mem.eql(u8, &mapped, &static)) return error.IdentityMismatch;
    const signature = crypto.Signature.fromBytes(
        proof[crypto.peer_key_bytes..][0..crypto.signature_bytes].*,
    );
    const signed = statement(role, context, peer, static);
    crypto.verify(peer, &signed, signature) catch return error.IdentityMismatch;
    return peer;
}

pub fn buildPrologue(
    buf: *[prologue_max_bytes]u8,
    transport: []const u8,
    designator: *const [crypto.PeerKey.designator_len]u8,
) error{TransportTooLong}![]const u8 {
    if (transport.len > max_transport_bytes) return error.TransportTooLong;
    @memcpy(buf[0..transport.len], transport);
    buf[transport.len] = prologue_separator;
    @memcpy(buf[transport.len + 1 ..][0..designator.len], designator);
    return buf[0 .. transport.len + 1 + designator.len];
}

pub const ml_dsa_public_bytes: usize = mldsa.public_bytes;
pub const ml_dsa_signature_bytes: usize = mldsa.signature_bytes;

/// Working memory for checking a hybrid proof. `SealedIdentity.scratch` is
/// one, and a Host's handshakes share it because they run one at a time.
pub const Scratch = mldsa.Scratch;

/// Width of the hybrid identity payload (ADR-0082): the Ed25519 key and
/// signature, then the ML-DSA-87 key and signature.
pub const hybrid_proof_bytes: usize = proof_bytes + ml_dsa_public_bytes + ml_dsa_signature_bytes;

const ml_dsa_seed_context = "glowcap identity ml-dsa-87 v1";
const fingerprint_context = "glowcap identity fingerprint v1";
const hybrid_proof_domain = "glowcap sealed identity proof v2";
const hybrid_statement_bytes = hybrid_proof_domain.len + 1 + noise.key_bytes +
    crypto.peer_key_bytes + noise.key_bytes + crypto.ml_dsa_fingerprint_bytes;

/// The fingerprint a sealed peer's name carries: a hash of both public keys,
/// so one Ed25519 key under two ML-DSA keys is two names.
pub fn fingerprint(
    ed25519: crypto.PeerKey,
    ml_dsa_public: *const [ml_dsa_public_bytes]u8,
) [crypto.ml_dsa_fingerprint_bytes]u8 {
    var out: [crypto.ml_dsa_fingerprint_bytes]u8 = undefined;
    var hasher = std.crypto.hash.Blake3.initKdf(fingerprint_context, .{});
    hasher.update(&ed25519.bytes);
    hasher.update(ml_dsa_public);
    hasher.final(&out);
    return out;
}

/// Both signing keys of a peer on the sealed transports (ADR-0082). The
/// ML-DSA-87 pair is derived from the Ed25519 seed, so an identity is still
/// one stored seed. It lives on the heap because it holds the working memory
/// ML-DSA signs in, so signing and checking a proof allocate nothing.
pub const SealedIdentity = struct {
    ed25519: crypto.SecretKey,
    ml_dsa_secret: [mldsa.secret_bytes]u8,
    ml_dsa_public: [ml_dsa_public_bytes]u8,
    key: crypto.HybridPeerKey,
    scratch: Scratch,

    /// Derive the ML-DSA pair and the name. An allocation refusal has
    /// committed nothing.
    pub fn create(gpa: std.mem.Allocator, identity: *const crypto.SecretKey) std.mem.Allocator.Error!*SealedIdentity {
        const self = try gpa.create(SealedIdentity);
        var seed: [mldsa.seed_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        var hasher = std.crypto.hash.Blake3.initKdf(ml_dsa_seed_context, .{});
        defer std.crypto.secureZero(u8, std.mem.asBytes(&hasher));
        var identity_seed = identity.seed();
        defer std.crypto.secureZero(u8, &identity_seed);
        hasher.update(&identity_seed);
        hasher.final(&seed);
        self.scratch.init();
        mldsa.keyPair(&self.scratch, &seed, &self.ml_dsa_public, &self.ml_dsa_secret);
        self.ed25519 = identity.*;
        self.key = .{
            .ed25519 = identity.publicKey(),
            .ml_dsa_fingerprint = fingerprint(identity.publicKey(), &self.ml_dsa_public),
        };
        return self;
    }

    /// Wipe both signing keys and free the block.
    pub fn destroy(self: *SealedIdentity, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
        gpa.destroy(self);
    }
};

fn hybridStatement(
    role: noise.Role,
    transcript: [noise.key_bytes]u8,
    key: crypto.HybridPeerKey,
    static: [noise.key_bytes]u8,
) [hybrid_statement_bytes]u8 {
    var out: [hybrid_statement_bytes]u8 = undefined;
    var at: usize = 0;
    for ([_][]const u8{
        hybrid_proof_domain, &.{@backingInt(role)}, &transcript,
        &key.ed25519.bytes,  &static,               &key.ml_dsa_fingerprint,
    }) |field| {
        @memcpy(out[at..][0..field.len], field);
        at += field.len;
    }
    std.debug.assert(at == out.len);
    return out;
}

/// Write this side's hybrid proof into `out`. `static` is the signer's own
/// X25519 static, and `transcript` is `noise.HandshakeState.payloadTranscript`
/// after the tokens of the message that will carry the proof, so the proof
/// is good for that handshake alone. `ml_dsa_rnd` is fresh secret randomness
/// for the hedged ML-DSA signature. Signing works in `identity.scratch`.
pub fn makeHybridProof(
    identity: *SealedIdentity,
    role: noise.Role,
    static: [noise.key_bytes]u8,
    transcript: [noise.key_bytes]u8,
    ml_dsa_rnd: [mldsa.nonce_bytes]u8,
    out: *[hybrid_proof_bytes]u8,
) void {
    const signed = hybridStatement(role, transcript, identity.key, static);
    out[0..crypto.peer_key_bytes].* = identity.key.ed25519.bytes;
    out[crypto.peer_key_bytes..proof_bytes].* = crypto.sign(&identity.ed25519, &signed).bytes;
    out[proof_bytes..][0..ml_dsa_public_bytes].* = identity.ml_dsa_public;
    mldsa.sign(&identity.scratch, &identity.ml_dsa_secret, &signed, &ml_dsa_rnd, out[proof_bytes + ml_dsa_public_bytes ..]);
}

/// Check the far side's hybrid proof and return the name it proved.
/// `transcript` is this side's `payloadTranscript` for the message that
/// carried the proof, `static` the X25519 static Noise authenticated for the
/// far side, and `expected` the name a dial demanded. Every refusal is
/// `IdentityMismatch`. Checking works in `scratch`.
pub fn verifyHybridProof(
    scratch: *Scratch,
    proof: *const [hybrid_proof_bytes]u8,
    role: noise.Role,
    transcript: [noise.key_bytes]u8,
    static: [noise.key_bytes]u8,
    expected: ?crypto.HybridPeerKey,
) error{IdentityMismatch}!crypto.HybridPeerKey {
    const ed25519 = crypto.PeerKey.fromBytes(proof[0..crypto.peer_key_bytes].*);
    if (expected) |want| {
        if (!ed25519.eql(want.ed25519)) return error.IdentityMismatch;
    }
    const mapped = crypto.x25519FromPeerKey(ed25519) orelse return error.IdentityMismatch;
    if (!std.mem.eql(u8, &mapped, &static)) return error.IdentityMismatch;
    const ml_dsa_public = proof[proof_bytes..][0..ml_dsa_public_bytes];
    const key: crypto.HybridPeerKey = .{
        .ed25519 = ed25519,
        .ml_dsa_fingerprint = fingerprint(ed25519, ml_dsa_public),
    };
    if (expected) |want| {
        if (!key.eql(want)) return error.IdentityMismatch;
    }
    const signed = hybridStatement(role, transcript, key, static);
    const ed25519_signature = crypto.Signature.fromBytes(proof[crypto.peer_key_bytes..proof_bytes].*);
    crypto.verify(ed25519, &signed, ed25519_signature) catch return error.IdentityMismatch;
    mldsa.verify(scratch, ml_dsa_public, &signed, proof[proof_bytes + ml_dsa_public_bytes ..]) catch
        return error.IdentityMismatch;
    return key;
}
