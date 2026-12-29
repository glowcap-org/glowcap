//! The sealed byte channel (ADR-0041): `sealed.noise`'s `Noise_XK` state
//! machine driven over a byte stream, with the record framing, the prologue,
//! and the identity payload the record specifies.
//!
//! It lives in `foundation` because the record framing is codec- and
//! transport-neutral bytes, below every layer that owns a session. The
//! byte-fed host core boxes one per sealed `HostSession` and runs it inside `Host.feedBytes`
//! and `HostSession.takeTransportOutbound`, so every transport resident carries
//! sealed bytes unchanged. One channel type, one authority for channel state
//! per connection.
//!
//! The channel is byte-stream in, byte-stream out. What rides inside the
//! sealed records is exactly the plaintext stream an unsealed byte pipe
//! carries, outer Syrup framing included, so nothing above this layer
//! changes: the owner opens records and hands the plaintext to the same parse
//! it runs, and seals what the layer above encodes.
//!
//! Wire layout, both directions:
//!
//! - Three handshake messages of fixed size open the channel, 1,632, 8,947,
//!   and 7,379 bytes (`Noise_XKhfs_25519+MLKEM1024_ChaChaPoly_BLAKE2s`,
//!   ADR-0081). Message one is `-> e, es, e1` with the dialer's ML-KEM-1024
//!   key. Message two adds the answerer's ML-KEM ciphertext, and messages two
//!   and three carry the sender's encrypted identity proof (ADR-0082): its
//!   Ed25519 key and signature, then its ML-DSA-87 key and signature. Both
//!   signatures bind the two keys to the authenticated X25519 static, the
//!   role, and the handshake transcript as it stands when the proof is
//!   written, so a proof is good for one handshake and the lossy
//!   Edwards-to-Montgomery map is never treated as an identity proof. The
//!   fixed payloads need no additional framing.
//! - After the handshake, length-prefixed sealed records: a two-byte
//!   big-endian ciphertext length, then that many bytes, at most
//!   `sealed.noise.max_record_bytes` including the 16-byte tag. Record
//!   boundaries carry no meaning above this layer. A CapTP frame larger than
//!   one record's plaintext capacity spans several.
//!
//! Failure is refusal: any handshake or record that does not verify retires
//! the channel, wipes its keys, and the owner closes the connection without a
//! CapTP session ever existing (or, after open, without another plaintext
//! byte moving). There is no downgrade to an unsealed session.

const std = @import("std");

pub const noise = @import("noise.zig");
const crypto = @import("crypto");
const foundation = @import("foundation");
const spill = foundation.spill;
const frame = foundation.frame;
pub const identity = @import("identity.zig");
const identity_binding = identity;
const records = @import("records.zig");
const handshake_block = @import("handshake.zig");
const Handshake = handshake_block.Handshake;

/// The longest transport symbol a sealed channel's prologue holds. A Host
/// refuses a longer sealed-channel transport profile at definition.
pub const max_transport_bytes = identity_binding.max_transport_bytes;

const stream_framing = foundation.stream_framing;

/// Fixed wire sizes of the three handshake messages. See the module header.
pub const identity_proof_bytes: usize = handshake_block.identity_proof_bytes;
pub const msg1_wire_bytes: usize = handshake_block.msg1_wire_bytes;
pub const msg2_wire_bytes: usize = handshake_block.msg2_wire_bytes;
pub const msg3_wire_bytes: usize = handshake_block.msg3_wire_bytes;

/// The fresh secret entropy one handshake draws on. The embedder derives each
/// under its own domain and wipes its copy once the channel is built.
pub const Seeds = struct {
    /// The Noise X25519 ephemeral.
    ephemeral: [crypto.seed_bytes]u8,
    /// The ML-KEM key pair on the dialing side, the encapsulation on the
    /// answering side.
    kem: [noise.kem_seed_bytes]u8,
    /// The hedged ML-DSA signature in this side's identity proof.
    proof: [identity.ml_dsa_rnd_bytes]u8,
};

/// Steady capacity of the record-plaintext scratch, and the retained capacity
/// of the inbound staging after a drain, the byte-fed tier's steady-queue
/// posture. A record larger than this grows the scratch for its own open, and
/// the next record at or under it shrinks the scratch back.
const steady_plain_bytes: usize = 4096;

/// The ways the channel refuses beyond `sealed.noise.NoiseError`. Both
/// are inbound-byte verdicts and both retire the channel.
pub const SealedError = error{
    /// Inbound size arithmetic overflowed. Record bodies are fixed at 16-bit
    /// lengths, so only an impossible caller slice or retained-suffix sum can
    /// reach this refusal.
    InboundOverflow,
    /// An outbound slice's record count and overhead cannot be represented
    /// in `usize`. No allocation or cipher advancement occurred.
    OutboundOverflow,
    /// A handshake identity payload did not prove the peer's two keys, the
    /// authenticated X25519 static, the role, and this handshake's transcript
    /// together, or proved a name the dial did not ask for.
    IdentityMismatch,
    /// The far end answered a handshake message this side has not sent yet
    /// (its reply is still parked in `pending`). An honest peer cannot see an
    /// unsent message, so the bytes cannot verify and the turn order is
    /// already broken.
    HandshakeOutOfOrder,
};

/// Everything `ingest` can refuse: a Noise verdict, a channel verdict, or
/// allocation pressure that consumed nothing.
pub const IngestError = noise.NoiseError || SealedError || std.mem.Allocator.Error;

/// Everything sealing can refuse: a Noise verdict, outbound arithmetic, or
/// allocation pressure that advanced no cipher state.
pub const SealError = noise.NoiseError || SealedError || std.mem.Allocator.Error;

/// One connection's sealed channel: the handshake block while it runs, the
/// two transport ciphers after `open`, and the inbound wire staging. One
/// allocator serves a channel for its whole life: the constructor's is the
/// one `ingest`, `takeWire`, and `deinit` free the handshake block with.
/// Owned by exactly one shell, a `HostSession`'s nullable boxed pointer, and
/// freed by `deinit`.
///
/// Cost derivation (the memory rule's ledger points here): the struct is
/// under 320 bytes and exists only for sealed connections. The handshake's
/// state, identity proof, and pending message live in one `Handshake` block
/// the constructor allocates and `releaseHandshake` frees once the handshake
/// is over and its last message is taken, so a steady session carries none
/// of it. The block is about 20 KB, most of it the pending message and one
/// identity proof in the clear. Normal ingestion parses complete units directly from the owner's borrowed receive buffer and
/// copies only an incomplete unit, bounded by one maximum Noise record. A
/// byte-fed owner may explicitly park the unread suffix of its current chunk
/// across a protocol pause. That allocation is bounded by the owner's read
/// size, exactly like an unsealed stream tail. Completion owners retain their
/// receive-buffer borrow instead and never park a complete unit. `plain` is the
/// scratch one record opens into, at most
/// `sealed.noise.max_record_plaintext_bytes`, shrunk back to
/// `steady_plain_bytes` by the next small record. Sealing and opening each pay
/// the one AEAD pass per record ADR-0041 names: AEAD cannot encrypt in place
/// across the borrowed-frame boundary the engine relies on, so ciphertext is
/// written beside the plaintext, never over it.
pub const SealedChannel = struct {
    phase: Phase,
    role: noise.Role,
    /// The far end's name: what the dial named, for the initiator, and null
    /// until message three verifies for the responder. `ingest` hands it out
    /// once, in `Event.completed`, and the owner binds it as the verified
    /// channel name. `remoteName` lends it for the channel's life.
    remote_identity: ?crypto.HybridPeerKey,
    /// The handshake's state, identity proof, and pending outbound message.
    /// Non-null while `phase` is `.handshake`, and after that until the last
    /// handshake message has been taken or `deinit` runs.
    handshake: ?*Handshake,
    /// Inbound wire bytes that do not yet form a whole handshake message or
    /// record. Bounded. See the type header.
    staged: spill.Spill,
    /// The scratch one inbound record's plaintext is opened into. The
    /// `Event.plaintext` slice borrows it until `releasePlaintext`. The explicit
    /// acknowledgement lets an owner retry upper-layer admission after memory
    /// pressure without replaying the Noise record or losing its plaintext.
    plain: []u8,
    /// Zero means no outstanding borrow. Otherwise plaintext length plus one.
    /// The encoding represents a pending empty record without adding a field
    /// to every sealed connection, and it shares one machine word with
    /// `plain_used`.
    pending_plain_len: u32 = 0,
    /// Bytes at the front of `plain` a record has written since the last wipe.
    /// Acknowledgement or failure wipes exactly this span, even when the
    /// connection stays idle and the scratch is never reused.
    plain_used: u32 = 0,

    const Phase = union(enum) {
        handshake,
        open: noise.TransportKeys,
        failed,
    };

    /// What one `ingest` step produced.
    pub const Event = union(enum) {
        /// Every supplied byte was retained as an incomplete unit and nothing
        /// can move without more input.
        need_input,
        /// One handshake message advanced the transcript but did not complete
        /// it. The owner may continue with the unconsumed input suffix.
        handshake,
        /// The handshake completed on this consume, and the far end proved
        /// this name. The owner binds it as the verified channel name before
        /// feeding another byte. For the initiator a pending message three
        /// also awaits `takeWire`.
        completed: crypto.HybridPeerKey,
        /// One record's plaintext, borrowed until `releasePlaintext`.
        plaintext: []const u8,
    };

    /// One prefix-consumption step. `consumed` names exactly how much of the
    /// caller's borrowed slice transferred or advanced. The caller retains the
    /// suffix. This makes coalesced reads independent of record boundaries and
    /// keeps ownership explicit when an upper layer pauses.
    pub const Ingest = struct {
        consumed: usize,
        event: Event,
    };

    /// Start the dialing side. `local` is the Host's signing keys, borrowed
    /// until the handshake completes or fails, `remote` is the exact name the
    /// dial asked for, and `seeds` is fresh entropy supplied by the embedder, read
    /// in place.
    /// `gpa` allocates the handshake block after every other refusal, so a
    /// refusal leaves nothing behind. Message one is pending on return.
    pub fn initInitiator(
        gpa: std.mem.Allocator,
        local_identity: *identity.SealedIdentity,
        remote: crypto.HybridPeerKey,
        seeds: *const Seeds,
        transport: []const u8,
    ) (noise.NoiseError || std.mem.Allocator.Error || error{ InvalidIdentity, InvalidRemoteKey, TransportTooLong })!SealedChannel {
        var local = crypto.x25519FromSecretKey(&local_identity.ed25519) orelse return error.InvalidIdentity;
        defer std.crypto.secureZero(u8, &local.secret);
        const remote_x = crypto.x25519FromPeerKey(remote.ed25519) orelse return error.InvalidRemoteKey;
        var ephemeral = crypto.X25519KeyMaterial.fromSecret(seeds.ephemeral);
        defer std.crypto.secureZero(u8, &ephemeral.secret);
        var prologue_buf: [identity_binding.prologue_max_bytes]u8 = undefined;
        const prologue = try identity_binding.buildPrologue(&prologue_buf, transport, &remote.toDesignator());
        var started = noise.HandshakeState.initInitiator(&local, remote_x, &ephemeral, &seeds.kem, prologue);
        defer started.deinit();
        const hs = try Handshake.create(gpa, &started, local_identity, local.public, seeds.proof);
        errdefer hs.destroy(gpa);
        const written = try hs.state.writeMessage(&.{}, hs.pending[0..]);
        std.debug.assert(written.len == msg1_wire_bytes);
        hs.pending_len = written.len;
        return .{
            .phase = .handshake,
            .role = .initiator,
            .remote_identity = remote,
            .handshake = hs,
            .staged = .{},
            .plain = &.{},
        };
    }

    /// Start the answering side. The responder's prologue names its own
    /// designator, the one a dialer must have dialed for the transcripts to
    /// agree, and it learns the initiator's name from message three.
    /// `gpa` allocates the handshake block after every other refusal.
    pub fn initResponder(
        gpa: std.mem.Allocator,
        local_identity: *identity.SealedIdentity,
        seeds: *const Seeds,
        transport: []const u8,
    ) (std.mem.Allocator.Error || error{ InvalidIdentity, TransportTooLong })!SealedChannel {
        var local = crypto.x25519FromSecretKey(&local_identity.ed25519) orelse return error.InvalidIdentity;
        defer std.crypto.secureZero(u8, &local.secret);
        var ephemeral = crypto.X25519KeyMaterial.fromSecret(seeds.ephemeral);
        defer std.crypto.secureZero(u8, &ephemeral.secret);
        var prologue_buf: [identity_binding.prologue_max_bytes]u8 = undefined;
        const prologue = try identity_binding.buildPrologue(&prologue_buf, transport, &local_identity.key.toDesignator());
        var started = noise.HandshakeState.initResponder(&local, &ephemeral, &seeds.kem, prologue);
        defer started.deinit();
        const hs = try Handshake.create(gpa, &started, local_identity, local.public, seeds.proof);
        return .{
            .phase = .handshake,
            .role = .responder,
            .remote_identity = null,
            .handshake = hs,
            .staged = .{},
            .plain = &.{},
        };
    }

    /// The far end's name, lent for the channel's life: what the dial named
    /// from construction on the dialing side, and what message three proved
    /// on the answering side. Null on an answering side still in handshake.
    pub fn remoteName(self: *const SealedChannel) ?*const crypto.HybridPeerKey {
        return if (self.remote_identity) |*name| name else null;
    }

    /// Whether the handshake has completed and the transport ciphers are
    /// live. A failed channel is not open.
    pub fn isOpen(self: *const SealedChannel) bool {
        return self.phase == .open;
    }

    /// The heap bytes this channel holds for staged and opened records. Its
    /// handshake is small and brief, and is not counted.
    pub fn heldBytes(self: *const SealedChannel) usize {
        return self.staged.buf.len + self.plain.len;
    }

    /// Whether inbound wire bytes or opened plaintext are parked and the
    /// byte-fed owner may still move them without reading from the transport.
    pub fn hasStagedInbound(self: *const SealedChannel) bool {
        return self.pending_plain_len != 0 or self.staged.isActive();
    }

    /// Whether `ingest` can consume something without more wire bytes: an
    /// opened record is still lent to the owner, or `staged` holds a whole
    /// unit. A unit whose declared length overflows counts, because `ingest`
    /// refuses it. The front of a unit split across reads does not, and the
    /// bytes that complete it raise the transport's own readiness.
    pub fn canMoveInbound(self: *const SealedChannel) bool {
        if (self.pending_plain_len != 0) return true;
        if (self.phase == .failed or !self.staged.isActive()) return false;
        const held = self.staged.bytes();
        if (held.len < self.unitHeaderLen()) return false;
        // tolerant: an overflowing length is a unit `ingest` refuses, so a
        // resume has work and nothing is lost by saying so.
        const unit_len = self.unitLen(held) catch return true;
        return held.len >= unit_len;
    }

    /// The opened record still lent to the owner, if any. No next record may be
    /// ingested until the owner acknowledges this borrow with
    /// `releasePlaintext`.
    pub fn pendingPlaintext(self: *const SealedChannel) ?[]const u8 {
        if (self.pending_plain_len == 0) return null;
        return self.plain[0 .. self.pending_plain_len - 1];
    }

    /// End the current borrow and erase its plaintext. Until this call,
    /// retrying upper-layer admission can still read the same record.
    pub fn releasePlaintext(self: *SealedChannel) void {
        std.debug.assert(self.pending_plain_len != 0);
        self.pending_plain_len = 0;
        self.wipePlain();
    }

    /// Whether a handshake message awaits `takeWire`.
    pub fn hasPendingWire(self: *const SealedChannel) bool {
        const hs = self.handshake orelse return false;
        return hs.pending_len != 0;
    }

    /// Consume at most one handshake message or sealed record from `bytes`.
    /// Complete units are read directly from the borrowed slice. Only a unit
    /// split across calls enters `staged`. Allocation pressure consumes no
    /// caller bytes and leaves already-staged bytes retryable.
    pub fn ingest(self: *SealedChannel, gpa: std.mem.Allocator, bytes: []const u8) IngestError!Ingest {
        std.debug.assert(self.pending_plain_len == 0);
        return self.ingestInner(gpa, bytes) catch |err| {
            if (err != error.OutOfMemory) self.fail();
            return err;
        };
    }

    fn ingestInner(self: *SealedChannel, gpa: std.mem.Allocator, bytes: []const u8) !Ingest {
        if (self.phase == .failed) return .{ .consumed = 0, .event = .need_input };

        var consumed: usize = 0;
        if (self.staged.isActive()) {
            const header_need = self.unitHeaderLen();
            if (self.staged.len < header_need) {
                const header_remaining = header_need - self.staged.len;
                if (bytes.len < header_remaining) {
                    try self.staged.ensureUnusedCapacityBounded(gpa, bytes.len, header_need);
                    self.staged.absorbBytesAssumeCapacity(bytes);
                    return .{ .consumed = bytes.len, .event = .need_input };
                }
            }

            const unit_len = if (self.staged.len >= header_need)
                try self.unitLen(self.staged.bytes())
            else switch (self.phase) {
                .failed => unreachable,
                .handshake => header_need,
                .open => blk: {
                    var header: [noise.record_header_bytes]u8 = undefined;
                    @memcpy(header[0..self.staged.len], self.staged.bytes());
                    const from_input = header_need - self.staged.len;
                    @memcpy(header[self.staged.len..header_need], bytes[0..from_input]);
                    break :blk try self.unitLen(&header);
                },
            };
            // A parked suffix may hold whole units beyond this one, so the
            // staged prefix can already be at or past `unit_len`; saturate
            // rather than assume the unit still needs caller bytes.
            const take = @min(unit_len -| self.staged.len, bytes.len);

            // A staged unit has already consumed bytes from an earlier call,
            // but none from this one. Reserve every allocation the completed
            // unit can need before committing this call's suffix, so OOM keeps
            // the exact caller slice retryable.
            try self.staged.ensureUnusedCapacityBounded(gpa, take, unit_len);
            if (self.staged.len + take >= unit_len) {
                try self.ensurePlainCapacityForUnitLen(gpa, unit_len);
            }
            self.staged.absorbBytesAssumeCapacity(bytes[0..take]);
            consumed = take;
            if (self.staged.len < unit_len)
                return .{ .consumed = consumed, .event = .need_input };
            const event = try self.consumeUnit(gpa, self.staged.bytes()[0..unit_len]);
            self.staged.consume(gpa, unit_len, steady_plain_bytes);
            return .{ .consumed = consumed, .event = event };
        }

        const header_need = self.unitHeaderLen();
        if (bytes.len < header_need) {
            try self.staged.absorbBytesPrecise(gpa, bytes);
            return .{ .consumed = bytes.len, .event = .need_input };
        }
        const unit_len = try self.unitLen(bytes);
        if (bytes.len < unit_len) {
            try self.staged.absorbBytesPrecise(gpa, bytes);
            return .{ .consumed = bytes.len, .event = .need_input };
        }
        return .{
            .consumed = unit_len,
            .event = try self.consumeUnit(gpa, bytes[0..unit_len]),
        };
    }

    fn unitHeaderLen(self: *const SealedChannel) usize {
        return switch (self.phase) {
            .failed => 0,
            .handshake => switch (self.handshake.?.state.stage) {
                .message_one => msg1_wire_bytes,
                .message_two => msg2_wire_bytes,
                .message_three => msg3_wire_bytes,
                .complete, .retired => unreachable,
            },
            .open => noise.record_header_bytes,
        };
    }

    fn unitLen(self: *const SealedChannel, bytes: []const u8) SealedError!usize {
        const header_len = self.unitHeaderLen();
        std.debug.assert(bytes.len >= header_len);
        return switch (self.phase) {
            .failed => 0,
            .handshake => header_len,
            .open => std.math.add(
                usize,
                header_len,
                noise.recordBodyLen(bytes[0..noise.record_header_bytes].*),
            ) catch SealedError.InboundOverflow,
        };
    }

    fn consumeUnit(self: *SealedChannel, gpa: std.mem.Allocator, unit: []const u8) !Event {
        switch (self.phase) {
            .failed => return .need_input,
            .handshake => {
                const hs = self.handshake.?;
                const local = hs.identity.?;
                const got = try hs.state.readMessage(unit, hs.proof[0..]);
                switch (self.role) {
                    .responder => switch (hs.state.stage) {
                        .message_two => {
                            // Answer message one at once; message two is the
                            // only message this side writes.
                            if (hs.pending_len != 0) return SealedError.HandshakeOutOfOrder;
                            try hs.writeProved(.responder);
                            std.debug.assert(hs.pending_len == msg2_wire_bytes);
                            return .handshake;
                        },
                        .complete => {
                            if (got.len != identity_proof_bytes) return SealedError.IdentityMismatch;
                            self.remote_identity = try identity_binding.verifyHybridProof(
                                &local.scratch,
                                &hs.proof,
                                .initiator,
                                hs.state.payloadTranscript(),
                                hs.state.remoteStatic() orelse return SealedError.IdentityMismatch,
                                null,
                            );
                            hs.identity = null;
                            return self.completeHandshake(gpa);
                        },
                        .message_one, .message_three, .retired => unreachable,
                    },
                    .initiator => {
                        // Message two proves the exact responder name the
                        // dial asked for. Only then answer with our own proof.
                        std.debug.assert(hs.state.stage == .message_three);
                        if (hs.pending_len != 0) return SealedError.HandshakeOutOfOrder;
                        if (got.len != identity_proof_bytes) return SealedError.IdentityMismatch;
                        _ = try identity_binding.verifyHybridProof(
                            &local.scratch,
                            &hs.proof,
                            .responder,
                            hs.state.payloadTranscript(),
                            hs.state.remoteStatic() orelse return SealedError.IdentityMismatch,
                            self.remote_identity,
                        );
                        try hs.writeProved(.initiator);
                        std.debug.assert(hs.pending_len == msg3_wire_bytes);
                        hs.identity = null;
                        return self.completeHandshake(gpa);
                    },
                }
            },
            .open => |*keys| {
                const header_len = noise.record_header_bytes;
                const body_len = noise.recordBodyLen(unit[0..header_len].*);
                const plain_len = body_len -| noise.tag_bytes;
                // Reserve the plaintext scratch before touching cipher state,
                // so an allocation failure leaves the record staged and
                // retryable. The previous borrow ended before ingest.
                std.debug.assert(self.plain_used == 0);
                if (plain_len > self.plain.len) {
                    self.plain = try gpa.realloc(self.plain, plain_len);
                } else if (self.plain.len > steady_plain_bytes and plain_len <= steady_plain_bytes) {
                    if (gpa.realloc(self.plain, steady_plain_bytes)) |shrunk| {
                        self.plain = shrunk;
                    } else |_| {
                        // tolerant: the larger scratch stays valid, so the failed shrink loses only memory the next small record returns.
                    }
                }
                // A refused open may still have written part of the
                // plaintext, so the whole span counts as written.
                self.plain_used = @intCast(plain_len);
                const opened = try noise.openRecord(&keys.recv, unit[header_len..][0..body_len], self.plain[0..plain_len]);
                self.pending_plain_len = @intCast(opened.len + 1);
                return .{ .plaintext = opened };
            },
        }
    }

    fn ensurePlainCapacityForUnitLen(self: *SealedChannel, gpa: std.mem.Allocator, unit_len: usize) !void {
        if (self.phase != .open) return;
        const body_len = unit_len - noise.record_header_bytes;
        const plain_len = body_len -| noise.tag_bytes;
        if (plain_len > self.plain.len) {
            std.debug.assert(self.plain_used == 0);
            self.plain = try gpa.realloc(self.plain, plain_len);
        }
    }

    /// Zero the plaintext a record wrote into the scratch and nothing past
    /// it. A refused open may have written bytes without issuing a borrow.
    fn wipePlain(self: *SealedChannel) void {
        std.crypto.secureZero(u8, self.plain[0..self.plain_used]);
        self.plain_used = 0;
    }

    /// Retain an unread borrowed suffix across an upper-layer pause. This is a
    /// deliberate ownership transfer for byte-fed hosts. Completion adapters
    /// retain the transport's receive-buffer borrow instead. Normal split-unit
    /// ingestion does not call this method. A suffix it cannot keep is lost,
    /// and the next record can never open after it, so either refusal fails
    /// the channel.
    pub fn park(self: *SealedChannel, gpa: std.mem.Allocator, bytes: []const u8) !void {
        if (bytes.len > spill.Spill.max_bytes - self.staged.len) {
            self.fail();
            return SealedError.InboundOverflow;
        }
        self.staged.absorbBytesPrecise(gpa, bytes) catch |err| {
            self.fail();
            return err;
        };
    }

    /// Derive the transport ciphers. The answerer has nothing left to send,
    /// so its handshake block is freed here. The dialer's still holds message
    /// three, and `takeWire` frees it.
    fn completeHandshake(self: *SealedChannel, gpa: std.mem.Allocator) !Event {
        const hs = self.handshake.?;
        var keys = try hs.state.split();
        defer std.crypto.secureZero(u8, std.mem.asBytes(&keys));
        self.phase = .{ .open = keys };
        if (hs.pending_len == 0) self.releaseHandshake(gpa);
        return .{ .completed = self.remote_identity.? };
    }

    /// Wipe and free the handshake block once the handshake is over and
    /// nothing is pending.
    fn releaseHandshake(self: *SealedChannel, gpa: std.mem.Allocator) void {
        const hs = self.handshake.?;
        std.debug.assert(self.phase != .handshake and hs.pending_len == 0);
        hs.destroy(gpa);
        self.handshake = null;
    }

    /// Drain the pending handshake message as one owned wire frame the
    /// embedder writes verbatim, or null. Always drained before any sealed
    /// frame, keeping handshake bytes ahead of CapTP bytes.
    pub fn takeWire(self: *SealedChannel, gpa: std.mem.Allocator) std.mem.Allocator.Error!?frame.Frame {
        const hs = self.handshake orelse return null;
        if (hs.pending_len == 0) return null;
        const storage = try gpa.dupe(u8, hs.pending[0..hs.pending_len]);
        hs.pending_len = 0;
        if (self.phase != .handshake) self.releaseHandshake(gpa);
        // A byte frame over byte-aligned storage cannot be shape-refused.
        return frame.Frame.initOwned(gpa, storage, .byte, .fromByteUnits(1)) catch unreachable;
    }

    /// Seal one encoded outbound frame into an owned wire frame the embedder
    /// writes verbatim: its outer prefix as one small record, then its bytes
    /// across as many as they need, so the records hold the unsealed stream.
    pub fn sealFrame(self: *SealedChannel, gpa: std.mem.Allocator, frame_bytes: []const u8) SealError!frame.Frame {
        const storage = try gpa.alloc(u8, try self.sealedFrameBytes(frame_bytes.len));
        errdefer gpa.free(storage);
        return self.sealFrameInto(gpa, storage, frame_bytes);
    }

    /// The wire bytes of a sealed frame, or the refusal sealing it would give.
    pub fn sealedFrameBytes(self: *const SealedChannel, frame_len: usize) SealError!usize {
        std.debug.assert(self.phase == .open);
        return records.planFrame(&self.phase.open.send, frame_len);
    }

    /// `sealFrame` into `storage`, which `gpa` allocated at the size
    /// `sealedFrameBytes` gave, for a caller that allocates before it takes
    /// the frame from its queue. The returned frame owns `storage`.
    pub fn sealFrameInto(self: *SealedChannel, gpa: std.mem.Allocator, storage: []u8, frame_bytes: []const u8) SealError!frame.Frame {
        std.debug.assert(self.phase == .open);
        try records.sealFrame(&self.phase.open.send, frame_bytes, storage);
        // A byte frame over byte-aligned storage cannot be shape-refused.
        return frame.Frame.initOwned(gpa, storage, .byte, .fromByteUnits(1)) catch unreachable;
    }

    /// Seal an opaque chunk of the plaintext stream into records appended to
    /// `out`. The loop tier's outbound arm: what it is handed is already the
    /// framed wire stream (prefixes included), so record boundaries need no
    /// alignment with frame boundaries and none is created. An allocation
    /// refusal appends nothing and advances no cipher state, so the caller
    /// may retry the same bytes. A named test seam: production seals whole
    /// frames through `sealFrame`, and tests seal unaligned chunks here.
    pub fn sealBytes(self: *SealedChannel, gpa: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) SealError!void {
        const spans = [_][]const u8{bytes};
        std.debug.assert(self.phase == .open);
        const send = &self.phase.open.send;
        try out.ensureUnusedCapacity(gpa, (try records.plan(send, &spans)).bytes);
        out.items.len += try records.sealSpans(send, &spans, out.unusedCapacitySlice());
    }

    /// Retire the channel: wipe the handshake or transport keys and drop any
    /// pending handshake message, so nothing can be derived from or written
    /// through it again. Idempotent. Staged bytes are freed by `deinit`.
    pub fn fail(self: *SealedChannel) void {
        switch (self.phase) {
            .handshake => {},
            .open => |*keys| {
                keys.send.deinit();
                keys.recv.deinit();
            },
            .failed => {},
        }
        self.phase = .failed;
        self.pending_plain_len = 0;
        self.wipePlain();
        if (self.handshake) |hs| hs.wipe();
    }

    /// Free the channel's owned memory, wiping keys first.
    pub fn deinit(self: *SealedChannel, gpa: std.mem.Allocator) void {
        self.fail();
        if (self.handshake) |hs| hs.destroy(gpa);
        self.staged.deinit(gpa);
        std.crypto.secureZero(u8, self.plain);
        gpa.free(self.plain);
        self.* = undefined;
    }
};
