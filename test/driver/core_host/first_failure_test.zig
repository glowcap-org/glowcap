//! A session the Host ended for its own failure keeps that failure. Whatever
//! fails afterwards joins it as a consequence, and every end of its transport
//! answers `SESSION` with the first cause (`session/ended.zig`).

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");

const driver = glowcap.driver;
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

test "a closed Host keeps how it closed when a drive of it fails" {
    var host = test_host.init(std.testing.allocator, @splat(0x53), Host.Options.init(.unchecked, harness.frame_cap));
    defer host.deinit();
    host.beginClose(.{ .finish = .{ .ms = 0 } }, 0);
    try host.progressClose(0);
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
    const closed = host.lifecycle;
    testing.failCloseDrive(&host, error.VatReleased);
    try std.testing.expectEqualDeep(closed, host.lifecycle);
    try std.testing.expectEqual(driver.CloseOutcome.timed_out, host.closeOutcome(true));
}

/// Leaves the Vat refusing every later admission, as one being torn down does.
const Releasing = struct {
    host: *Host,

    pub fn handle(self: *Releasing, _: *glowcap.actors.Turn, _: glowcap.actors.Delivery) !glowcap.ocapn.model.Argument {
        self.host.vat.tearing_down = true;
        return .{ .void = {} };
    }
};

/// Queues Host work that the tail of its own dispatch runs.
const Queuing = struct {
    host: *Host,
    releasing: glowcap.actors.Ref,

    pub fn handle(self: *Queuing, _: *glowcap.actors.Turn, _: glowcap.actors.Delivery) !glowcap.ocapn.model.Argument {
        for (0..2) |_| try self.host.vat.tell(self.releasing, .{ .verb = "go", .args = &.{} });
        return .{ .void = {} };
    }
};

test "a Host failure behind a served frame ends the session, and the feed took the frame" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    const session = rig.pair.b;
    const releasing = try rig.server.vat.spawn(Releasing, .{ .host = &rig.server });
    _ = try session.served.publish(&rig.server.vat, "queuing", Queuing, .{ .host = &rig.server, .releasing = releasing });
    var fetched: harness.CapturedRef = .{};
    try rig.client.vowOn(try rig.client.fetch(rig.pair.a, "queuing"), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
    try harness.host_pair.shuttleUntilQuiet(&.{rig.pair});
    try rig.client.tell(rig.pair.a, try fetched.require(), .{ .verb = "go", .args = &.{} });
    var frame = (try rig.pair.a.takeOutbound()) orelse return error.MissingCall;
    defer frame.deinit();
    const fed = rig.server.feed(session, frame.view());
    rig.server.vat.tearing_down = false;
    try fed;
    try std.testing.expect(session.isTerminating());
    // The same Vat refused the cancel of the session's queued turns.
    try expectEnd(&rig.server, session, .session, "VatReleased", "VatReleased");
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
