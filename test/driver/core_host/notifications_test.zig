//! FLUSH and CLOSE share their reserved seats across delivery and reconnects.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const engine = glowcap.ocapn.engine;
const driver = glowcap.driver;
const Host = driver.core.Host;
const frame_cap = harness.frame_cap;
const publishAndOpenAccepted = harness.publishAndOpenAccepted;
const pressure = glowcap.foundation.pressure;

test "queueUniqueSessionAction keeps one flush and one close per session" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x0b)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    const a_session = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7101", &.{});
    const b_session = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7102", &.{});
    const a = a_session.peer_handle;
    const b = b_session.peer_handle;
    driver.core.testing.queueUniqueSessionAction(&host, .flush, a);
    driver.core.testing.queueUniqueSessionAction(&host, .flush, a);
    driver.core.testing.queueUniqueSessionAction(&host, .close, a);
    driver.core.testing.queueUniqueSessionAction(&host, .close, a);
    driver.core.testing.queueUniqueSessionAction(&host, .flush, b);
    var flushes: usize = 0;
    var closes: usize = 0;
    while (try host.nextAction()) |action| {
        switch (action) {
            .flush => |id| {
                flushes += 1;
                try std.testing.expect(id == a or id == b);
            },
            .close => |id| {
                closes += 1;
                try std.testing.expectEqual(a, id);
            },
            else => try std.testing.expect(false),
        }
    }
    try std.testing.expectEqual(@as(usize, 2), flushes);
    try std.testing.expectEqual(@as(usize, 1), closes);
}

test "session notification reservations cost the same empty or full" {
    var host = test_host.init(std.testing.allocator, @splat(0x2b), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    var handles: [64]engine.PeerHandle = undefined;
    for (&handles) |*handle| {
        const session = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7103", &.{});
        handle.* = session.peer_handle;
        while (try host.nextAction()) |_| {}
    }
    const reserved = host.actions.list.capacity;
    for (handles) |handle| {
        driver.core.testing.queueUniqueSessionAction(&host, .flush, handle);
        driver.core.testing.queueUniqueSessionAction(&host, .close, handle);
        try host.reserveActions(0);
    }
    try std.testing.expectEqual(reserved, host.actions.list.capacity);
    for (handles) |handle| {
        try std.testing.expectEqual(handle, (try host.takeAction()).?.flush);
        try std.testing.expectEqual(handle, (try host.takeAction()).?.close);
        try host.reserveActions(0);
    }
    try std.testing.expectEqual(reserved, host.actions.list.capacity);
}

test "reserved session notifications remain allocation-free after mint" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var host = test_host.init(failing.allocator(), @as([32]u8, @splat(0x2b)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    const session = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7103", &.{});

    // A queued frame and a terminal verdict can both need notification after
    // protocol ownership has moved. Mint reserved these two slots; neither
    // enqueue may consult the allocator in that irreversible window.
    failing.fail_index = failing.alloc_index;
    driver.core.testing.queueUniqueSessionAction(&host, .flush, session.peer_handle);
    driver.core.testing.queueUniqueSessionAction(&host, .close, session.peer_handle);
    try std.testing.expect(!failing.has_induced_failure);

    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect((try host.takeAction()).? == .flush);
    try std.testing.expect((try host.takeAction()).? == .close);

    // A reservation is reusable capacity, not a one-shot tail index. Repeated
    // pop/push cycles must compact the dead prefix without allocating or ever
    // reaching appendAssumeCapacity at the physical end of the backing.
    failing.fail_index = failing.alloc_index;
    for (0..256) |_| {
        driver.core.testing.queueUniqueSessionAction(&host, .flush, session.peer_handle);
        try std.testing.expect((try host.takeAction()).? == .flush);
    }
    try std.testing.expect(!failing.has_induced_failure);
}

test "a node flush uses the existing session reservation under pressure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();
    var host = test_host.init(allocator, @splat(0x2b), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    const session = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7103", &.{});
    while (try host.nextAction()) |_| {}
    // Leave only the two seats this session owns.
    const completions = host.actions.list.capacity - 2;
    for (0..completions) |i| host.actions.pushReserved(.{ .failed = .{
        .peer_handle = null,
        .vow_id = i + 1,
        .failure = .closed,
        .message = .fallback,
        .cause = .{},
    } });
    try host.node.actions.queue.push(allocator, .{ .flush = session.peer_handle });
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try host.flushSession(session);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(!host.node.hasAction());
    for (0..completions) |i| try std.testing.expectEqual(i + 1, (try host.nextAction()).?.failed.vow_id);
    try std.testing.expectEqual(session.peer_handle, (try host.nextAction()).?.flush);
}

test "reconnects behind a live flush keep the action queue bounded and ordered" {
    const heap: *pressure.Heap = try .create(std.testing.allocator, .one_thread);
    defer heap.destroy();
    const limits = try Host.memoryLimitsUnder(512 * 1024, frame_cap);
    var limit = try pressure.Allocator.init(heap.allocator(), limits);
    try reconnectBehindFlush(&limit);
    try std.testing.expectEqual(0, limit.allocated());
}

fn reconnectBehindFlush(limit: *pressure.Allocator) !void {
    const addresses = [_][]const u8{ "127.0.0.1:7401", "127.0.0.1:7402", "127.0.0.1:7403", "127.0.0.1:7404" };
    var host = try Host.initLimited(limit, @splat(0x71), @splat(0x72), harness.nextRouteOptions());
    defer host.deinit();
    try host.ensureAdvertisedLocator("tcp");
    const first = try host.openDialedLocator(harness.tcpLocator(addresses[0]));
    try std.testing.expectEqual(first.peer_handle, (try host.peekAction()).?.flush);
    for (0..2) |wave| {
        const target = harness.tcpLocator(addresses[3]);
        const lost = try host.openDialedLocator(target);
        const keep = try host.openDialedLocator(harness.tcpLocator(addresses[wave + 1]));
        try host.releaseSession(lost);
        for (0..64) |turn| {
            const session = try host.openDialedLocator(target);
            if (turn % 2 == 0) _ = try host.transportClosed(session, "link down", .ended, 0);
            try host.releaseSession(session);
        }
        // At most two live notices per session, with fewer retired
        // notices than live ones once the last release returns.
        try std.testing.expect(host.actions.liveLen() <= 4 * host.sessions.count());
        if (wave == 0) try std.testing.expectEqual(first.peer_handle, (try host.nextAction()).?.flush);
        try std.testing.expectEqual(keep.peer_handle, (try host.nextAction()).?.flush);
    }
    try std.testing.expect(try host.nextAction() == null);
}
