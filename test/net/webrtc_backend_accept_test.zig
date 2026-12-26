//! The WebRTC backend's accept path over a stubbed sidecar: what an inbound
//! exchange that fails, arrives at a full stash, or never opens publishes to
//! the accept.

const std = @import("std");
const crypto = @import("crypto");
const net = @import("net");
const webrtc = @import("webrtc");
const stub = @import("webrtc_sidecar_stub.zig");

fn ignoreOffer(_: *anyopaque, _: i32, _: []const u8, _: []const u8) anyerror!void {}
fn ignoreAnswer(_: *anyopaque, _: i32, _: []const u8, _: []const u8) anyerror!void {}
fn ignoreCandidate(_: *anyopaque, _: i32, _: []const u8) anyerror!void {}

test "a WebRTC adoption with no accept to complete does not grow the ready queue" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var resident: webrtc.Resident = .{ .endpoint = @ptrFromInt(1) };
    var backend = try webrtc.Backend.initBound(
        failing.allocator(),
        &resident,
        .{ .ctx = undefined, .sendOffer = ignoreOffer, .sendAnswer = ignoreAnswer, .sendCandidate = ignoreCandidate },
        1,
        64,
        .{ .establish_ms = 60_000 },
    );
    defer backend.deinit();

    const fd = try backend.adoptAnswerer(.{ .peer = @ptrFromInt(1000) });
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    const adopt = backend.adopting.getPtr(fd) orelse return error.MissingAdoptRow;
    // Fill every previously allocated completion seat, then refuse growth.
    for (0..backend.ready.items.capacity) |i| backend.ready.appendAssumeCapacity(.{ .user_data = i, .result = 0 });
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    try std.testing.expectEqual(@as(usize, 1), try backend.peek(&completions));
    try std.testing.expectEqual(@as(u64, 0), completions[0].user_data);
    try std.testing.expectEqual(@as(usize, 1), backend.adopting.count());

    adopt.due_ms = 0;
    try std.testing.expectEqual(@as(usize, 1), try backend.peek(&completions));
    try std.testing.expectEqual(@as(u64, 1), completions[0].user_data);
    try std.testing.expectEqual(@as(usize, 0), backend.adopting.count());
    try std.testing.expectEqual(@as(usize, 1), backend.accept_stash.len);
}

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
        .{},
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
        .{},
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
        .{},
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

test "exchanges that never open give their seats back at the establishment deadline" {
    stub.freed_peers = 0;
    stub.set_remote_result = webrtc.result.ok;
    stub.create_answer_result = webrtc.result.ok;
    stub.create_signal_len = 64;
    defer {
        stub.freed_peers = 0;
        stub.set_remote_result = webrtc.result.err;
        stub.create_answer_result = webrtc.result.would_block;
        stub.create_signal_len = 0;
        stub.next_connection_id = 2;
    }

    // Long enough that no exchange is due while the seats fill.
    const establish_ms = 60_000;
    var resident: webrtc.Resident = .{ .endpoint = @ptrFromInt(1) };
    var backend = try webrtc.Backend.initBound(
        std.testing.allocator,
        &resident,
        .{ .ctx = undefined, .sendOffer = ignoreOffer, .sendAnswer = ignoreAnswer, .sendCandidate = ignoreCandidate },
        1,
        64,
        .{ .establish_ms = establish_ms },
    );
    defer backend.deinit();
    const designator = crypto.SecretKey.fromSeed(@as([32]u8, @splat(0x63))).publicKey().toDesignator();

    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(i32, -1), backend.waitBoundMs(-1));
    const bound = backend.accept_stash.buffer.len;
    for (0..bound) |_| _ = try backend.startAnswer(&designator, "v=0 offer");
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(bound, backend.adopting.count());

    // An offer past the bound is refused before it builds a peer.
    const last_peer = stub.lastPeer();
    try std.testing.expectError(error.AcceptBacklogFull, backend.startAnswer(&designator, "v=0 offer"));
    try std.testing.expectEqual(last_peer, stub.lastPeer());

    // A park ends by the first deadline, and a sooner request stands.
    const wait_ms = backend.waitBoundMs(-1);
    try std.testing.expect(wait_ms > 0 and wait_ms <= establish_ms);
    try std.testing.expectEqual(@as(i32, 1), backend.waitBoundMs(1));

    // Bring every deadline to the present, as the clock would.
    var rows = backend.adopting.valueIterator();
    while (rows.next()) |row| row.due_ms -= establish_ms;
    try std.testing.expectEqual(@as(i32, 0), backend.waitBoundMs(-1));

    // Each accept takes one expired arrival, and each frees one seat once.
    for (0..bound) |index| {
        try backend.submitAccept(index + 1, webrtc.Backend.listen_fd);
        try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
        try std.testing.expectEqual(error.TimedOut, completions[0].failure.?);
        try std.testing.expect(completions[0].failure_origin == .retired_arrival);
        try std.testing.expectEqual(bound - index - 1, backend.inbound_exchanges.load(.monotonic));
    }
    try std.testing.expectEqual(bound, stub.freed_peers);
    try std.testing.expectEqual(@as(usize, 0), backend.adopting.count());
    try std.testing.expectEqual(@as(usize, 0), backend.by_id.count());
    try std.testing.expectEqual(@as(i32, -1), backend.waitBoundMs(-1));

    // The next offer is admitted, and a park with no other end returns for its
    // deadline.
    const fd = try backend.startAnswer(&designator, "v=0 offer");
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    const row = backend.adopting.getPtr(fd) orelse return error.MissingAdoptRow;
    row.due_ms = net.clock.nowMonotonicMs() + 20;
    try backend.submitAccept(bound + 1, webrtc.Backend.listen_fd);
    while (try backend.poll(&completions, -1) == 0) {}
    try std.testing.expectEqual(error.TimedOut, completions[0].failure.?);
    try std.testing.expectEqual(@as(usize, 0), backend.inbound_exchanges.load(.monotonic));
}
