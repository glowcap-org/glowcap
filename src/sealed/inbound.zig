//! Inbound units of ADR-0041's sealed channel: finding one handshake message
//! or sealed record in the bytes a connection read, staging a unit split
//! across reads, and consuming it. A handshake message advances the
//! handshake and checks the identity proof, and a record opens into the
//! channel's plaintext scratch. `mod.zig` owns the channel and its phase.

const std = @import("std");

const handshake_block = @import("handshake.zig");
const identity = @import("identity.zig");
const noise = @import("noise.zig");
const sealed = @import("mod.zig");

const Handshake = handshake_block.Handshake;
const SealedChannel = sealed.SealedChannel;
const SealedError = sealed.SealedError;
const Event = SealedChannel.Event;
const Ingest = SealedChannel.Ingest;
const identity_proof_bytes = sealed.identity_proof_bytes;
const msg1_wire_bytes = sealed.msg1_wire_bytes;
const msg2_wire_bytes = sealed.msg2_wire_bytes;
const msg3_wire_bytes = sealed.msg3_wire_bytes;

/// Steady capacity of the record-plaintext scratch, and the retained capacity
/// of the inbound staging after a drain, the byte-fed tier's steady-queue
/// posture. A record larger than this grows the scratch for its own open, and
/// the next record at or under it shrinks the scratch back.
pub const steady_plain_bytes: usize = 4096;

/// Consume at most one unit from `bytes` for `SealedChannel.ingest`, which
/// retires the channel on any refusal but allocation pressure.
pub fn ingest(self: *SealedChannel, gpa: std.mem.Allocator, bytes: []const u8) !Ingest {
    if (self.phase == .failed) return .{ .consumed = 0, .event = .need_input };

    var consumed: usize = 0;
    if (self.staged.isActive()) {
        const header_need = unitHeaderLen(self);
        if (self.staged.len < header_need) {
            const header_remaining = header_need - self.staged.len;
            if (bytes.len < header_remaining) {
                try self.staged.ensureUnusedCapacityBounded(gpa, bytes.len, header_need);
                self.staged.absorbBytesAssumeCapacity(bytes);
                return .{ .consumed = bytes.len, .event = .need_input };
            }
        }

        const unit_len = if (self.staged.len >= header_need)
            try unitLen(self, self.staged.bytes())
        else switch (self.phase) {
            .failed => unreachable,
            .handshake => header_need,
            .open => blk: {
                var header: [noise.record_header_bytes]u8 = undefined;
                @memcpy(header[0..self.staged.len], self.staged.bytes());
                const from_input = header_need - self.staged.len;
                @memcpy(header[self.staged.len..header_need], bytes[0..from_input]);
                break :blk try unitLen(self, &header);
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
            try ensurePlainCapacityForUnitLen(self, gpa, unit_len);
        }
        self.staged.absorbBytesAssumeCapacity(bytes[0..take]);
        consumed = take;
        if (self.staged.len < unit_len)
            return .{ .consumed = consumed, .event = .need_input };
        const event = try consumeUnit(self, gpa, self.staged.bytes()[0..unit_len]);
        self.staged.consume(gpa, unit_len, steady_plain_bytes);
        return .{ .consumed = consumed, .event = event };
    }

    const header_need = unitHeaderLen(self);
    if (bytes.len < header_need) {
        try self.staged.absorbBytesPrecise(gpa, bytes);
        return .{ .consumed = bytes.len, .event = .need_input };
    }
    const unit_len = try unitLen(self, bytes);
    if (bytes.len < unit_len) {
        try self.staged.absorbBytesPrecise(gpa, bytes);
        return .{ .consumed = bytes.len, .event = .need_input };
    }
    return .{
        .consumed = unit_len,
        .event = try consumeUnit(self, gpa, bytes[0..unit_len]),
    };
}

pub fn unitHeaderLen(self: *const SealedChannel) usize {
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

pub fn unitLen(self: *const SealedChannel, bytes: []const u8) SealedError!usize {
    const header_len = unitHeaderLen(self);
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
                        self.remote_identity = try identity.verifyHybridProof(
                            &local.scratch,
                            &hs.proof,
                            .initiator,
                            hs.state.payloadTranscript(),
                            hs.state.remoteStatic() orelse return SealedError.IdentityMismatch,
                            null,
                        );
                        hs.identity = null;
                        return completeHandshake(self, gpa);
                    },
                    .message_one, .message_three, .retired => unreachable,
                },
                .initiator => {
                    // Message two proves the exact responder name the
                    // dial asked for. Only then answer with our own proof.
                    std.debug.assert(hs.state.stage == .message_three);
                    if (hs.pending_len != 0) return SealedError.HandshakeOutOfOrder;
                    if (got.len != identity_proof_bytes) return SealedError.IdentityMismatch;
                    _ = try identity.verifyHybridProof(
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
                    return completeHandshake(self, gpa);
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

/// Derive the transport ciphers. The answerer has nothing left to send,
/// so its handshake block is freed here. The dialer's still holds message
/// three, and `takeWire` frees it.
fn completeHandshake(self: *SealedChannel, gpa: std.mem.Allocator) !Event {
    const hs = self.handshake.?;
    var keys = try hs.state.split();
    defer std.crypto.secureZero(u8, std.mem.asBytes(&keys));
    self.phase = .{ .open = keys };
    if (hs.pending_len == 0) Handshake.release(&self.handshake, gpa);
    return .{ .completed = self.remote_identity.? };
}
