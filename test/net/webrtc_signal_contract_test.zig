//! The contract between the WebRTC resident and the Rust library behind it:
//! a length the library reports for an offer, an answer, or a candidate is
//! held to the buffer the resident offered, and a longer one is refused
//! `SignalFailed` instead of read. A packet count is held the same way: bytes
//! within the buffer offered, a named wait or end, or a fault.

const std = @import("std");
const webrtc = @import("webrtc");
const stub = @import("webrtc_sidecar_stub.zig");

fn resetSignalStub() void {
    stub.create_offer_result = webrtc.result.would_block;
    stub.create_answer_result = webrtc.result.would_block;
    stub.create_signal_len = 0;
    stub.candidate_bytes_to_emit = 0;
    stub.candidate_ok_past_cap = false;
}

test "webrtc signal verbs refuse an ok result longer than the buffer they offered" {
    defer resetSignalStub();
    var peer: webrtc.Peer = .{ .peer = @ptrFromInt(104) };
    var small: [64]u8 = undefined;
    // Wider than the cap, so the buffer offered is the cap and not the caller's.
    var wide: [webrtc.max_signal_bytes + 8]u8 = undefined;
    var out_len: usize = 0;

    stub.create_offer_result = webrtc.result.ok;
    stub.create_signal_len = small.len + 1;
    try std.testing.expectError(error.SignalFailed, peer.createOffer(&small, &out_len));
    stub.create_signal_len = webrtc.max_signal_bytes + 1;
    try std.testing.expectError(error.SignalFailed, peer.createOffer(&wide, &out_len));
    stub.create_signal_len = small.len;
    try std.testing.expectEqual(small.len, (try peer.createOffer(&small, &out_len)).len);

    stub.create_answer_result = webrtc.result.ok;
    stub.create_signal_len = small.len + 1;
    try std.testing.expectError(error.SignalFailed, peer.createAnswer(&small, &out_len));
    stub.create_signal_len = webrtc.max_signal_bytes + 1;
    try std.testing.expectError(error.SignalFailed, peer.createAnswer(&wide, &out_len));

    stub.candidate_ok_past_cap = true;
    stub.candidate_bytes_to_emit = small.len + 1;
    try std.testing.expectError(error.SignalFailed, peer.nextLocalCandidate(&small, &out_len));
    stub.candidate_bytes_to_emit = webrtc.max_ice_candidate_bytes + 1;
    try std.testing.expectError(error.SignalFailed, peer.nextLocalCandidate(&wide, &out_len));
    stub.candidate_bytes_to_emit = small.len;
    const candidate = (try peer.nextLocalCandidate(&small, &out_len)) orelse return error.ExpectedCandidate;
    try std.testing.expectEqual(small.len, candidate.len);
}

test "every count a webrtc packet verb can report is bytes offered, a named end, or a fault" {
    defer {
        stub.receive_result = webrtc.result.would_block;
        stub.send_result = webrtc.result.would_block;
    }
    var peer: webrtc.Peer = .{ .peer = @ptrFromInt(105) };
    var storage: [8]u8 = @splat(0);
    for (0..storage.len + 1) |len| {
        const offered: isize = @intCast(len);
        var reported: [12]isize = undefined;
        // Every count from below the named codes to past the buffer, and the
        // two ends of the type.
        for (reported[0..10], 0..) |*count, i| count.* = offered + 1 - @as(isize, @intCast(i));
        reported[10] = std.math.minInt(isize);
        reported[11] = std.math.maxInt(isize);
        for (reported) |count| {
            stub.receive_result = count;
            stub.send_result = count;
            const received = peer.tryReceivePacket(storage[0..len]);
            const sent = peer.trySendPacket(storage[0..len]);
            if (count == webrtc.result.would_block) {
                try std.testing.expectError(error.WouldBlock, received);
                try std.testing.expectError(error.WouldBlock, sent);
            } else if (count == webrtc.result.buffer_too_small) {
                try std.testing.expectError(error.BufferTooSmall, received);
                try std.testing.expectError(error.BufferTooSmall, sent);
            } else if (count < 0 or count > offered) {
                try std.testing.expectError(error.Failed, received);
                try std.testing.expectError(if (count == webrtc.result.closed) error.Closed else error.Failed, sent);
            } else {
                // A receive of nothing is the clean end of the stream.
                if (count == 0) {
                    try std.testing.expectError(error.Closed, received);
                } else {
                    try std.testing.expectEqual(@as(usize, @intCast(count)), try received);
                }
                try std.testing.expectEqual(@as(usize, @intCast(count)), try sent);
            }
        }
    }
}
