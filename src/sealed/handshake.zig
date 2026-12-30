//! The sealed channel's handshake block (ADR-0041): everything only the
//! handshake needs, in one heap allocation `sealed.SealedChannel` owns from
//! construction until the handshake's last message has been taken.
//!
//! It is split from the channel so a sealed session's steady size does not
//! carry handshake state. The Noise state, the identity proof, and the one
//! pending outbound message are all dead weight once the transport ciphers
//! exist, and a larger handshake grows only this block.

const std = @import("std");

const noise = @import("noise.zig");
const mldsa = @import("mldsa.zig");
const identity_binding = @import("identity.zig");

/// Width of the identity payload messages two and three carry (ADR-0082).
pub const identity_proof_bytes: usize = identity_binding.hybrid_proof_bytes;

/// Fixed wire sizes of the three handshake messages. `mod.zig`'s module
/// header gives their layouts.
pub const msg1_wire_bytes: usize = noise.HandshakeState.msg1_overhead;
pub const msg2_wire_bytes: usize = noise.HandshakeState.msg2_overhead + identity_proof_bytes;
pub const msg3_wire_bytes: usize = noise.HandshakeState.msg3_overhead + identity_proof_bytes;

/// The largest handshake message either side writes, which sizes `pending`.
pub const wire_max: usize = @max(msg1_wire_bytes, @max(msg2_wire_bytes, msg3_wire_bytes));

/// One connection's handshake state. The channel allocates it in its
/// constructor, where an allocation refusal has committed nothing, and
/// consumes handshake messages without allocating.
pub const Handshake = struct {
    state: noise.HandshakeState,
    /// The Host's two signing keys and ML-DSA's working memory, borrowed.
    /// Null once the handshake has completed, failed, or been wiped, so a
    /// block that outlives its handshake holds no way to sign.
    identity: ?*identity_binding.SealedIdentity,
    /// This side's X25519 static, which its proof binds.
    local_static: [noise.key_bytes]u8,
    /// Fresh secret randomness for this side's one hedged ML-DSA signature.
    proof_rnd: [mldsa.nonce_bytes]u8,
    /// One identity payload in the clear: the far side's as it is read, then
    /// this side's as it is signed. The two never overlap, because each side
    /// checks or sends one proof per step.
    proof: [identity_proof_bytes]u8,
    /// The one pending outbound handshake message. At most one is ever
    /// pending: each side writes its next message only after consuming the
    /// reply to its previous one.
    pending: [wire_max]u8,
    pending_len: usize,

    /// Allocate the block and copy a started Noise state into it. `state`
    /// stays the caller's to wipe, and `identity` must outlive the handshake.
    /// An allocation refusal has committed nothing.
    pub fn create(
        gpa: std.mem.Allocator,
        state: *const noise.HandshakeState,
        identity: *identity_binding.SealedIdentity,
        local_static: [noise.key_bytes]u8,
        proof_rnd: [mldsa.nonce_bytes]u8,
    ) std.mem.Allocator.Error!*Handshake {
        const self = try gpa.create(Handshake);
        self.* = .{
            .state = state.*,
            .identity = identity,
            .local_static = local_static,
            .proof_rnd = proof_rnd,
            .proof = undefined,
            .pending = undefined,
            .pending_len = 0,
        };
        return self;
    }

    /// Write this side's next message into `pending`, carrying its proof
    /// over the transcript as it stands after the message's tokens.
    pub fn writeProved(self: *Handshake, role: noise.Role) noise.NoiseError!void {
        std.debug.assert(self.pending_len == 0);
        const identity = self.identity.?;
        const tokens = try self.state.writeTokens(self.pending[0..]);
        identity_binding.makeHybridProof(
            identity,
            role,
            self.local_static,
            self.state.payloadTranscript(),
            self.proof_rnd,
            &self.proof,
        );
        const sealed_proof = try self.state.writePayload(&self.proof, self.pending[tokens..]);
        self.pending_len = tokens + sealed_proof.len;
    }

    /// Zero every key and message byte, drop the pending message, and let go
    /// of the borrowed identity. The block stays allocated, because the
    /// channel's `fail` has no allocator.
    pub fn wipe(self: *Handshake) void {
        self.state.deinit();
        self.identity = null;
        std.crypto.secureZero(u8, &self.local_static);
        std.crypto.secureZero(u8, &self.proof_rnd);
        std.crypto.secureZero(u8, &self.proof);
        std.crypto.secureZero(u8, &self.pending);
        self.pending_len = 0;
    }

    /// Wipe and free the block in `slot` once the handshake is over and
    /// its last message is taken, and leave the slot empty.
    pub fn release(slot: *?*Handshake, gpa: std.mem.Allocator) void {
        const self = slot.*.?;
        std.debug.assert(self.pending_len == 0);
        self.destroy(gpa);
        slot.* = null;
    }

    /// Wipe and free the block.
    pub fn destroy(self: *Handshake, gpa: std.mem.Allocator) void {
        self.wipe();
        gpa.destroy(self);
    }
};
