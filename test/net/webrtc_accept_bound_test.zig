//! How many inbound offers a WebRTC backend's listener holds, and what one
//! failed offer costs it, against the scripted sidecar.

const std = @import("std");
const net = @import("net");
const webrtc = @import("webrtc");
const stub = @import("webrtc_sidecar_stub.zig");

const ignoreOffer = stub.ignoreOffer;
const ignoreAnswer = stub.ignoreAnswer;
const ignoreCandidate = stub.ignoreCandidate;

test "a failed inbound exchange completes the accept as that arrival's failure" {
    stub.open_result = webrtc.result.err;
    defer stub.open_result = webrtc.result.would_block;

    var resident: webrtc.Resident = .{ .endpoint = @ptrFromInt(1) };
    var backend = try webrtc.Backend.initBound(
        std.testing.allocator,
        &resident,
        .{ .ctx = undefined, .sendOffer = ignoreOffer, .sendAnswer = ignoreAnswer, .sendCandidate = ignoreCandidate },
        1,
        64,
    );
    defer backend.deinit();

    // Armed first, then stashed: both publications name the arrival, so the
    // accept owner keeps its listener.
    var completions: [1]net.completion.Completion = undefined;
    for ([_]bool{ true, false }, 0..) |armed_first, round| {
        if (armed_first) try backend.submitAccept(7, webrtc.Backend.listen_fd);
        _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(110 + round) });
        if (!armed_first) {
            try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
            try backend.submitAccept(7, webrtc.Backend.listen_fd);
        }
        try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
        try std.testing.expectEqual(@as(u64, 7), completions[0].user_data);
        try std.testing.expect(completions[0].result < 0);
        try std.testing.expectEqual(@as(?anyerror, error.WebRtcChannelFailed), completions[0].failure);
        try std.testing.expectEqual(.retired_arrival, completions[0].failure_origin);
    }
}

test "an offer past the accepts in flight is refused and the backend keeps serving" {
    stub.freed_peers = 0;
    defer stub.freed_peers = 0;

    var resident: webrtc.Resident = .{ .endpoint = @ptrFromInt(1) };
    var backend = try webrtc.Backend.initBound(
        std.testing.allocator,
        &resident,
        .{ .ctx = undefined, .sendOffer = ignoreOffer, .sendAnswer = ignoreAnswer, .sendCandidate = ignoreCandidate },
        1,
        64,
    );
    defer backend.deinit();
    try std.testing.expectEqual(webrtc.max_accepts_in_flight, backend.accept_stash.buffer.len);

    // One drain holds more adoptions than the listener may. Those past the
    // bound are closed, and none of them fails the poll.
    const over = 3;
    for (0..webrtc.max_accepts_in_flight + over) |index| {
        _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(1000 + index) });
    }
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(webrtc.max_accepts_in_flight, backend.adopting.count());
    try std.testing.expectEqual(@as(usize, over), stub.freed_peers);
    try std.testing.expectEqual(@as(usize, 0), backend.signal_work.items.len);
}

test "opened offers past the accepts in flight are refused until one is claimed" {
    stub.freed_peers = 0;
    stub.open_result = webrtc.result.ok;
    defer {
        stub.freed_peers = 0;
        stub.open_result = webrtc.result.would_block;
    }

    var resident: webrtc.Resident = .{ .endpoint = @ptrFromInt(1) };
    var backend = try webrtc.Backend.initBound(
        std.testing.allocator,
        &resident,
        .{ .ctx = undefined, .sendOffer = ignoreOffer, .sendAnswer = ignoreAnswer, .sendCandidate = ignoreCandidate },
        1,
        64,
    );
    defer backend.deinit();

    const over = 3;
    for (0..webrtc.max_accepts_in_flight + over) |index| {
        _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(1000 + index) });
    }
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(webrtc.max_accepts_in_flight, backend.accept_stash.len);
    try std.testing.expectEqual(@as(usize, over), stub.freed_peers);

    try backend.submitAccept(9, webrtc.Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expect(completions[0].result >= 0);
    _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(5000) });
    _ = try backend.poll(&completions, 0);
    try std.testing.expectEqual(webrtc.max_accepts_in_flight, backend.accept_stash.len);
    try std.testing.expectEqual(@as(usize, over), stub.freed_peers);
}
