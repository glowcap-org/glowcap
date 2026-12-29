//! A session's floor under the Host's memory limit. A session that holds no
//! more than its floor still has its calls read while the Host refuses new
//! work, up to the hard limit, so one session that fills the Host does not
//! make a quiet one wait.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const fixture = @import("memory_limit_fixture.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const pressure = glowcap.foundation.pressure;
const stream_framing = glowcap.foundation.stream_framing;
const model = glowcap.ocapn.model;
const openWidgetPair = @import("vow/widget_pair.zig").open;

const floor_bytes = 16 * 1024;

fn options() Host.Options {
    var set = Host.Options.init(.unchecked, harness.frame_cap);
    set.captp_version = .next;
    set.features = model.FeatureSet.full().forCaptpVersion(.next);
    set.memory_session_floor_bytes = floor_bytes;
    return set;
}

/// A server one partner has filled with unread answers, beside a second
/// partner that has sent nothing yet.
const Rig = struct {
    client: Host,
    server: Host,
    quiet_peer: Host,
    dials: std.ArrayList(harness.ParkedDial) = .empty,
    flooded: *driver.core.HostSession = undefined,
    flooder: *driver.core.HostSession = undefined,
    widget: model.Reference = undefined,
    quiet: *driver.core.HostSession = undefined,
    dialed: *driver.core.HostSession = undefined,
    hello: glowcap.foundation.Frame = undefined,

    fn open(self: *Rig, limit: *pressure.Allocator) !void {
        const allocator = std.testing.allocator;
        self.* = .{
            .client = test_host.init(allocator, @as([32]u8, @splat(0xd1)), options()),
            .server = try Host.initLimited(limit, @splat(0xd2), @splat(0xd3), options()),
            .quiet_peer = test_host.init(allocator, @as([32]u8, @splat(0xd4)), options()),
        };
        const opened = try openWidgetPair(allocator, &self.client, &self.server, &self.dials);
        self.flooder = opened.pair.a;
        self.flooded = opened.pair.b;
        self.widget = opened.widget;
        self.quiet = try harness.publishAndOpenAccepted(&self.server, "tcp", "127.0.0.1:7311", &.{});
        try self.quiet_peer.ensureAdvertisedLocator("tcp");
        self.dialed = try self.quiet_peer.openDialedLocator(harness.tcpLocator("127.0.0.1:7311"));
        self.hello = (try self.dialed.takeOutbound()) orelse return error.MissingHello;
        for (0..60) |_| try self.call();
        while (try self.server.nextAction()) |_| {}
        try std.testing.expect(Host.sessionHeldBytes(self.flooded) > floor_bytes);
        try std.testing.expect(Host.sessionHeldBytes(self.quiet) + self.hello.bytes().len <= floor_bytes);
    }

    /// One call from the flooding partner, whose answer it never takes.
    fn call(self: *Rig) !void {
        _ = try self.client.send(self.flooder, self.widget, .{ .verb = "poke", .args = &.{} });
        while (try self.client.nextAction()) |_| {}
        while (try self.flooder.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try self.server.feed(self.flooded, frame.view());
        }
    }

    fn close(self: *Rig) void {
        const allocator = std.testing.allocator;
        self.hello.deinit();
        self.quiet_peer.releaseSession(self.dialed) catch unreachable;
        self.dials.deinit(allocator);
        self.quiet_peer.deinit();
        self.server.deinit();
        self.client.deinit();
    }
};

test "a session under its floor is served at the soft limit while the one that filled the Host waits" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    {
        var rig: Rig = undefined;
        try rig.open(&limit);
        defer rig.close();

        try rig.server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expect(limit.refusesNew());
        // The quiet partner's hello is read, and its session opens.
        try rig.server.feed(rig.quiet, rig.hello.view());
        while (try rig.server.nextAction()) |_| {}
        try std.testing.expect(rig.quiet.sessionOpen());
        // The partner that filled the Host holds more than its floor.
        try std.testing.expect(limit.refusesNew());
        try std.testing.expectError(error.OutOfMemory, rig.call());
        try std.testing.expect(rig.flooded.sessionOpen());

        try rig.server.setMemoryLimits(fixture.roomy);
        try rig.server.releaseSession(rig.quiet);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a call from a session under its floor waits while it cannot fit under the hard limit, and is read once it can" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    {
        var rig: Rig = undefined;
        try rig.open(&limit);
        defer rig.close();
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        const prefix = stream_framing.renderPrefix(&prefix_buffer, rig.hello.bytes().len);
        const body = rig.hello.bytes();
        const cut = body.len / 2;

        // The hello arrives in pieces while the Host refuses new work and
        // has no room under its hard limit for a frame and its reply.
        const held = limit.allocated();
        try limit.setLimits(.{ .soft = held, .hard = held + 1024, .limit = held + 1024 + fixture.band });
        try rig.server.feedBytes(rig.quiet, prefix);
        try rig.server.feedBytes(rig.quiet, body[0..cut]);
        for (0..3) |_| try std.testing.expectError(error.OutOfMemory, rig.server.feedBytes(rig.quiet, body[cut..]));
        try std.testing.expect(!rig.quiet.sessionOpen() and !rig.quiet.sessionClosed());

        // With that room the same bytes are read, at the soft limit still.
        const roomier = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = held, .hard = roomier, .limit = roomier + fixture.band });
        try std.testing.expect(limit.refusesNew());
        try rig.server.feedBytes(rig.quiet, body[cut..]);
        while (try rig.server.nextAction()) |_| {}
        try std.testing.expect(rig.quiet.sessionOpen());

        try rig.server.setMemoryLimits(fixture.roomy);
        try rig.server.releaseSession(rig.quiet);
    }
    try std.testing.expectEqual(0, limit.allocated());
}
