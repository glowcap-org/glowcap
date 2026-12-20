//! The hybrid sealed identity of ADR-0082: a peer's 128-character name, what
//! evidence proves a name, and the proof that signs a live handshake with an
//! Ed25519 key and an ML-DSA-87 key.
//!
//! The opponent in these tests can compute any X25519 or Ed25519 secret. It
//! is modeled by handing a test the victim's Ed25519 secret key and never its
//! `SealedIdentity`, whose ML-DSA key that opponent cannot derive.

const std = @import("std");
const glowcap = @import("glowcap");

const crypto = glowcap.crypto;
const noise = glowcap.sealed.noise;
const identity = glowcap.sealed.identity;

const gpa = std.testing.allocator;

/// Working memory for the side that checks a proof.
var checking: identity.Scratch = .{ .block = undefined, .peak = 0 };

const Side = struct {
    secret: crypto.SecretKey,
    sealed: *identity.SealedIdentity,
    static: crypto.X25519KeyMaterial,

    fn init(seed: u8) !Side {
        const secret = crypto.SecretKey.fromSeed(@splat(seed));
        return .{
            .secret = secret,
            .sealed = try identity.SealedIdentity.create(gpa, &secret),
            .static = crypto.x25519FromSecretKey(&secret).?,
        };
    }

    fn deinit(self: *Side) void {
        self.sealed.destroy(gpa);
    }
};

/// One Noise handshake between two sides, far enough to exchange proofs.
const Handshake = struct {
    dialer: noise.HandshakeState,
    answerer: noise.HandshakeState,
    wire: [16 * 1024]u8 = undefined,
    payload: [identity.hybrid_proof_bytes]u8 = undefined,

    fn init(dialer: *const Side, answerer: *const Side, fresh: u8) Handshake {
        const prologue = answerer.sealed.key.toDesignator();
        const dialer_e = crypto.X25519KeyMaterial.fromSecret(@splat(fresh));
        const answerer_e = crypto.X25519KeyMaterial.fromSecret(@splat(fresh +% 1));
        return .{
            .dialer = .initInitiator(&dialer.static, answerer.static.public, &dialer_e, &@splat(fresh +% 2), &prologue),
            .answerer = .initResponder(&answerer.static, &answerer_e, &@splat(fresh +% 3), &prologue),
        };
    }

    /// Message one, then the answerer's tokens for message two. Returns the
    /// transcript the answerer's proof signs.
    fn openToMessageTwo(self: *Handshake) ![noise.key_bytes]u8 {
        const one = try self.dialer.writeMessage(&.{}, &self.wire);
        _ = try self.answerer.readMessage(one, &self.payload);
        return self.answerer.payloadTranscript();
    }

    /// Send `proof` as message two and return the transcript the dialer
    /// checks it against.
    fn deliverMessageTwo(self: *Handshake, proof: *const [identity.hybrid_proof_bytes]u8) ![noise.key_bytes]u8 {
        const tokens = try self.answerer.writeTokens(&self.wire);
        const sealed = try self.answerer.writePayload(proof, self.wire[tokens..]);
        _ = try self.dialer.readMessage(self.wire[0 .. tokens + sealed.len], &self.payload);
        return self.dialer.payloadTranscript();
    }
};

const proof_vector_json = @embedFile("noise_vectors/sealed_identity_proof.json");

const ProofVector = struct {
    ed25519_seed: []const u8,
    role: []const u8,
    transcript: []const u8,
    x25519_static: []const u8,
    ml_dsa_seed: []const u8,
    ml_dsa_rnd: []const u8,
    designator: []const u8,
    statement: []const u8,
    proof: []const u8,
};

fn unhex(comptime len: usize, text: []const u8) ![len]u8 {
    var out: [len]u8 = undefined;
    try std.testing.expectEqual(len * 2, text.len);
    _ = try std.fmt.hexToBytes(&out, text);
    return out;
}

test "the proof matches the vector built from independent libraries" {
    const parsed = try std.json.parseFromSlice(ProofVector, gpa, proof_vector_json, .{});
    defer parsed.deinit();
    const vec = parsed.value;
    try std.testing.expectEqualStrings("responder", vec.role);

    const secret = crypto.SecretKey.fromSeed(try unhex(32, vec.ed25519_seed));
    const sealed = try identity.SealedIdentity.create(gpa, &secret);
    defer sealed.destroy(gpa);
    try std.testing.expectEqualStrings(vec.designator, &sealed.key.toDesignator());
    const static = crypto.x25519FromSecretKey(&secret).?.public;
    try std.testing.expectEqualSlices(u8, &try unhex(32, vec.x25519_static), &static);

    const transcript = try unhex(32, vec.transcript);
    const expected = try unhex(identity.hybrid_proof_bytes, vec.proof);
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(sealed, .responder, static, transcript, try unhex(32, vec.ml_dsa_rnd), &proof);
    try std.testing.expectEqualSlices(u8, &expected, &proof);
    const proved = try identity.verifyHybridProof(&checking, &expected, .responder, transcript, static, sealed.key);
    try std.testing.expect(proved.eql(sealed.key));
}

test "a hybrid designator has one form and round-trips" {
    var side = try Side.init(1);
    defer side.deinit();
    const text = side.sealed.key.toDesignator();
    try std.testing.expectEqual(128, text.len);
    try std.testing.expect(crypto.HybridPeerKey.fromDesignator(&text).?.eql(side.sealed.key));
    try std.testing.expectEqualStrings(&side.secret.publicKey().toDesignator(), text[0..64]);

    var upper = text;
    upper[100] = std.ascii.toUpper(if (std.ascii.isAlphabetic(upper[100])) upper[100] else 'a');
    try std.testing.expect(crypto.HybridPeerKey.fromDesignator(&upper) == null);
    try std.testing.expect(crypto.HybridPeerKey.fromDesignator(text[0..64]) == null);
    try std.testing.expect(crypto.HybridPeerKey.fromDesignator(text[0..127]) == null);
    try std.testing.expect(crypto.PeerKey.fromDesignator(&text) == null);
}

test "a durable name reads either length and writes back the same bytes" {
    var side = try Side.init(1);
    defer side.deinit();
    const long = side.sealed.key.toDesignator();
    var buf: [crypto.DurableName.max_designator_len]u8 = undefined;
    for ([_][]const u8{ &long, long[0..64] }) |text| {
        const name = crypto.DurableName.fromDesignator(text).?;
        try std.testing.expectEqualStrings(text, name.writeDesignator(&buf));
        try std.testing.expectEqual(text.len == 128, name.ml_dsa_fingerprint != null);
    }
    for ([_]usize{ 0, 63, 65, 127 }) |len| {
        try std.testing.expect(crypto.DurableName.fromDesignator(long[0..len]) == null);
    }
}

test "evidence proves a name only with the key and any fingerprint the name carries" {
    var peer = try Side.init(1);
    defer peer.deinit();
    var other = try Side.init(2);
    defer other.deinit();
    const full = peer.sealed.key.name();
    const key_only: crypto.DurableName = .{ .ed25519 = full.ed25519, .ml_dsa_fingerprint = null };
    // The opponent's name: the victim's Ed25519 key under its own ML-DSA key.
    const forged: crypto.DurableName = .{
        .ed25519 = full.ed25519,
        .ml_dsa_fingerprint = other.sealed.key.ml_dsa_fingerprint,
    };

    try std.testing.expect(full.proves(full));
    try std.testing.expect(full.proves(key_only));
    try std.testing.expect(key_only.proves(key_only));
    try std.testing.expect(forged.proves(key_only));
    try std.testing.expect(!key_only.proves(full));
    try std.testing.expect(!forged.proves(full));
    try std.testing.expect(!other.sealed.key.name().proves(full));
    try std.testing.expect(!other.sealed.key.name().proves(key_only));

    try std.testing.expect(full.eql(full));
    try std.testing.expect(!full.eql(key_only));
    try std.testing.expect(!key_only.eql(full));
    try std.testing.expect(!full.eql(forged));
}

test "the second key comes from the seed alone and each seed gives its own" {
    var first = try Side.init(1);
    defer first.deinit();
    var again = try Side.init(1);
    defer again.deinit();
    var other = try Side.init(2);
    defer other.deinit();
    try std.testing.expect(first.sealed.key.eql(again.sealed.key));
    try std.testing.expectEqualSlices(u8, &first.sealed.ml_dsa_public, &again.sealed.ml_dsa_public);
    try std.testing.expect(!std.mem.eql(u8, &first.sealed.ml_dsa_public, &other.sealed.ml_dsa_public));
    // The fingerprint covers both keys, so one ML-DSA key under another
    // Ed25519 key is another name.
    const moved = identity.fingerprint(other.secret.publicKey(), &first.sealed.ml_dsa_public);
    try std.testing.expect(!std.mem.eql(u8, &moved, &first.sealed.key.ml_dsa_fingerprint));
}

test "both sides prove themselves over the handshake they are in" {
    var dialer = try Side.init(1);
    defer dialer.deinit();
    var answerer = try Side.init(2);
    defer answerer.deinit();
    var hs = Handshake.init(&dialer, &answerer, 10);

    _ = try hs.openToMessageTwo();
    const tokens = try hs.answerer.writeTokens(&hs.wire);
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(answerer.sealed, .responder, answerer.static.public, hs.answerer.payloadTranscript(), @splat(7), &proof);
    const sealed = try hs.answerer.writePayload(&proof, hs.wire[tokens..]);
    const got = try hs.dialer.readMessage(hs.wire[0 .. tokens + sealed.len], &hs.payload);
    const proved = try identity.verifyHybridProof(&checking, got[0..identity.hybrid_proof_bytes], .responder, hs.dialer.payloadTranscript(), hs.dialer.remoteStatic().?, answerer.sealed.key);
    try std.testing.expect(proved.eql(answerer.sealed.key));

    const three = try hs.dialer.writeTokens(&hs.wire);
    identity.makeHybridProof(dialer.sealed, .initiator, dialer.static.public, hs.dialer.payloadTranscript(), @splat(8), &proof);
    const sealed_three = try hs.dialer.writePayload(&proof, hs.wire[three..]);
    const got_three = try hs.answerer.readMessage(hs.wire[0 .. three + sealed_three.len], &hs.payload);
    const learned = try identity.verifyHybridProof(&checking, got_three[0..identity.hybrid_proof_bytes], .initiator, hs.answerer.payloadTranscript(), hs.answerer.remoteStatic().?, null);
    try std.testing.expect(learned.eql(dialer.sealed.key));
}

test "a proof kept from one handshake is refused in the next" {
    var dialer = try Side.init(1);
    defer dialer.deinit();
    var answerer = try Side.init(2);
    defer answerer.deinit();

    // The opponent dials the answerer once and keeps the proof it is sent.
    var first = Handshake.init(&dialer, &answerer, 10);
    _ = try first.openToMessageTwo();
    _ = try first.answerer.writeTokens(&first.wire);
    var kept: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(answerer.sealed, .responder, answerer.static.public, first.answerer.payloadTranscript(), @splat(7), &kept);

    // It then answers a second dial as the answerer, which it can do up to
    // the payload because it holds the answerer's X25519 secret.
    var second = Handshake.init(&dialer, &answerer, 20);
    _ = try second.openToMessageTwo();
    const transcript = try second.deliverMessageTwo(&kept);
    try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &kept, .responder, transcript, answerer.static.public, answerer.sealed.key));
}

test "a proof is refused in the other role, under another static, and for another name" {
    var peer = try Side.init(1);
    defer peer.deinit();
    var other = try Side.init(2);
    defer other.deinit();
    const transcript: [noise.key_bytes]u8 = @splat(0x33);
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(peer.sealed, .responder, peer.static.public, transcript, @splat(7), &proof);

    _ = try identity.verifyHybridProof(&checking, &proof, .responder, transcript, peer.static.public, peer.sealed.key);
    _ = try identity.verifyHybridProof(&checking, &proof, .responder, transcript, peer.static.public, null);
    try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &proof, .initiator, transcript, peer.static.public, null));
    try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &proof, .responder, transcript, other.static.public, null));
    try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &proof, .responder, transcript, peer.static.public, other.sealed.key));
    var wrong_fingerprint = peer.sealed.key;
    wrong_fingerprint.ml_dsa_fingerprint[0] ^= 1;
    try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &proof, .responder, transcript, peer.static.public, wrong_fingerprint));
}

test "an opponent with the Ed25519 secret alone cannot prove the name" {
    var victim = try Side.init(1);
    defer victim.deinit();
    var opponent = try Side.init(2);
    defer opponent.deinit();
    const transcript: [noise.key_bytes]u8 = @splat(0x44);

    // The victim's Ed25519 key and signature beside the opponent's own
    // ML-DSA key and signature: every signature verifies, and the
    // fingerprint is the opponent's, so the victim's name is not proved.
    var forged_identity = opponent.sealed.*;
    forged_identity.ed25519 = victim.secret;
    forged_identity.key = .{
        .ed25519 = victim.secret.publicKey(),
        .ml_dsa_fingerprint = identity.fingerprint(victim.secret.publicKey(), &opponent.sealed.ml_dsa_public),
    };
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(&forged_identity, .responder, victim.static.public, transcript, @splat(7), &proof);

    const proved = try identity.verifyHybridProof(&checking, &proof, .responder, transcript, victim.static.public, null);
    try std.testing.expect(!proved.name().proves(victim.sealed.key.name()));
    try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &proof, .responder, transcript, victim.static.public, victim.sealed.key));

    // Claiming the victim's fingerprint instead leaves the ML-DSA key not
    // matching it.
    forged_identity.key = victim.sealed.key;
    identity.makeHybridProof(&forged_identity, .responder, victim.static.public, transcript, @splat(7), &proof);
    try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &proof, .responder, transcript, victim.static.public, null));
}

test "a proof damaged in any field is refused" {
    var peer = try Side.init(1);
    defer peer.deinit();
    const transcript: [noise.key_bytes]u8 = @splat(0x55);
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(peer.sealed, .initiator, peer.static.public, transcript, @splat(7), &proof);
    const fields = [_]usize{ 0, 32, 96, 96 + identity.ml_dsa_public_bytes, identity.hybrid_proof_bytes };
    for (fields[0 .. fields.len - 1], fields[1..]) |start, end| {
        for ([_]usize{ start, (start + end) / 2, end - 1 }) |at| {
            var damaged = proof;
            damaged[at] ^= 0x01;
            try std.testing.expectError(error.IdentityMismatch, identity.verifyHybridProof(&checking, &damaged, .initiator, transcript, peer.static.public, null));
        }
    }
}

test "destroying an identity wipes both signing keys" {
    const block = try gpa.alignedAlloc(u8, .of(identity.SealedIdentity), 2 * @sizeOf(identity.SealedIdentity));
    defer gpa.free(block);
    var fixed: std.heap.FixedBufferAllocator = .init(block);
    const secret = crypto.SecretKey.fromSeed(@splat(1));
    const sealed = try identity.SealedIdentity.create(fixed.allocator(), &secret);
    try std.testing.expect(!std.mem.allEqual(u8, &sealed.ml_dsa_secret, 0));
    const held: []const u8 = std.mem.asBytes(sealed);
    sealed.destroy(fixed.allocator());
    try std.testing.expect(std.mem.allEqual(u8, held, 0));
}

fn proveOnce() !void {
    const secret = crypto.SecretKey.fromSeed(@splat(1));
    const sealed = try identity.SealedIdentity.create(std.heap.page_allocator, &secret);
    defer sealed.destroy(std.heap.page_allocator);
    const static = crypto.x25519FromSecretKey(&secret).?.public;
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(sealed, .responder, static, @splat(1), @splat(2), &proof);
    _ = try identity.verifyHybridProof(&sealed.scratch, &proof, .responder, @splat(1), static, sealed.key);
}

/// The stack `proveOnce` reached below its caller, measured by marking the
/// unused stack under this frame and finding the deepest byte it changed.
fn stackProvingUses(result: *anyerror!usize) void {
    const marked = 768 * 1024;
    const skip = 1024;
    const top: [*]volatile u8 = @ptrFromInt(@frameAddress() - skip - marked);
    for (0..marked) |at| top[at] = 0xa5;
    proveOnce() catch |err| {
        result.* = err;
        return;
    };
    var untouched: usize = 0;
    while (untouched < marked and top[untouched] == 0xa5) untouched += 1;
    result.* = skip + marked - untouched;
}

test "making an identity, signing, and verifying fit a small thread's stack" {
    // The measurement reads the stack below the stack pointer, which
    // Memcheck defines as memory no program may read.
    if (std.valgrind.runningOnValgrind() != 0) return error.SkipZigTest;
    var result: anyerror!usize = error.ThreadDidNotRun;
    // The C library takes this test binary's thread-local storage out of
    // the same mapping, so the thread is far larger than what it measures.
    const thread = try std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, stackProvingUses, .{&result});
    thread.join();
    // An eighth of the smallest default thread stack glowcap's callers
    // bring, the 512 KB of a secondary thread on macOS.
    const used = try result;
    try std.testing.expect(used > 4 * 1024);
    try std.testing.expect(used < 64 * 1024);
}

test "every operation fits the scratch and gives all of it back" {
    const secret = crypto.SecretKey.fromSeed(@splat(3));
    const sealed = try identity.SealedIdentity.create(gpa, &secret);
    defer sealed.destroy(gpa);
    const static = crypto.x25519FromSecretKey(&secret).?.public;
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    // Padding between scratch allocations can go untouched. Start it at
    // zero so the check covers the whole block without reading undefined bytes.
    @memset(&sealed.scratch.block, 0);
    for (0..64) |round| {
        const transcript: [noise.key_bytes]u8 = @splat(@intCast(round));
        identity.makeHybridProof(sealed, .initiator, static, transcript, @splat(@intCast(round)), &proof);
        try std.testing.expect(std.mem.allEqual(u8, &sealed.scratch.block, 0));
        _ = try identity.verifyHybridProof(&sealed.scratch, &proof, .initiator, transcript, static, sealed.key);
        try std.testing.expect(std.mem.allEqual(u8, &sealed.scratch.block, 0));
    }
    // Signing is the largest operation, and it used the scratch.
    try std.testing.expect(sealed.scratch.peak > 100 * 1024);
    try std.testing.expect(sealed.scratch.peak <= identity.Scratch.bytes);
}

test "Zig's standard library derives the same key and accepts the same signature" {
    const Std = std.crypto.sign.mldsa.MLDSA87;
    const parsed = try std.json.parseFromSlice(ProofVector, gpa, proof_vector_json, .{});
    defer parsed.deinit();
    const vec = parsed.value;
    const secret = crypto.SecretKey.fromSeed(try unhex(32, vec.ed25519_seed));
    const sealed = try identity.SealedIdentity.create(gpa, &secret);
    defer sealed.destroy(gpa);
    const static = crypto.x25519FromSecretKey(&secret).?.public;
    var proof: [identity.hybrid_proof_bytes]u8 = undefined;
    identity.makeHybridProof(sealed, .responder, static, try unhex(32, vec.transcript), @splat(4), &proof);

    const pair = Std.newKeyFromSeed(&try unhex(32, vec.ml_dsa_seed));
    try std.testing.expectEqualSlices(u8, &pair.pk.toBytes(), &sealed.ml_dsa_public);
    const statement = try gpa.alloc(u8, vec.statement.len / 2);
    defer gpa.free(statement);
    _ = try std.fmt.hexToBytes(statement, vec.statement);
    const signature = try Std.Signature.fromBytes(proof[identity.proof_bytes + identity.ml_dsa_public_bytes ..].*);
    try signature.verify(statement, pair.pk);
}
