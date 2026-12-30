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
const sealed_pair = @import("../../support/sealed_pair.zig");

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

        // The floor charges tables and queued output, independently of the
        // shell and Peer objects a close would also release.
        const port = &rig.flooded.served.port;
        const held: u32 = @intCast(port.heldBytes() + port.peer.heldBytes());
        _ = try rig.client.send(rig.flooder, rig.widget, .{ .verb = "poke" });
        while (try rig.client.nextAction()) |_| {}
        var frame = (try rig.flooder.takeOutbound()).?;
        defer frame.deinit();
        try rig.server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try rig.server.setMemorySessionFloor(held - 1);
        try std.testing.expectError(error.OutOfMemory, rig.server.feed(rig.flooded, frame.view()));
        try rig.server.setMemorySessionFloor(held);
        try rig.server.feed(rig.flooded, frame.view());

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

test "a floor set while the Host holds a call offers that call again" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xd9);
    const seed_b: [32]u8 = @splat(0xda);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xdb, Host.Options.init(.unchecked, harness.frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xdc), Host.Options.init(.unchecked, harness.frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(pair.a, "nothing");
        while (try pair.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try read.appendSlice(allocator, frame.bytes());
        }

        // With no floor the Host keeps the call, which it did not begin
        // with room, until it is under its soft limit.
        try b.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try b.feedBytes(pair.b, read.items);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.room.input and !pair.b.wire.front_started);
        try std.testing.expect(!b.hasRunnableWork());

        // A floor the session is under has the Host offer the call again.
        try b.setMemorySessionFloor(1 << 30);
        try std.testing.expect(limit.refusesNew());
        try std.testing.expect(b.hasRunnableWork());
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(!pair.b.room.input);
        try std.testing.expect(pair.b.served.queuedOutboundBytes() != 0 or (try pair.b.takeOutbound()) != null);
        try b.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

/// The frames `host` has queued for `session`, as its transport would
/// write them.
fn takeStream(allocator: std.mem.Allocator, session: *driver.core.HostSession, into: *std.ArrayList(u8)) !void {
    while (try session.takeOutbound()) |taken| {
        var frame = taken;
        defer frame.deinit();
        try into.appendSlice(allocator, frame.bytes());
    }
}

test "a call from a session under its floor waits whole when the bytes behind it would not fit" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0xe1)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0xe2), @splat(0xe3), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        try server.setMemorySessionFloor(1 << 30);

        // Two calls arrive in one chunk.
        var chunk: std.ArrayList(u8) = .empty;
        defer chunk.deinit(allocator);
        var first: usize = 0;
        var first_body: usize = 0;
        for (0..2) |_| {
            _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
            while (try client.nextAction()) |_| {}
            while (try opened.pair.a.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
                try chunk.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, frame.bytes().len));
                try chunk.appendSlice(allocator, frame.bytes());
                if (first == 0) {
                    first = chunk.items.len;
                    first_body = frame.bytes().len;
                }
            }
        }
        try std.testing.expect(first != 0 and first < chunk.items.len);

        // The Host has room for the first call and its reply, and none for
        // the bytes behind it. It reads nothing, so its caller keeps them.
        const held = limit.allocated();
        const hard = held + Host.servingRoomFor(harness.frame_cap, first_body);
        try limit.setLimits(.{ .soft = held, .hard = hard, .limit = hard + fixture.band });
        try std.testing.expectError(error.OutOfMemory, server.feedBytes(opened.pair.b, chunk.items));
        try std.testing.expectEqual(held, limit.allocated());
        try std.testing.expect(opened.pair.b.sessionOpen());

        // A prefix from an earlier read stays put when reserving a
        // larger suffix leaves too little room to serve the call.
        const session = opened.pair.b;
        try chunk.appendNTimes(allocator, 0, 1024);
        const prefix = chunk.items[0 .. first - first_body];
        try server.feedBytes(session, prefix);
        const before = limit.allocated();
        try std.testing.expectError(error.OutOfMemory, server.feedBytes(session, chunk.items[prefix.len..]));
        try std.testing.expectEqualSlices(u8, prefix, session.feed_tail.bytes());
        try std.testing.expectEqual(before, limit.allocated());

        // Fed alone, the rest of the first call is read.
        try server.feedBytes(session, chunk.items[prefix.len..first]);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expect(opened.pair.b.served.queuedOutboundBytes() != 0 or (try opened.pair.b.takeOutbound()) != null);
        try server.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "calls in one chunk are not refused just under the soft limit" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0xd1)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0xd2), @splat(0xd3), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);

        // Many calls arrive in one chunk, more bytes than a drained tail
        // keeps room for.
        var chunk: std.ArrayList(u8) = .empty;
        defer chunk.deinit(allocator);
        var first: usize = 0;
        for (0..120) |_| {
            _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
            while (try client.nextAction()) |_| {}
            while (try opened.pair.a.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
                try chunk.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, frame.bytes().len));
                try chunk.appendSlice(allocator, frame.bytes());
                if (first == 0) first = chunk.items.len;
            }
        }
        try std.testing.expect(first != 0 and chunk.items.len - first > 4096);

        // Keeping room for the second call takes the Host to its soft
        // limit. The first call was offered with room, so it is read.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated() + 1));
        try std.testing.expect(!limit.refusesNew());
        try server.feedBytes(opened.pair.b, chunk.items);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expect(opened.pair.b.served.queuedOutboundBytes() != 0 or (try opened.pair.b.takeOutbound()) != null);
        try server.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a call the Host holds for a session under its floor is read at the next offer once it fits" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xe5);
    const seed_b: [32]u8 = @splat(0xe6);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xe7, Host.Options.init(.unchecked, harness.frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xe8), Host.Options.init(.unchecked, harness.frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(pair.a, "nothing");
        try takeStream(allocator, pair.a, &read);

        // The floor is what the session keeps for its partner. The Host
        // refuses new work and has no room under its hard limit for a
        // call, so it keeps the whole call it is fed.
        const port = &pair.b.served.port;
        const floor = port.heldBytes() + port.peer.heldBytes();
        try b.setMemorySessionFloor(@intCast(floor));
        const held = limit.allocated();
        try limit.setLimits(.{ .soft = held, .hard = held + 2048, .limit = held + 2048 + fixture.band });
        try b.feedBytes(pair.b, read.items);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.room.input and !pair.b.wire.front_started);
        // The call the session waits on does not count against its floor.
        try std.testing.expect(pair.b.inboundResumable());
        try std.testing.expectEqual(floor, port.heldBytes() + port.peer.heldBytes());
        // A blocked write on the same session shares the retry slot.
        // Making the write buffer cannot withdraw the held read.
        pair.b.bufferRefused(.write_buffer);
        try std.testing.expectEqual(1, b.memory_state.held);
        pair.b.bufferMade(.write_buffer);
        try std.testing.expect(pair.b.room.input and !pair.b.room.output);
        try std.testing.expectEqual(1, b.memory_state.held);

        // Offered again short of room, it is held again.
        try fixture.offerDue(&b, 1_000);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.room.input);
        try std.testing.expectEqual(0, pair.b.served.queuedOutboundBytes());

        // With room under the hard limit the next offer reads it, though
        // the Host still refuses new work.
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = held, .hard = fits, .limit = fits + fixture.band });
        try std.testing.expect(limit.refusesNew());
        try fixture.offerDue(&b, 2_000);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(!pair.b.room.input);
        try std.testing.expect(pair.b.served.queuedOutboundBytes() != 0 or (try pair.b.takeOutbound()) != null);
        try b.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a call the Host began with room, and could not copy at the hard limit, is read at the next offer once it can" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xe9);
    const seed_b: [32]u8 = @splat(0xea);
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var limit = try pressure.Allocator.init(failing.allocator(), fixture.roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xeb, Host.Options.init(.unchecked, harness.frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xec), Host.Options.init(.unchecked, harness.frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(pair.a, "nothing");
        try takeStream(allocator, pair.a, &read);
        const first = 2 + std.mem.readInt(u16, read.items[0..2], .big);

        // The Host begins the call with room. Its allocator then gives
        // nothing, as at the hard limit, though the call itself would fit.
        try b.feedBytes(pair.b, read.items[0..first]);
        try std.testing.expect(pair.b.wire.front_started);
        const held = limit.allocated();
        const hard = held + fixture.band - harness.frame_cap / 2;
        try limit.setLimits(.{ .soft = held, .hard = hard, .limit = hard + fixture.band });
        // The room to park in is taken first, and what follows it fails.
        failing.fail_index = failing.alloc_index + 1;
        b.feedBytes(pair.b, read.items[first..]) catch |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try fixture.drainResuming(&b, pair.b);
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(pair.b.sessionOpen() and pair.b.room.input);
        // It does not wait for the soft limit, which its own gathered
        // bytes keep the Host at.
        try std.testing.expect(limit.refusesNew());
        try fixture.offerDue(&b, 1_000);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(!pair.b.room.input);
        try std.testing.expect(pair.b.served.queuedOutboundBytes() != 0 or (try pair.b.takeOutbound()) != null);
        try b.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}
