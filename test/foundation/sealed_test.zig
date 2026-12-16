//! The sealed channel's ingest and park contract, at the unit level.
//!
//! `foundation.sealed.SealedChannel` is driven live by the byte-fed host and
//! the completion-loop adapter, and those tiers' tests cover the composed
//! behavior. What they cannot pin is the channel's own staging arithmetic:
//! `park` hands the channel an arbitrary unread wire suffix, and that suffix
//! is allowed to hold whole records, not just the front of one. A partner
//! that pipelines deliveries behind its hello in one segment produces exactly
//! that shape at the host's hello pause boundary. The scratch a record opens
//! into is also pinned here: a record body shorter than its tag retires the
//! channel, and the end of a plaintext borrow wipes the written span.

const std = @import("std");
const glowcap = @import("glowcap");

const crypto = glowcap.foundation.crypto;
const sealed = glowcap.foundation.sealed;

const transport = "noise-tcp";

fn openPair(a: *sealed.SealedChannel, b: *sealed.SealedChannel) !void {
    const gpa = std.testing.allocator;

    var msg1 = (try a.takeWire(gpa)).?;
    defer msg1.deinit();
    const step1 = try b.ingest(gpa, msg1.bytes());
    try std.testing.expectEqual(msg1.bytes().len, step1.consumed);
    try std.testing.expect(step1.event == .handshake);

    var msg2 = (try b.takeWire(gpa)).?;
    defer msg2.deinit();
    const step2 = try a.ingest(gpa, msg2.bytes());
    try std.testing.expectEqual(msg2.bytes().len, step2.consumed);
    try std.testing.expect(step2.event == .completed);

    var msg3 = (try a.takeWire(gpa)).?;
    defer msg3.deinit();
    const step3 = try b.ingest(gpa, msg3.bytes());
    try std.testing.expectEqual(msg3.bytes().len, step3.consumed);
    try std.testing.expect(step3.event == .completed);
}

test "a parked suffix holding complete records drains through ingest" {
    const gpa = std.testing.allocator;

    const initiator_identity = crypto.SecretKey.fromSeed(@splat(1));
    const responder_identity = crypto.SecretKey.fromSeed(@splat(2));

    var initiator = try sealed.SealedChannel.initInitiator(
        std.testing.allocator,
        &initiator_identity,
        responder_identity.publicKey(),
        @splat(3),
        @splat(0x70),
        transport,
    );
    defer initiator.deinit(gpa);
    var responder = try sealed.SealedChannel.initResponder(
        std.testing.allocator,
        &responder_identity,
        @splat(4),
        @splat(0xb0),
        transport,
    );
    defer responder.deinit(gpa);
    try openPair(&initiator, &responder);

    // Two whole records in one wire span, the shape a partner produces by
    // pipelining a second write behind its first in a single segment.
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try initiator.sealBytes(gpa, &wire, "first record");
    try initiator.sealBytes(gpa, &wire, "second record");

    // The host's hello pause parks the whole unread suffix; the resume feeds
    // no fresh bytes. The staged prefix must drain one record per step.
    try responder.park(gpa, wire.items);
    const first = try responder.ingest(gpa, &.{});
    try std.testing.expectEqual(@as(usize, 0), first.consumed);
    try std.testing.expectEqualStrings("first record", first.event.plaintext);
    responder.releasePlaintext();

    const second = try responder.ingest(gpa, &.{});
    try std.testing.expectEqual(@as(usize, 0), second.consumed);
    try std.testing.expectEqualStrings("second record", second.event.plaintext);
    responder.releasePlaintext();

    try std.testing.expect(!responder.hasStagedInbound());
}

test "a parked suffix ending mid-record finishes from fresh bytes" {
    const gpa = std.testing.allocator;

    const initiator_identity = crypto.SecretKey.fromSeed(@splat(5));
    const responder_identity = crypto.SecretKey.fromSeed(@splat(6));

    var initiator = try sealed.SealedChannel.initInitiator(
        std.testing.allocator,
        &initiator_identity,
        responder_identity.publicKey(),
        @splat(7),
        @splat(0x71),
        transport,
    );
    defer initiator.deinit(gpa);
    var responder = try sealed.SealedChannel.initResponder(
        std.testing.allocator,
        &responder_identity,
        @splat(8),
        @splat(0xb1),
        transport,
    );
    defer responder.deinit(gpa);
    try openPair(&initiator, &responder);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try initiator.sealBytes(gpa, &wire, "whole record");
    try initiator.sealBytes(gpa, &wire, "split record");

    // Park past the first record's end so the staged prefix holds one whole
    // record plus the front of the next; the rest arrives as a fresh chunk.
    const split_at = wire.items.len - 4;
    try responder.park(gpa, wire.items[0..split_at]);

    const first = try responder.ingest(gpa, wire.items[split_at..]);
    try std.testing.expectEqual(@as(usize, 0), first.consumed);
    try std.testing.expectEqualStrings("whole record", first.event.plaintext);
    responder.releasePlaintext();

    const second = try responder.ingest(gpa, wire.items[split_at..]);
    try std.testing.expectEqual(@as(usize, 4), second.consumed);
    try std.testing.expectEqualStrings("split record", second.event.plaintext);
    responder.releasePlaintext();

    try std.testing.expect(!responder.hasStagedInbound());
}

fn openedPair(initiator: *sealed.SealedChannel, responder: *sealed.SealedChannel, seeds: [4]u8) !void {
    const initiator_identity = crypto.SecretKey.fromSeed(@splat(seeds[0]));
    const responder_identity = crypto.SecretKey.fromSeed(@splat(seeds[1]));
    initiator.* = try sealed.SealedChannel.initInitiator(
        std.testing.allocator,
        &initiator_identity,
        responder_identity.publicKey(),
        @splat(seeds[2]),
        @splat(0x72),
        transport,
    );
    responder.* = try sealed.SealedChannel.initResponder(
        std.testing.allocator,
        &responder_identity,
        @splat(seeds[3]),
        @splat(0xb2),
        transport,
    );
    try openPair(initiator, responder);
}

test "a record body shorter than its tag retires the channel" {
    const gpa = std.testing.allocator;
    var initiator: sealed.SealedChannel = undefined;
    var responder: sealed.SealedChannel = undefined;
    try openedPair(&initiator, &responder, .{ 9, 10, 11, 12 });
    defer initiator.deinit(gpa);
    defer responder.deinit(gpa);

    // A header claiming five body bytes: no room for the sixteen-byte tag,
    // so there is nothing to authenticate and the open is refused before
    // any cipher state moves.
    const wire = [_]u8{ 0, 5, 1, 2, 3, 4, 5 };
    try std.testing.expectError(error.MessageTooShort, responder.ingest(gpa, &wire));
    try std.testing.expect(!responder.isOpen());
}

test "releasing or retiring a sealed record wipes its plaintext immediately" {
    const gpa = std.testing.allocator;
    var initiator: sealed.SealedChannel = undefined;
    var responder: sealed.SealedChannel = undefined;
    try openedPair(&initiator, &responder, .{ 13, 14, 15, 16 });
    defer initiator.deinit(gpa);
    defer responder.deinit(gpa);

    const long_len = 300;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try initiator.sealBytes(gpa, &wire, &(@as([long_len]u8, @splat('a'))));
    const first = try responder.ingest(gpa, wire.items);
    try std.testing.expectEqual(wire.items.len, first.consumed);
    try std.testing.expectEqual(@as(usize, long_len), first.event.plaintext.len);
    try std.testing.expectEqual(@as(u32, long_len), responder.plain_used);
    try std.testing.expectEqualSlices(u8, first.event.plaintext, responder.pendingPlaintext().?);
    responder.releasePlaintext();
    try std.testing.expectEqual(@as(u32, 0), responder.plain_used);
    for (responder.plain[0..long_len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    wire.clearRetainingCapacity();
    try initiator.sealBytes(gpa, &wire, "tiny");
    const second = try responder.ingest(gpa, wire.items);
    try std.testing.expectEqualStrings("tiny", second.event.plaintext);
    try std.testing.expectEqual(@as(u32, 4), responder.plain_used);
    responder.fail();
    try std.testing.expect(responder.pendingPlaintext() == null);
    try std.testing.expectEqual(@as(u32, 0), responder.plain_used);
    for (responder.plain[0..long_len]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "a transport symbol past the prologue bound is refused before any key work" {
    const identity = crypto.SecretKey.fromSeed(@splat(5));
    const long_symbol: [sealed.max_transport_bytes + 1]u8 = @splat('x');
    try std.testing.expectError(error.TransportTooLong, sealed.SealedChannel.initResponder(
        std.testing.allocator,
        &identity,
        @splat(6),
        @splat(0xb3),
        &long_symbol,
    ));
    try std.testing.expectError(error.TransportTooLong, sealed.SealedChannel.initInitiator(
        std.testing.allocator,
        &identity,
        crypto.SecretKey.fromSeed(@splat(7)).publicKey(),
        @splat(8),
        @splat(0x73),
        &long_symbol,
    ));
    var at_bound = try sealed.SealedChannel.initResponder(std.testing.allocator, &identity, @splat(9), @splat(0xb4), long_symbol[1..]);
    at_bound.deinit(std.testing.allocator);
}

test "a suffix park cannot keep fails the channel" {
    const gpa = std.testing.allocator;

    const initiator_identity = crypto.SecretKey.fromSeed(@splat(9));
    const responder_identity = crypto.SecretKey.fromSeed(@splat(10));

    var initiator = try sealed.SealedChannel.initInitiator(
        std.testing.allocator,
        &initiator_identity,
        responder_identity.publicKey(),
        @splat(11),
        @splat(0x74),
        transport,
    );
    defer initiator.deinit(gpa);
    var responder = try sealed.SealedChannel.initResponder(
        std.testing.allocator,
        &responder_identity,
        @splat(12),
        @splat(0xb5),
        transport,
    );
    defer responder.deinit(gpa);
    try openPair(&initiator, &responder);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try initiator.sealBytes(gpa, &wire, "lost record");

    // The caller's buffer expires after a refused park, so the record is
    // gone and no later one can open behind it.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, responder.park(failing.allocator(), wire.items));
    try std.testing.expect(!responder.isOpen());
    try std.testing.expect(!responder.hasStagedInbound());
}

test "canMoveInbound is true for a lent record or a whole staged unit and false for the front of one" {
    const gpa = std.testing.allocator;
    var initiator: sealed.SealedChannel = undefined;
    var responder: sealed.SealedChannel = undefined;
    try openedPair(&initiator, &responder, .{ 21, 22, 23, 24 });
    defer initiator.deinit(gpa);
    defer responder.deinit(gpa);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try initiator.sealBytes(gpa, &wire, "first");
    const first_len = wire.items.len;
    try initiator.sealBytes(gpa, &wire, "second");

    try std.testing.expect(!responder.canMoveInbound());
    // Cuts inside the record header and inside its body.
    for (1..first_len) |cut| {
        try responder.park(gpa, wire.items[0..cut]);
        try std.testing.expect(responder.hasStagedInbound());
        try std.testing.expect(!responder.canMoveInbound());
        responder.staged.truncate(0);
    }

    try responder.park(gpa, wire.items[0 .. first_len + 2]);
    try std.testing.expect(responder.canMoveInbound());
    const step = try responder.ingest(gpa, &.{});
    try std.testing.expectEqualStrings("first", step.event.plaintext);
    // The record is lent, so the owner can still move it.
    try std.testing.expect(responder.canMoveInbound());
    responder.releasePlaintext();
    // Only the front of the second record is staged now.
    try std.testing.expect(responder.hasStagedInbound());
    try std.testing.expect(!responder.canMoveInbound());
}

test "fragmented sealed records use bounded geometric storage" {
    const gpa = std.testing.allocator;
    var initiator: sealed.SealedChannel = undefined;
    var responder: sealed.SealedChannel = undefined;
    try openedPair(&initiator, &responder, .{ 21, 22, 23, 24 });
    defer initiator.deinit(gpa);
    var counting: @import("../support/alloc_metrics.zig").CountingAllocator = .{ .backing = gpa };
    const allocator = counting.allocator();
    defer responder.deinit(allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    const body: [4096]u8 = @splat('x');
    try initiator.sealBytes(gpa, &wire, &body);
    for (wire.items, 0..) |_, i| {
        const step = try responder.ingest(allocator, wire.items[i..][0..1]);
        try std.testing.expectEqual(@as(usize, 1), step.consumed);
        try std.testing.expect(responder.staged.buf.len <= wire.items.len);
        if (i + 1 == wire.items.len) {
            try std.testing.expectEqualSlices(u8, &body, step.event.plaintext);
            responder.releasePlaintext();
        } else try std.testing.expect(step.event == .need_input);
    }
    // Initial byte, at most one growth per doubling, one scratch allocation,
    // and at most one shrink to the steady retention budget.
    try std.testing.expect(counting.allocs <= std.math.log2_int_ceil(usize, wire.items.len) + 3);
}

test "a steady sealed channel carries no handshake state" {
    // The handshake's Noise state, identity proof, and pending message live
    // in a block freed at completion, so the per-session cost stays small
    // however large a handshake message grows.
    try std.testing.expect(@sizeOf(sealed.SealedChannel) <= 320);
}

test "the handshake block is freed on both sides once the last message is taken" {
    var initiator: sealed.SealedChannel = undefined;
    var responder: sealed.SealedChannel = undefined;
    try openedPair(&initiator, &responder, .{ 21, 22, 23, 24 });
    defer initiator.deinit(std.testing.allocator);
    defer responder.deinit(std.testing.allocator);

    try std.testing.expect(initiator.isOpen() and responder.isOpen());
    try std.testing.expect(!initiator.hasPendingWire() and !responder.hasPendingWire());
    try std.testing.expectEqual(null, initiator.handshake);
    try std.testing.expectEqual(null, responder.handshake);
}

test "a dialer that completed keeps its block only until message three is taken" {
    const gpa = std.testing.allocator;
    const initiator_identity = crypto.SecretKey.fromSeed(@splat(31));
    const responder_identity = crypto.SecretKey.fromSeed(@splat(32));
    var initiator = try sealed.SealedChannel.initInitiator(gpa, &initiator_identity, responder_identity.publicKey(), @splat(33), @splat(0x75), transport);
    defer initiator.deinit(gpa);
    var responder = try sealed.SealedChannel.initResponder(gpa, &responder_identity, @splat(34), @splat(0xb6), transport);
    defer responder.deinit(gpa);

    var msg1 = (try initiator.takeWire(gpa)).?;
    defer msg1.deinit();
    _ = try responder.ingest(gpa, msg1.bytes());
    var msg2 = (try responder.takeWire(gpa)).?;
    defer msg2.deinit();
    _ = try initiator.ingest(gpa, msg2.bytes());

    // Open, with message three still owed to the wire.
    try std.testing.expect(initiator.isOpen() and initiator.hasPendingWire());
    try std.testing.expect(initiator.handshake != null);
    var msg3 = (try initiator.takeWire(gpa)).?;
    defer msg3.deinit();
    try std.testing.expectEqual(null, initiator.handshake);
    try std.testing.expectEqual(null, try initiator.takeWire(gpa));
}

test "a channel retired mid-handshake frees its block at deinit" {
    const gpa = std.testing.allocator;
    const identity = crypto.SecretKey.fromSeed(@splat(41));
    var responder = try sealed.SealedChannel.initResponder(gpa, &identity, @splat(42), @splat(0xb7), transport);
    const junk: [sealed.msg1_wire_bytes]u8 = @splat(0xa5);
    try std.testing.expectError(error.DecryptFailed, responder.ingest(gpa, &junk));
    try std.testing.expect(!responder.isOpen() and !responder.hasPendingWire());
    // The testing allocator reports the block if `deinit` leaves it.
    responder.deinit(gpa);
}

test "an allocation refusal at construction leaves nothing behind" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const gpa = failing.allocator();
    const identity = crypto.SecretKey.fromSeed(@splat(51));
    const remote = crypto.SecretKey.fromSeed(@splat(52)).publicKey();
    try std.testing.expectError(error.OutOfMemory, sealed.SealedChannel.initInitiator(gpa, &identity, remote, @splat(53), @splat(0x76), transport));
    try std.testing.expectError(error.OutOfMemory, sealed.SealedChannel.initResponder(gpa, &identity, @splat(54), @splat(0xb8), transport));
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}
