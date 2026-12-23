//! The Ed25519, SHA-256, and X25519 work that OCapN's signatures and the sealed
//! channel need, and nothing more.
//!
//! Four jobs: sign the `acceptable-location-sig` that rides on
//! `op:start-session`, sign and check the `desc:sig-envelope` certificates a
//! handoff carries, derive a peer's and a session's identity using the
//! double-SHA256 the CapTP spec calls for (`PeerId` and `SessionId`), and carry
//! a durable Ed25519 key across to X25519 for the Noise handshake in
//! the `sealed` layer. The conversions sit beside the key types, so `noise` speaks raw
//! 32-byte X25519 material and never sees an Ed25519 key.
//!
//! All of it is pure math: no allocation, no I/O, no global state, and it
//! builds for `wasm32` as-is. Fresh randomness is absent, because entropy is
//! I/O and stays at the adapter boundary. Callers supply a 32-byte seed
//! (`SecretKey.fromSeed`) and a gift id. Turning these keys and signatures into
//! Syrup is the codec's job.

const std = @import("std");

const id = @import("foundation").id;

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const X25519 = std.crypto.dh.X25519;

/// Width in bytes of an Ed25519 raw public key (the `q` value in the
/// OCapN-spec gcrypt s-expression form).
pub const peer_key_bytes: usize = Ed25519.PublicKey.encoded_length;

/// Width in bytes of an Ed25519 raw signature (`r || s`).
pub const signature_bytes: usize = Ed25519.Signature.encoded_length;

/// Width in bytes of the 32-byte secret seed a `SecretKey` is reconstructed
/// from.
pub const seed_bytes: usize = Ed25519.KeyPair.seed_length;

/// The ways verification can go wrong. Signing and deriving a key from a good
/// seed can't fail, so everything here is about checking someone else's bytes.
pub const CryptoError = error{
    /// The signature does not match what `pubkey` would produce for `payload`.
    InvalidSignature,
    /// The public-key bytes do not decode to a point on the Ed25519 curve.
    MalformedKey,
    /// The signature bytes do not structurally form an Ed25519 signature.
    MalformedSignature,
};

/// Decode exactly 64 lowercase hex digits, the one form a designator prints
/// a 32-byte value in.
fn lowerHex32(text: *const [64]u8) ?[32]u8 {
    var out: [32]u8 = undefined;
    for (&out, 0..) |*byte, i| {
        const hi = hexNibble(text[i * 2]) orelse return null;
        const lo = hexNibble(text[i * 2 + 1]) orelse return null;
        byte.* = hi << 4 | lo;
    }
    return out;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

/// Width of the ML-DSA-87 key fingerprint in a sealed peer's name (ADR-0082).
pub const ml_dsa_fingerprint_bytes: usize = 32;

/// A peer's name on the sealed transports (ADR-0082): its Ed25519 key and a
/// fingerprint of its ML-DSA-87 public key. `sealed_identity.fingerprint`
/// computes the fingerprint, and only a completed sealed handshake proves one.
pub const HybridPeerKey = struct {
    ed25519: PeerKey,
    ml_dsa_fingerprint: [ml_dsa_fingerprint_bytes]u8,

    /// Width of the designator: the Ed25519 key, then the fingerprint, each
    /// as lowercase hex.
    pub const designator_len: usize = PeerKey.designator_len + ml_dsa_fingerprint_bytes * 2;

    pub fn toDesignator(self: HybridPeerKey) [designator_len]u8 {
        return self.ed25519.toDesignator() ++ std.fmt.bytesToHex(self.ml_dsa_fingerprint, .lower);
    }

    /// Strict like `PeerKey.fromDesignator`: exactly `designator_len`
    /// lowercase hex characters, so a name has one form.
    pub fn fromDesignator(designator: []const u8) ?HybridPeerKey {
        if (designator.len != designator_len) return null;
        return .{
            .ed25519 = .{ .bytes = lowerHex32(designator[0..PeerKey.designator_len]) orelse return null },
            .ml_dsa_fingerprint = lowerHex32(designator[PeerKey.designator_len..][0 .. ml_dsa_fingerprint_bytes * 2]) orelse return null,
        };
    }

    pub fn eql(self: HybridPeerKey, other: HybridPeerKey) bool {
        return self.ed25519.eql(other.ed25519) and
            std.mem.eql(u8, &self.ml_dsa_fingerprint, &other.ml_dsa_fingerprint);
    }

    pub fn name(self: HybridPeerKey) DurableName {
        return .{ .ed25519 = self.ed25519, .ml_dsa_fingerprint = self.ml_dsa_fingerprint };
    }
};

/// A peer's durable name as a locator's designator carries it (ADR-0082):
/// an Ed25519 key, and an ML-DSA fingerprint when the designator has one.
pub const DurableName = struct {
    ed25519: PeerKey,
    ml_dsa_fingerprint: ?[ml_dsa_fingerprint_bytes]u8,

    pub const max_designator_len: usize = HybridPeerKey.designator_len;

    /// The length decides the form: `PeerKey.designator_len` characters name
    /// an Ed25519 key alone and `HybridPeerKey.designator_len` name both.
    /// Whether a transport takes that form is its profile's question.
    pub fn fromDesignator(designator: []const u8) ?DurableName {
        return switch (designator.len) {
            PeerKey.designator_len => .{
                .ed25519 = PeerKey.fromDesignator(designator) orelse return null,
                .ml_dsa_fingerprint = null,
            },
            HybridPeerKey.designator_len => (HybridPeerKey.fromDesignator(designator) orelse return null).name(),
            else => null,
        };
    }

    /// Write this name's designator into `buf` and return the written part.
    pub fn writeDesignator(self: DurableName, buf: *[max_designator_len]u8) []const u8 {
        buf[0..PeerKey.designator_len].* = self.ed25519.toDesignator();
        const fingerprint = self.ml_dsa_fingerprint orelse return buf[0..PeerKey.designator_len];
        buf[PeerKey.designator_len..].* = std.fmt.bytesToHex(fingerprint, .lower);
        return buf;
    }

    pub fn eql(self: DurableName, other: DurableName) bool {
        if (!self.ed25519.eql(other.ed25519)) return false;
        const left = self.ml_dsa_fingerprint orelse return other.ml_dsa_fingerprint == null;
        const right = other.ml_dsa_fingerprint orelse return false;
        return std.mem.eql(u8, &left, &right);
    }

    /// Whether two names can be one peer's: the Ed25519 keys are equal, and
    /// the fingerprints are equal when both carry one. A dial's demand and a
    /// hello's claim are held to this.
    pub fn agrees(self: DurableName, other: DurableName) bool {
        if (!self.ed25519.eql(other.ed25519)) return false;
        const left = self.ml_dsa_fingerprint orelse return true;
        const right = other.ml_dsa_fingerprint orelse return true;
        return std.mem.eql(u8, &left, &right);
    }

    /// Whether channel evidence `evidence` proves a peer holds `wanted`: the
    /// Ed25519 keys are equal and, when `wanted` carries a fingerprint, the
    /// evidence carries the same one. Evidence with a fingerprint therefore
    /// proves the shorter name, and never the reverse.
    pub fn proves(evidence: DurableName, wanted: DurableName) bool {
        if (!evidence.ed25519.eql(wanted.ed25519)) return false;
        const fingerprint = wanted.ml_dsa_fingerprint orelse return true;
        const held = evidence.ml_dsa_fingerprint orelse return false;
        return std.mem.eql(u8, &held, &fingerprint);
    }
};

/// A per-session Ed25519 public key: the raw 32-byte `q` value.
///
/// It only ever checks signatures. A key never grants authority. That
/// always lives in a `Reference`.
pub const PeerKey = struct {
    bytes: [peer_key_bytes]u8,

    /// Width in bytes of a key designator: the key printed as lowercase hex,
    /// two characters per key byte.
    pub const designator_len: usize = peer_key_bytes * 2;

    /// This key as a durable name with no fingerprint, the name every
    /// transport but the sealed ones gives a peer.
    pub fn name(self: PeerKey) DurableName {
        return .{ .ed25519 = self, .ml_dsa_fingerprint = null };
    }

    pub fn fromBytes(bytes: [peer_key_bytes]u8) PeerKey {
        return .{ .bytes = bytes };
    }

    /// This key as a locator designator: exactly `designator_len` lowercase hex
    /// digits. This is the one canonical spelling a key-designator transport
    /// (iroh's node id, keyed TCP's listener designator) prints and parses, so
    /// the two ends of a dial can never disagree on what a key looks like.
    pub fn toDesignator(self: PeerKey) [designator_len]u8 {
        return std.fmt.bytesToHex(self.bytes, .lower);
    }

    /// Parse a locator designator back into a key, or null when `designator`
    /// is not the canonical spelling. Strict: exactly
    /// `designator_len` characters, lowercase hex only, so a designator either
    /// round-trips through `toDesignator` byte-for-byte or is refused. There
    /// is no second form for a dialer to alias a key under.
    pub fn fromDesignator(designator: []const u8) ?PeerKey {
        if (designator.len != designator_len) return null;
        return .{ .bytes = lowerHex32(designator[0..designator_len]) orelse return null };
    }

    /// Pull a fixed-size key out of a borrowed wire slice, like a decoded
    /// `session_pubkey`. Ed25519 keys are a fixed 32 bytes, so going from a slice
    /// to a `[32]u8` means one small copy. It happens here, behind the length
    /// check, so callers get to keep passing slices around.
    pub fn fromSlice(bytes: []const u8) CryptoError!PeerKey {
        if (bytes.len != peer_key_bytes) return CryptoError.MalformedKey;
        return fromBytes(bytes[0..peer_key_bytes].*);
    }

    pub fn asBytes(self: *const PeerKey) []const u8 {
        return self.bytes[0..];
    }

    pub fn eql(self: PeerKey, other: PeerKey) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

/// A 64-byte Ed25519 signature (`r || s` per RFC 8032).
pub const Signature = struct {
    bytes: [signature_bytes]u8,

    pub fn fromBytes(bytes: [signature_bytes]u8) Signature {
        return .{ .bytes = bytes };
    }

    /// Build a fixed-size signature from its two borrowed halves, `r` and `s`.
    /// An Ed25519 signature is `r || s` (RFC 8032), which is the shape the Syrup
    /// `sig-val` view hands you. Same fixed-width copy as `PeerKey.fromSlice`.
    /// Here the two 32-byte halves get joined into one 64-byte value.
    pub fn fromParts(r: []const u8, s: []const u8) CryptoError!Signature {
        const half = signature_bytes / 2;
        if (r.len != half or s.len != half) return CryptoError.MalformedSignature;
        var out: [signature_bytes]u8 = undefined;
        out[0..half].* = r[0..half].*;
        out[half..].* = s[0..half].*;
        return .{ .bytes = out };
    }

    /// Pull a fixed-size signature out of a borrowed wire slice (a raw `r || s`
    /// signature field). Mirrors `PeerKey.fromSlice`: one 64-byte copy behind
    /// the length check, so callers keep passing slices and map the typed error
    /// to their own context.
    pub fn fromSlice(bytes: []const u8) CryptoError!Signature {
        if (bytes.len != signature_bytes) return CryptoError.MalformedSignature;
        return .{ .bytes = bytes[0..signature_bytes].* };
    }

    pub fn asBytes(self: *const Signature) []const u8 {
        return self.bytes[0..];
    }
};

/// The secret half of an Ed25519 key pair.
///
/// You build one from a 32-byte seed you supply (`fromSeed`). The seed is where
/// entropy lives: making a fresh one needs randomness, and the core doesn't do
/// randomness. If you need to carry the key across a boundary, `seed` hands the
/// bytes back out. That's a named call, so copying key material
/// never happens by accident.
///
/// A `SecretKey` does not zeroize itself, and the signing paths take it by value.
/// Secret hygiene is the host's: the driver wipes the transient per-connection
/// seed it draws, and a host holding a longer-lived secret wipes its own storage
/// with `std.crypto.secureZero`. The core keeps no hidden copy.
pub const SecretKey = struct {
    keypair: Ed25519.KeyPair,

    /// Rebuild a secret key from a 32-byte seed. Where the seed came from is on
    /// you. Nothing here checks it.
    ///
    /// This can't fail. Deterministic generation from any 32-byte seed always
    /// yields a valid key pair, and the `unreachable` says exactly that: the
    /// identity-element error underneath can't happen for a clamped Ed25519 seed.
    pub fn fromSeed(bytes: [seed_bytes]u8) SecretKey {
        const keypair = Ed25519.KeyPair.generateDeterministic(bytes) catch unreachable;
        return .{ .keypair = keypair };
    }

    /// Hand back the 32-byte seed, so you can rebuild this key later with `fromSeed`.
    pub fn seed(self: *const SecretKey) [seed_bytes]u8 {
        return self.keypair.secret_key.seed();
    }

    /// Get the matching public key. It's cheap. Ed25519 keeps it on the pair.
    pub fn publicKey(self: *const SecretKey) PeerKey {
        return .{ .bytes = self.keypair.public_key.toBytes() };
    }
};

/// A raw X25519 key pair: the shape the Noise handshake in `noise.zig` works
/// in. It is plain Diffie-Hellman material, never a signing key, and it never
/// appears in a locator. A peer's durable identity stays the Ed25519
/// `PeerKey`, and this is that identity carried across the birational map for
/// one handshake's key agreement.
pub const X25519KeyMaterial = struct {
    secret: [X25519.secret_length]u8,
    public: [X25519.public_length]u8,

    /// Derive the pair from a raw 32-byte X25519 secret. Clamping makes every
    /// secret a nonzero multiple of the base point, so no secret fails.
    pub fn fromSecret(secret: [X25519.secret_length]u8) X25519KeyMaterial {
        return .{ .secret = secret, .public = X25519.recoverPublicKey(secret) };
    }
};

/// Carry a peer's durable Ed25519 public key to its X25519 form, the value the
/// Noise initiator needs before the first message: `XK` encrypts to the
/// responder's static, and the designator a dialer already holds is the
/// Ed25519 key this maps. Null when the bytes are not a curve point.
///
/// The map loses the Edwards sign bit, so it does not invert uniquely: an
/// X25519 point learned from a handshake cannot be turned back into the
/// Ed25519 designator. The sealed handshake therefore carries the exact
/// Ed25519 key plus a signature binding it to this mapped static and the
/// handshake context. Equality of mapped points alone is never identity proof.
pub fn x25519FromPeerKey(key: PeerKey) ?[X25519.public_length]u8 {
    // tolerant: a key that is not a curve point has no X25519 form, which null says.
    const ed = Ed25519.PublicKey.fromBytes(key.bytes) catch return null;
    // tolerant: a point with no Montgomery form has no X25519 key, which null says.
    return X25519.publicKeyFromEd25519(ed) catch null;
}

/// Carry a durable Ed25519 secret key to X25519 material, the responder's
/// static for the Noise handshake. Same map as `x25519FromPeerKey` on the
/// public half, so the two ends of a dial agree on what the responder's
/// X25519 key is. Null only for a degenerate key that maps to the identity
/// element, which a key built from a valid seed does not.
pub fn x25519FromSecretKey(secret: *const SecretKey) ?X25519KeyMaterial {
    // tolerant: a secret with no X25519 form is refused by null.
    var pair = X25519.KeyPair.fromEd25519(secret.keypair) catch return null;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&pair));
    return .{ .secret = pair.secret_key, .public = pair.public_key };
}

/// Sign `payload` with `secret` and get back an Ed25519 signature.
///
/// For the `desc:sig-envelope` flows, hand in the Syrup-canonical bytes of the
/// inner object. You canonicalize before you call this, not after.
///
/// This can't fail. Signing with a well-formed key pair always works, and the
/// `unreachable` says exactly that: the errors underneath (a key mismatch, an
/// identity element) can't happen for a key built from a valid seed.
pub fn sign(secret: *const SecretKey, payload: []const u8) Signature {
    const sig = secret.keypair.sign(payload, null) catch unreachable;
    return .{ .bytes = sig.toBytes() };
}

/// Check that `sig` really is `pubkey`'s signature over `payload`.
///
/// You get `CryptoError.MalformedKey` if the public-key bytes aren't a point on
/// the curve, or name a point of low order, and `CryptoError.InvalidSignature`
/// if they're shaped right but just don't match.
///
/// The key is a peer's claim, so two checks go beyond what RFC 8032 asks of a
/// verifier. A low-order point is refused: every signature under one is
/// forgeable by anyone, so a peer naming one as its key, or as a handoff's
/// recipient, names a key the whole world holds. The equation is then checked
/// without the cofactor (`verifyStrict`), so a signature with a small-order
/// component is refused too. Both accept everything an RFC 8032 signer
/// produces, so interop with Goblins and the conformance suite is unchanged.
pub fn verify(pubkey: PeerKey, payload: []const u8, sig: Signature) CryptoError!void {
    const key = Ed25519.PublicKey.fromBytes(pubkey.bytes) catch
        return CryptoError.MalformedKey;
    const point = Ed25519.Curve.fromBytes(key.bytes) catch return CryptoError.MalformedKey;
    point.rejectLowOrder() catch return CryptoError.MalformedKey;
    const signature = Ed25519.Signature.fromBytes(sig.bytes);
    signature.verifyStrict(payload, key) catch return CryptoError.InvalidSignature;
}

/// Work out the OCapN Public Identifier for a `PeerKey`.
///
/// The CapTP spec spells out two steps. First, write the public key as the
/// gcrypt s-expression `[public-key [ecc [curve Ed25519] [flags eddsa] [q
/// q_value]]]`. Then hash that twice with SHA256. That double hash is exactly
/// what Goblins-Racket's `our-side-id` and the OCapN Python suite both do.
///
/// We hand-roll the serialization right here, against the Syrup byte spec, so
/// `foundation` doesn't have to depend on a codec. It comes out byte-for-byte
/// identical to what the Syrup codec would produce for the same s-expression,
/// and an oracle fixture pins that byte-for-byte.
pub fn derivePublicIdentifier(key: PeerKey) id.PeerId {
    // Stream the gcrypt s-expression straight into SHA256: each structural
    // token and the raw `q` bytes are hashed in place. No staging buffer, so
    // the key bytes are never copied, `update` reads them where they sit.
    var hasher = Sha256.init(.{});
    hasher.update("[");
    updateSymbol(&hasher, "public-key");
    hasher.update("[");
    updateSymbol(&hasher, "ecc");
    hasher.update("[");
    updateSymbol(&hasher, "curve");
    updateSymbol(&hasher, "Ed25519");
    hasher.update("]");
    hasher.update("[");
    updateSymbol(&hasher, "flags");
    updateSymbol(&hasher, "eddsa");
    hasher.update("]");
    hasher.update("[");
    updateSymbol(&hasher, "q");
    updateByteString(&hasher, key.asBytes());
    hasher.update("]");
    hasher.update("]");
    hasher.update("]");

    var inner: [Sha256.digest_length]u8 = undefined;
    hasher.final(&inner);
    const outer = sha256(inner[0..]);
    return id.PeerId.fromBytes(outer);
}

/// Combine two derived `PeerId`s into the `SessionId` of their direct session:
/// sort the pair byte-ascending so dial/answer order doesn't matter, then
/// double-SHA256 over `"prot0"` and the sorted ids. Because of the sort, both
/// ends land on the same value even though one side dialed and the other
/// answered. A caller holding raw keys composes this with
/// `derivePublicIdentifier` on each. The handoff layer, which already holds the
/// sides (each a `PeerId`), calls this directly, so the session a handoff names
/// can never drift from the one a handshake derives.
pub fn sessionIdFromPeerIds(peer_a: id.PeerId, peer_b: id.PeerId) id.SessionId {
    const a = peer_a.bytes;
    const b = peer_b.bytes;
    const first, const second = if (std.mem.order(u8, &a, &b) == .gt)
        .{ b, a }
    else
        .{ a, b };

    var hasher = Sha256.init(.{});
    hasher.update("prot0");
    hasher.update(&first);
    hasher.update(&second);
    var inner: [Sha256.digest_length]u8 = undefined;
    hasher.final(&inner);
    const outer = sha256(inner[0..]);
    return id.SessionId.fromBytes(outer);
}

fn sha256(data: []const u8) [Sha256.digest_length]u8 {
    var out: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(data, &out, .{});
    return out;
}

/// Hash a Syrup symbol (`<len>'<bytes>`) directly into `hasher`.
fn updateSymbol(hasher: *Sha256, sym: []const u8) void {
    updateLen(hasher, sym.len);
    hasher.update("'");
    hasher.update(sym);
}

/// Hash a Syrup byte string (`<len>:<bytes>`) directly into `hasher`.
fn updateByteString(hasher: *Sha256, bytes: []const u8) void {
    updateLen(hasher, bytes.len);
    hasher.update(":");
    hasher.update(bytes);
}

/// Hash a decimal length prefix. The digits are formatted into a small stack
/// buffer (a `usize` is at most 20 decimal digits) then streamed in. This is
/// integer-to-ASCII formatting, not a copy of any wire payload.
fn updateLen(hasher: *Sha256, len: usize) void {
    var buf: [20]u8 = undefined;
    const text = std.mem.print(&buf, "{d}", .{len}) catch unreachable;
    hasher.update(text);
}
