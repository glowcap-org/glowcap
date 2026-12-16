//! The sealed channel's handshake block (ADR-0041): everything only the
//! handshake needs, in one heap allocation `sealed.SealedChannel` owns from
//! construction until the handshake's last message has been taken.
//!
//! It is split from the channel so a sealed session's steady size does not
//! carry handshake state. The Noise state, the identity proof, and the one
//! pending outbound message are all dead weight once the transport ciphers
//! exist, and a larger handshake grows only this block.

const std = @import("std");

const crypto = @import("crypto.zig");
const noise = @import("noise.zig");
const identity_binding = @import("sealed_identity.zig");

/// Width of the identity payload messages two and three carry.
pub const identity_proof_bytes: usize = identity_binding.proof_bytes;

/// Fixed wire sizes of the three handshake messages. `sealed.zig`'s module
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
    /// This host's exact Ed25519 identity and its precomputed proof. The
    /// constructor borrows the signing key only long enough to produce this
    /// payload. No Ed25519 secret is retained.
    local_proof: [identity_proof_bytes]u8,
    /// Initial Noise transcript shared by both sides, retained solely to
    /// verify the far side's role-specific identity proof.
    identity_context: [noise.key_bytes]u8,
    /// The one pending outbound handshake message. At most one is ever
    /// pending: each side writes its next message only after consuming the
    /// reply to its previous one.
    pending: [wire_max]u8,
    pending_len: usize,

    /// Allocate the block, copy a started Noise state into it, and sign this
    /// side's identity proof. `state` stays the caller's to wipe. An
    /// allocation refusal has committed nothing.
    pub fn create(
        gpa: std.mem.Allocator,
        state: *const noise.HandshakeState,
        identity: *const crypto.SecretKey,
        role: noise.Role,
        local_static: [noise.key_bytes]u8,
    ) std.mem.Allocator.Error!*Handshake {
        const self = try gpa.create(Handshake);
        const identity_context = state.initialHandshakeHash();
        self.* = .{
            .state = state.*,
            .local_proof = identity_binding.makeProof(identity, role, local_static, identity_context),
            .identity_context = identity_context,
            .pending = undefined,
            .pending_len = 0,
        };
        return self;
    }

    /// Zero every key and message byte and drop the pending message. The
    /// block stays allocated, because the channel's `fail` has no allocator.
    pub fn wipe(self: *Handshake) void {
        self.state.deinit();
        std.crypto.secureZero(u8, &self.local_proof);
        std.crypto.secureZero(u8, &self.identity_context);
        std.crypto.secureZero(u8, &self.pending);
        self.pending_len = 0;
    }

    /// Wipe and free the block.
    pub fn destroy(self: *Handshake, gpa: std.mem.Allocator) void {
        self.wipe();
        gpa.destroy(self);
    }
};
