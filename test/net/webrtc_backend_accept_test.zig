//! The WebRTC backend's accept path over a stubbed sidecar: what an inbound
//! exchange that fails, or arrives at a full stash, publishes to the accept.

const std = @import("std");
const net = @import("net");
const webrtc = @import("webrtc");
const stub = @import("webrtc_sidecar_stub.zig");

fn ignoreOffer(_: *anyopaque, _: i32, _: []const u8, _: []const u8) anyerror!void {}
fn ignoreAnswer(_: *anyopaque, _: i32, _: []const u8, _: []const u8) anyerror!void {}
fn ignoreCandidate(_: *anyopaque, _: i32, _: []const u8) anyerror!void {}

test "backend maps failed pre-open WebRTC peer distinctly from clean close" {
    stub.open_result = webrtc.result.err;
    stub.freed_peers = 0;
    defer {
        stub.open_result = webrtc.result.would_block;
        stub.freed_peers = 0;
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

    // Fill every seat, take the first outcome, and admit one more so the
    // stash wraps. Each accept must see its own cause in arrival order.
    const bound = backend.accept_stash.buffer.len;
    var completions: [1]net.completion.Completion = undefined;
    _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(1000) });
    _ = try backend.poll(&completions, 0);
    try std.testing.expectEqual(@as(usize, 1), stub.freed_peers);
    try std.testing.expectEqual(@as(usize, 0), backend.adopting.count());
    try std.testing.expectEqual(@as(usize, 1), backend.accept_stash.len);

    stub.open_result = webrtc.result.closed;
    for (1..bound) |index| _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(1000 + index) });
    _ = try backend.poll(&completions, 0);
    try std.testing.expectEqual(bound, backend.accept_stash.len);

    for (0..bound + 1) |i| {
        try backend.submitAccept(i + 1, webrtc.Backend.listen_fd);
        try std.testing.expectEqual(1, try backend.peek(&completions));
        const expected: anyerror = if (i == 0 or i == bound) error.WebRtcChannelFailed else error.WebRtcChannelClosed;
        try std.testing.expectEqual(expected, completions[0].failure.?);
        if (i == 0) {
            stub.open_result = webrtc.result.err;
            _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(2000) });
            _ = try backend.poll(&completions, 0);
            try std.testing.expectEqual(bound, backend.accept_stash.len);
        }
    }
    try std.testing.expectEqual(0, backend.accept_stash.len);
    try std.testing.expectEqual(@as(usize, 0), backend.inbound_exchanges.load(.monotonic));
}

test "a failed inbound exchange fails its own accept and leaves the listener accepting" {
    stub.open_result = webrtc.result.err;
    stub.freed_peers = 0;
    defer {
        stub.open_result = webrtc.result.would_block;
        stub.freed_peers = 0;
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

    // The loop stops accepting on any accept failure that does not name a
    // retired arrival, so both publication paths must name one.
    var completions: [1]net.completion.Completion = undefined;
    _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(105) });
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try backend.submitAccept(1, webrtc.Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 1), try backend.peek(&completions));
    try std.testing.expectEqual(error.WebRtcChannelFailed, completions[0].failure.?);
    try std.testing.expect(completions[0].failure_origin == .retired_arrival);

    try backend.submitAccept(2, webrtc.Backend.listen_fd);
    _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(106) });
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 2), completions[0].user_data);
    try std.testing.expectEqual(error.WebRtcChannelFailed, completions[0].failure.?);
    try std.testing.expect(completions[0].failure_origin == .retired_arrival);
}

test "inbound exchanges past the bound are refused before they cost anything" {
    stub.open_result = webrtc.result.err;
    stub.freed_peers = 0;
    defer {
        stub.open_result = webrtc.result.would_block;
        stub.freed_peers = 0;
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

    // No accept is waiting, so every failed exchange keeps its seat in the
    // stash, and the stash is exactly as large as the bound.
    const bound = backend.accept_stash.buffer.len;
    for (0..bound) |index| _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(1000 + index) });
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(bound, backend.accept_stash.len);
    try std.testing.expectEqual(bound, stub.freed_peers);

    // The refusal closes the peer it was handed and leaves the backend whole.
    try std.testing.expectError(error.AcceptBacklogFull, backend.adoptAnswerer(.{ .peer = @ptrFromInt(2000) }));
    try std.testing.expectEqual(bound + 1, stub.freed_peers);
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(bound, backend.accept_stash.len);

    // One accept takes one outcome, which frees one seat.
    try backend.submitAccept(7, webrtc.Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 1), try backend.peek(&completions));
    _ = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(2001) });
    try std.testing.expectError(error.AcceptBacklogFull, backend.adoptAnswerer(.{ .peer = @ptrFromInt(2002) }));
}
