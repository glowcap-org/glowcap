//! The Host's memory limit: input is refused with nothing taken while the
//! Host holds its soft limit or more, an allocation past the hard limit fails
//! the work that asked and leaves the Host running, and a Host under any
//! limit neither passes it nor leaks.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const MemoryLimit = glowcap.foundation.memory_limit.MemoryLimit;
const Marks = glowcap.foundation.pressure.Marks;
const frame_cap = harness.frame_cap;
const publishAndOpenAccepted = harness.publishAndOpenAccepted;
const tcpLocator = harness.tcpLocator;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const roomy: u64 = 1 << 30;

fn marks(resume_at: u64, soft: u64, hard: u64) !Marks {
    return .init(resume_at, soft, hard, hard, hard);
}

fn limited(limit: *MemoryLimit, seed: u8) Host {
    var options = Host.Options.init(.unchecked, frame_cap);
    options.memory = limit;
    return test_host.init(limit.allocator(), @as([32]u8, @splat(seed)), options);
}

test "a Host refuses input at its soft limit and reads it once it holds less" {
    var limit = MemoryLimit.init(std.testing.allocator, try marks(1, roomy - frame_cap, roomy));
    {
        var host = limited(&limit, 0x81);
        defer host.deinit();
        var peer = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x82)), Host.Options.init(.unchecked, frame_cap));
        defer peer.deinit();

        const accepted = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7301", &.{});
        const extra = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7302", &.{});
        try peer.ensureAdvertisedLocator("tcp");
        const dialed = try peer.openDialedLocator(tcpLocator("127.0.0.1:7301"));
        defer peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();

        // The soft limit is set to exactly what the Host holds at rest.
        const held = limit.allocated();
        try limit.limiter.setMarks(try marks(held / 2, held, held + 16 * frame_cap));
        try expectError(error.OutOfMemory, host.feed(accepted, hello.view()));
        try std.testing.expect(!accepted.sessionOpen());
        try expectEqual(held, limit.allocated());
        try expectEqual(held, limit.limiter.kept);

        // Releasing a session brings the Host under its soft limit, and the
        // same frame is read without waiting for the resume point.
        try host.releaseSession(extra);
        try std.testing.expect(limit.allocated() < held);
        try std.testing.expect(limit.allocated() > held / 2);
        try host.feed(accepted, hello.view());
        try std.testing.expect(accepted.sessionOpen());
        try expectEqual(limit.allocated(), limit.limiter.kept);
        try host.releaseSession(accepted);
    }
    try expectEqual(0, limit.limiter.kept);
}

test "an allocation past the hard limit fails its own work and the Host carries on" {
    var limit = MemoryLimit.init(std.testing.allocator, try marks(1, roomy - frame_cap, roomy));
    {
        var host = limited(&limit, 0x83);
        defer host.deinit();
        _ = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7311", &.{});
        const held = limit.allocated();

        // Sixty-four bytes of room is less than a session needs.
        try limit.limiter.setMarks(try marks(1, held, held + frame_cap));
        try limit.limiter.setMarks(try marks(1, 2, held + 64));
        try expectError(error.OutOfMemory, publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7312", &.{}));
        try expectEqual(1, host.sessions.count());
        try expectEqual(held, limit.allocated());

        try limit.limiter.setMarks(try marks(1, roomy - frame_cap, roomy));
        _ = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7312", &.{});
        try expectEqual(2, host.sessions.count());
    }
    try expectEqual(0, limit.limiter.kept);
}

test "a memory limit that does not count the Host's allocator is refused" {
    var limit = MemoryLimit.init(std.testing.allocator, try marks(1, roomy - frame_cap, roomy));
    var options = Host.Options.init(.unchecked, frame_cap);
    options.memory = &limit;
    try expectError(error.InvalidMemoryLimit, Host.init(std.testing.allocator, @splat(0x84), @splat(0x85), options));

    // No frame fits between marks closer than the frame cap.
    var narrow = MemoryLimit.init(std.testing.allocator, try marks(1, roomy - frame_cap + 1, roomy));
    options.memory = &narrow;
    try expectError(error.InvalidMemoryLimit, Host.init(narrow.allocator(), @splat(0x84), @splat(0x85), options));

    var host = limited(&limit, 0x86);
    defer host.deinit();
    try expectError(error.InvalidSessionLimit, host.setSessionLimits(frame_cap + 1, null, null, null, null));
    try host.setSessionLimits(frame_cap - 1, null, null, null, null);
}

/// Open one session pair and bring it to rest with the acceptor under `limit`.
fn openUnder(limit: *MemoryLimit) !void {
    var host = limited(limit, 0x87);
    defer host.deinit();
    var peer = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x88)), Host.Options.init(.unchecked, frame_cap));
    defer peer.deinit();
    const pair = try harness.host_pair.openPair(&peer, &host, "127.0.0.1:7321");
    try pair.ah.releaseSession(pair.a);
    try pair.bh.releaseSession(pair.b);
}

test "a Host under every hard limit from too small to roomy never passes it and never leaks" {
    var opened: usize = 0;
    var failed: usize = 0;
    var hard: u64 = 2 * frame_cap;
    while (hard < 64 * frame_cap) : (hard += 256) {
        // The soft limit sits one frame under the hard limit, so each limit
        // meets the refusal before reading and the failure while working.
        var limit = MemoryLimit.init(std.testing.allocator, try marks(1, hard - frame_cap, hard));
        if (openUnder(&limit)) |_| {
            opened += 1;
        } else |_| failed += 1;
        try expectEqual(0, limit.limiter.kept);
        try expectEqual(0, limit.reserved);
    }
    try std.testing.expect(opened > 8 and failed > 8);
}
