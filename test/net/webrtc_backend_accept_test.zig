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

    const peer: webrtc.Peer = .{ .peer = @ptrFromInt(105) };
    _ = try backend.adoptAnswerer(peer);
    var completions: [1]net.completion.Completion = undefined;
    _ = try backend.poll(&completions, 0);

    try std.testing.expectEqual(@as(usize, 1), stub.freed_peers);
    try std.testing.expectEqual(@as(usize, 0), backend.adopting.count());
    try std.testing.expectEqual(@as(usize, 1), backend.accept_stash.len);
    // Fill the remaining seats, claim the first refusal and wrap the tail.
    // Each subsequent accept must see its own cause in arrival order.
    const bound = backend.accept_stash.buffer.len;
    for (1..bound) |_| backend.accept_stash.pushBackAssumeCapacity(.{ .failed = error.TestBacklog });
    for (0..bound + 1) |i| {
        try backend.submitAccept(i + 1, webrtc.Backend.listen_fd);
        try std.testing.expectEqual(1, try backend.peek(&completions));
        const expected: anyerror = if (i == 0) error.WebRtcChannelFailed else if (i == bound) error.LastArrival else error.TestBacklog;
        try std.testing.expectEqual(expected, completions[0].failure.?);
        if (i == 0) backend.accept_stash.pushBackAssumeCapacity(.{ .failed = error.LastArrival });
    }
    try std.testing.expectEqual(0, backend.accept_stash.len);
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

test "signal drain failure retires current row and retries the next exactly once" {
    stub.freed_peers = 0;
    var resident: webrtc.Resident = .{ .endpoint = @ptrFromInt(1) };
    var backend = try webrtc.Backend.initBound(
        std.testing.allocator,
        &resident,
        .{ .ctx = undefined, .sendOffer = ignoreOffer, .sendAnswer = ignoreAnswer, .sendCandidate = ignoreCandidate },
        1,
        64,
    );
    defer backend.deinit();

    try std.testing.expectEqual(128, backend.accept_stash.buffer.len);
    while (backend.accept_stash.len < backend.accept_stash.buffer.len) {
        backend.accept_stash.pushBackAssumeCapacity(.{ .failed = error.TestBacklog });
    }
    const first_fd: i32 = 41;
    const first_peer: webrtc.Peer = .{ .peer = @ptrFromInt(101) };
    try backend.adopting.put(first_fd, .{ .peer = first_peer });
    try backend.by_id.put(@backingInt(first_peer.id()), first_fd);

    try backend.provideRemoteCandidate(first_fd, "first");
    try backend.provideRemoteCandidate(42, "second");
    var completions: [4]net.completion.Completion = undefined;
    try std.testing.expectError(error.AcceptBacklogFull, backend.poll(&completions, 0));

    try std.testing.expectEqual(@as(usize, 1), stub.freed_peers);
    try std.testing.expectEqual(@as(usize, 0), backend.adopting.count());
    try std.testing.expectEqual(@as(usize, 1), backend.signal_work.items.len);
    try std.testing.expectEqual(@as(i32, 42), backend.signal_work.items[0].candidate.fd);
    try std.testing.expectEqual(@as(usize, 255), backend.signal_payloads.free_len);

    _ = try backend.poll(&completions, 0);
    try std.testing.expectEqual(@as(usize, 0), backend.signal_work.items.len);
    try std.testing.expectEqual(@as(usize, 256), backend.signal_payloads.free_len);
    try std.testing.expectEqual(@as(usize, 1), stub.freed_peers);
}
