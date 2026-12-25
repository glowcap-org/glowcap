//! A session the Host ended for its own failure keeps that failure. Whatever
//! fails afterwards joins it as a consequence, and every end of its transport
//! answers `SESSION` with the first cause (`session/ended.zig`).

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const sealed_pair = @import("../../support/sealed_pair.zig");
const capture = @import("../../support/capture.zig");
const harness = @import("harness.zig");

const driver = glowcap.driver;
const actors = glowcap.actors;
const model = glowcap.ocapn.model;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const testing = driver.core.testing;

/// An open pair whose `a` is the session under test.
const Rig = struct {
    client: Host,
    server: Host,
    dials: std.ArrayList(harness.ParkedDial) = .empty,
    pair: harness.Pair,

    fn open(rig: *Rig) !void {
        const options = Host.Options.init(.unchecked, harness.frame_cap);
        rig.dials = .empty;
        rig.client = test_host.init(std.testing.allocator, @splat(0x51), options);
        errdefer rig.client.deinit();
        rig.server = test_host.init(std.testing.allocator, @splat(0x52), options);
        errdefer rig.server.deinit();
        errdefer rig.dials.deinit(std.testing.allocator);
        rig.pair = try harness.openPair(std.testing.allocator, &rig.client, &rig.server, "127.0.0.1:7191", &rig.dials);
    }

    fn deinit(rig: *Rig) void {
        rig.dials.deinit(std.testing.allocator);
        rig.server.deinit();
        rig.client.deinit();
    }
};

fn expectEnd(host: *Host, session: *HostSession, end: driver.core.SessionEnd, cause: ?[]const u8, consequence: ?[]const u8) !void {
    for (0..2) |_| try std.testing.expectEqual(end, try host.transportClosed(session, "transport gone", .ended, 0));
    const recorded = session.lastAbort() orelse return try std.testing.expectEqualDeep(cause, null);
    try std.testing.expectEqualDeep(cause, @as(?[]const u8, recorded.error_name));
    try std.testing.expectEqualDeep(consequence, @as(?[]const u8, recorded.secondary_error_name.name()));
}

test "a session that refused a frame keeps that cause through every later failure" {
    const Later = enum { host_failure, unsealed_frame, stream_channel };
    for (std.enums.values(Later)) |later| {
        errdefer std.debug.print("later={t}\n", .{later});
        var rig: Rig = undefined;
        try rig.open();
        defer rig.deinit();
        const session = rig.pair.a;
        try std.testing.expectError(error.MalformedFrame, rig.client.feedBytes(session, "1:\xff"));
        // Refused and closed, and not condemned: its embedder has not reported.
        try std.testing.expect(session.sessionClosed() and !session.lifecyclePhase().condemned());
        const first = session.lastAbort().?.error_name;
        switch (later) {
            .host_failure => testing.condemnRemainingSessions(&rig.client, error.VatReleased, "host failed"),
            .unsealed_frame => testing.condemnUnsealed(&rig.client, session, error.VatReleased),
            .stream_channel => testing.retireSealedSession(&rig.client, session, error.VatReleased),
        }
        try expectEnd(&rig.client, session, .session, first, "VatReleased");
    }
}

/// Cancels its own session from inside a call.
const Canceller = struct {
    host: *Host,
    session: *HostSession,

    pub fn handle(self: *Canceller, _: *actors.Turn, _: actors.Delivery) !model.Argument {
        try self.host.beginSessionClose(self.session, .cancel, 0);
        return .{ .void = {} };
    }
};

test "a bad record after a cancel made in a call leaves the session cancelled" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x53);
    const seed_b: [32]u8 = @splat(0x54);
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0xa8, options);
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0xb8, options);
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);
    _ = try pair.b.served.publish(&b.vat, "canceller", Canceller, .{ .host = &b, .session = pair.b });
    var fetched = capture.CapturedRef{};
    try a.vowOn(try a.fetch(pair.a, "canceller"), .{ .ctx = &fetched, .func = capture.CapturedRef.record });
    try sealed_pair.pumpSealedPair(allocator, pair, null, null);
    try a.tell(pair.a, try fetched.require(), .{ .verb = "cancel", .args = &.{} });

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    while (try pair.a.takeOutbound()) |frame_value| {
        var frame = frame_value;
        defer frame.deinit();
        try wire.appendSlice(allocator, frame.bytes());
    }
    // One more record, with a body no key opens.
    const bad = wire.items.len;
    try pair.a.sealed.?.sealBytes(allocator, &wire, "x");
    wire.items[wire.items.len - 1] ^= 0xff;
    try std.testing.expect(wire.items.len > bad);

    try std.testing.expectError(error.DecryptFailed, b.feedBytes(pair.b, wire.items));
    try std.testing.expect(pair.b.lifecyclePhase().condemned());
    try std.testing.expectEqual(driver.core.SessionEnd.clean, try b.transportClosed(pair.b, "transport gone", .ended, 0));
}

test "a Host whose close meets a failure no retry clears names it on every session" {
    for ([_]bool{ false, true }) |cancels| {
        errdefer std.debug.print("cancels={}\n", .{cancels});
        var rig: Rig = undefined;
        try rig.open();
        defer rig.deinit();
        const session = rig.pair.a;
        // The call keeps the finish waiting, and its frame is owed.
        _ = try rig.client.fetch(session, "widget");
        rig.client.beginClose(.{ .finish = .unbounded }, 0);
        if (cancels) {
            rig.client.beginClose(.cancel, 0);
            try rig.client.progressClose(0);
        }
        // Only a broken invariant fails this drive, so the test hands the
        // close the refusal a Vat being torn down gives.
        testing.failCloseDrive(&rig.client, error.VatReleased);
        try std.testing.expect(session.isTerminating());
        // A cancel had already ended the session when its drive failed.
        try expectEnd(&rig.client, session, if (cancels) .clean else .session, "VatReleased", null);
    }
}
