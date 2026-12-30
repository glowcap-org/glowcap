//! What a take of outbound frames owes a sealed session whose frame cannot be
//! sealed, and what a drain does with input it cannot resume for memory. A take
//! runs no listener, so the drain that follows it breaks what the session held.

const std = @import("std");
const glowcap = @import("glowcap");
const capture = @import("../../support/capture.zig");
const test_host = @import("../../support/core_host.zig");
const sealed_pair = @import("../../support/sealed_pair.zig");
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;
const harness = @import("harness.zig");

const Host = glowcap.driver.core.Host;

test "a take that cannot seal its frame breaks the session's promises in the next drain" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x71);
    const seed_b: [32]u8 = @splat(0x72);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0x73, Host.Options.init(.unchecked, harness.frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x74, Host.Options.init(.unchecked, harness.frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    var broken = false;
    try a.vowOn(try a.fetch(pair.a, "widget"), .{ .ctx = &broken, .func = capture.captureBroken });
    glowcap.driver.core.testing.exhaustSealNonces(pair.a);
    try std.testing.expectError(error.SealedChannelFailed, pair.a.takeStreamOutbound());
    try std.testing.expect(!broken);
    try std.testing.expect(pair.a.lifecyclePhase().condemned());
    try std.testing.expectEqualStrings("NonceExhausted", pair.a.served.port.peer.lastAbort().?.error_name);
    // The frame left the queue unsealed, so nothing may follow it.
    try std.testing.expect(try pair.a.takeStreamOutbound() == null);

    var closes: usize = 0;
    _ = try sealed_pair.drainSealedActions(&.{&a}, &closes);
    try std.testing.expect(broken);
    try std.testing.expectEqual(@as(usize, 1), closes);
}

test "a take with no memory to seal its frame keeps the frame and the session" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x77);
    const seed_b: [32]u8 = @splat(0x78);
    var failing = FailingOnce.init(allocator, std.math.maxInt(usize));
    var a = sealed_pair.sealedHost(failing.allocator(), seed_a, 0x79, Host.Options.init(.unchecked, harness.frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x7a, Host.Options.init(.unchecked, harness.frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    _ = try a.fetch(pair.a, "widget");
    const queued = pair.a.served.queuedOutboundBytes();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, pair.a.takeStreamOutbound());
    try std.testing.expect(failing.induced);
    try std.testing.expect(pair.a.sessionOpen());
    try std.testing.expectEqual(queued, pair.a.served.queuedOutboundBytes());
    // No limit refused it, so no room is waited for and the taker has the
    // failure to act on.
    try std.testing.expect(!pair.a.room.awaits_room);
    // The same frame is taken once there is memory, and its partner reads it.
    var taken = (try pair.a.takeStreamOutbound()).?;
    defer taken.payload.deinit();
    try b.feedBytes(pair.b, taken.payload.bytes());
    try std.testing.expect(pair.b.sessionOpen());
}

/// Append one outer-framed fetch by `client` to `stream`.
fn appendFetch(allocator: std.mem.Allocator, client: *Host, pair: harness.Pair, stream: *std.ArrayList(u8)) !void {
    _ = try client.fetch(pair.a, "nothing");
    var taken = (try pair.a.takeStreamOutbound()) orelse return error.MissingFetch;
    defer taken.payload.deinit();
    try stream.appendSlice(allocator, taken.prefixBytes());
    try stream.appendSlice(allocator, taken.payload.bytes());
}

test "a resume refused for memory ends its session with that cause and queues its close" {
    const allocator = std.testing.allocator;
    var ended: usize = 0;
    for (0..400) |refused| {
        var failing = FailingOnce.init(allocator, std.math.maxInt(usize));
        var client = test_host.init(allocator, @as([32]u8, @splat(0x75)), Host.Options.init(.unchecked, harness.frame_cap));
        defer client.deinit();
        var server = test_host.init(failing.allocator(), @as([32]u8, @splat(0x76)), Host.Options.init(.unchecked, harness.frame_cap));
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const pair = try harness.openPair(allocator, &client, &server, "127.0.0.1:7174", &dials);

        // The first fetch's answer reaches the waterline and holds the second.
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(allocator);
        for (0..2) |_| try appendFetch(allocator, &client, pair, &stream);
        pair.b.served.port.peer.outbound_budget = 1;
        try server.feedBytes(pair.b, stream.items);
        const held = pair.b.feed_tail.len;
        try std.testing.expect(held != 0 and pair.b.flow.feed_resume_pending);
        while (try pair.b.takeStreamOutbound()) |taken| {
            var packet = taken;
            packet.payload.deinit();
        }
        try std.testing.expectEqual(held, pair.b.feed_tail.len);

        failing.fail_index = failing.alloc_index + refused;
        failing.lasting = true;
        pair.b.resumeAtDrain();
        failing.fail_index = std.math.maxInt(usize);
        if (pair.b.isTerminating()) {
            const cause = pair.b.served.port.peer.lastAbort().?.error_name;
            if (std.mem.eql(u8, cause, "OutOfMemory")) {
                ended += 1;
                // The partner hears no abort, only the end of the stream.
                while (try pair.b.takeStreamOutbound()) |taken| {
                    var packet = taken;
                    defer packet.payload.deinit();
                    try client.feedBytes(pair.a, packet.prefixBytes());
                    try client.feedBytes(pair.a, packet.payload.bytes());
                }
                try std.testing.expect(pair.a.sessionOpen() and pair.a.served.partnerAbort() == null);
                try std.testing.expectEqual(@import("glowcap").driver.core.SessionEnd.clean, try client.transportClosed(pair.a, "stream ended", .ended, 0));
            } else try std.testing.expectEqualStrings("EventServeOutOfMemory", cause);
            var closes: usize = 0;
            while (try server.nextAction()) |action| closes += @intFromBool(action == .close);
            try std.testing.expectEqual(@as(usize, 1), closes);
        } else {
            try std.testing.expectEqual(@as(usize, 0), pair.b.feed_tail.len);
        }
        if (!failing.induced) break;
    } else return error.SweepDidNotEnd;
    try std.testing.expect(ended != 0);
}
