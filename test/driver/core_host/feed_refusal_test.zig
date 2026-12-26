//! What a feed answers when it refuses, and what it leaves behind when the
//! frame it took ended the session.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");

const actors = glowcap.actors;
const driver = glowcap.driver;
const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;
const Host = driver.core.Host;

/// A thread the test names, so affinity is checked without spawning one.
const ScriptedThread = struct {
    id: u64,

    fn read(ctx: ?*anyopaque) u64 {
        const self: *const ScriptedThread = @ptrCast(@alignCast(ctx.?));
        return self.id;
    }
};

test "a misplaced feed is refused as misplaced, whatever state the session is in" {
    const State = enum { ended, pressured };
    for (std.enums.values(State)) |state| {
        errdefer std.debug.print("state={t}\n", .{state});
        var thread: ScriptedThread = .{ .id = 7 };
        var client = test_host.init(std.testing.allocator, @splat(0x61), Host.Options.init(.{ .checked = .{ .ctx = &thread, .read = ScriptedThread.read } }, harness.frame_cap));
        defer client.deinit();
        var server = test_host.init(std.testing.allocator, @splat(0x62), Host.Options.init(.unchecked, harness.frame_cap));
        defer server.deinit();
        const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7300");
        const session = pair.a;
        const refusal: anyerror = switch (state) {
            .ended => ended: {
                try std.testing.expectError(error.MalformedFrame, client.feedBytes(session, "1:\xff"));
                break :ended error.SessionCondemned;
            },
            .pressured => pressured: {
                _ = try client.fetch(session, "nothing");
                session.served.port.peer.outbound_budget = 1;
                break :pressured error.OutboundBackpressure;
            },
        };
        const shape = engine.frameShape(session.served.port.peer.inboundCodec()).?;
        try std.testing.expectError(refusal, client.feed(session, .{ .bytes = "x", .shape = shape }));
        try std.testing.expectError(refusal, client.feedBytes(session, "x"));
        {
            const hold = client.callback_latch.hold();
            defer hold.release();
            try std.testing.expectError(error.ReenteredHost, client.feed(session, .{ .bytes = "x", .shape = shape }));
            try std.testing.expectError(error.ReenteredHost, client.feedBytes(session, "x"));
            try std.testing.expectError(error.ReenteredHost, client.feedTransportPacket(session, "x"));
        }
        thread.id = 8;
        defer thread.id = 7;
        try std.testing.expectError(error.WrongThread, client.feed(session, .{ .bytes = "x", .shape = shape }));
        try std.testing.expectError(error.WrongThread, client.feedBytes(session, "x"));
        try std.testing.expectError(error.WrongThread, client.feedTransportPacket(session, "x"));
    }
}

test "a frame a feed refused ends the session with its own close" {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(std.testing.allocator, @splat(0x63), options);
    defer client.deinit();
    var server = test_host.init(std.testing.allocator, @splat(0x64), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7301");
    while (try client.nextAction()) |_| {}
    var broken: harness.CapturedString = .{};
    try client.vowOn(try client.fetch(pair.a, "nothing"), .{ .ctx = &broken, .func = harness.CapturedString.record });
    try std.testing.expectError(error.MalformedFrame, client.feedBytes(pair.a, "1:\xff"));
    // The calls it can no longer answer break in the feed, not at release.
    try std.testing.expect(pair.a.isTerminating() and broken.broken);
    var closes: usize = 0;
    var flushes: usize = 0;
    while (try client.nextAction()) |action| {
        closes += @intFromBool(action == .close);
        flushes += @intFromBool(action == .flush);
    }
    try std.testing.expectEqual(@as(usize, 1), closes);
    try std.testing.expectEqual(@as(usize, 1), flushes);
}

/// Refuses the first event it sees with an error the Host maps to "not taken".
fn refuseCapacity(_: ?*anyopaque, _: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
    return error.ProxyRecipientCapExceeded;
}

test "a capacity refusal behind a taken frame is no invitation to feed it again" {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(std.testing.allocator, @splat(0x6b), options);
    defer client.deinit();
    var server = test_host.init(std.testing.allocator, @splat(0x6c), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7305");
    while (try server.nextAction()) |_| {}
    _ = try client.fetch(pair.a, "nothing");
    var frame = (try pair.a.takeOutbound()) orelse return error.MissingFetch;
    defer frame.deinit();
    pair.b.served.serve_options.before_serve = refuseCapacity;
    try server.feed(pair.b, frame.view());
    try std.testing.expect(pair.b.isTerminating());
    try std.testing.expectEqualStrings("ProxyRecipientCapExceeded", pair.b.lastAbort().?.error_name);
    var closes: usize = 0;
    while (try server.nextAction()) |action| closes += @intFromBool(action == .close);
    try std.testing.expectEqual(@as(usize, 1), closes);
}

test "a frame that carried the partner's abort is served though the cleanup behind it is refused" {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(std.testing.allocator, @splat(0x65), options);
    defer client.deinit();
    var server = test_host.init(std.testing.allocator, @splat(0x66), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7302");
    try server.beginSessionClose(pair.b, .cancel, 0);
    while (try server.nextAction()) |_| {}
    var frame = (try pair.b.takeOutbound()) orelse return error.MissingAbort;
    defer frame.deinit();
    client.vat.tearing_down = true;
    const fed = client.feed(pair.a, frame.view());
    client.vat.tearing_down = false;
    try fed;
    try std.testing.expect(pair.a.isTerminating() and pair.a.served.partnerAbort() != null);
    try std.testing.expectEqualStrings("VatReleased", pair.a.lastAbort().?.error_name);
    try std.testing.expect(try client.transportClosed(pair.a, "gone", .ended, 0) != .session);
}

/// Fails its session's Peer closed on the first call, as an answer that cannot
/// be sent does, and counts the calls that ran.
const FailingFirst = struct {
    peer: *engine.Peer,
    calls: *usize,

    pub fn handle(self: *FailingFirst, _: *actors.Turn, _: actors.Delivery) !model.Argument {
        self.calls.* += 1;
        if (self.calls.* == 1) self.peer.failClosed(error.OutOfMemory);
        return .{ .void = {} };
    }
};

test "a call queued behind the one that failed its session never runs" {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(std.testing.allocator, @splat(0x67), options);
    defer client.deinit();
    var server = test_host.init(std.testing.allocator, @splat(0x68), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7303");
    var calls: usize = 0;
    const peer = pair.b.served.port.peer;
    _ = try pair.b.served.publish(&server.vat, "failing", FailingFirst, .{ .peer = peer, .calls = &calls });
    var fetched: harness.CapturedRef = .{};
    try client.vowOn(try client.fetch(pair.a, "failing"), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
    try harness.host_pair.shuttleUntilQuiet(&.{pair});
    for (0..2) |_| {
        try client.tell(pair.a, try fetched.require(), .{ .verb = "go", .args = &.{} });
        var frame = (try pair.a.takeOutbound()) orelse return error.MissingCall;
        defer frame.deinit();
        try peer.recvBorrowed(frame.view());
    }
    // tolerant: the test reads how many calls ran and what ended the session.
    pair.b.served.driveFed(&server.vat) catch {};
    try std.testing.expectEqual(@as(usize, 1), calls);
    while (try server.nextAction()) |_| {}
    try std.testing.expect(pair.b.isTerminating());
    try std.testing.expectEqualStrings("OutOfMemory", pair.b.lastAbort().?.error_name);
}

/// A lookup whose cancel hook asks for a top-level verb, while the Host may be
/// walking its sessions.
const Meddling = struct {
    host: *Host,
    refused: usize = 0,

    fn idle(_: *anyopaque) bool {
        return true;
    }

    fn start(_: *anyopaque, _: []const u8, _: Host.PublicationFetch) Host.PublicationLookup.Admission {
        return .unhandled;
    }

    fn cancel(ctx: *anyopaque, _: Host.PublicationLookup.Cancellation) void {
        const self: *Meddling = @ptrCast(@alignCast(ctx));
        self.host.refuseReentry() catch {
            self.refused += 1;
        };
    }
};

test "a lookup told that a session ended cannot reenter the Host" {
    const options = Host.Options.init(.unchecked, harness.frame_cap);
    for ([_]bool{ false, true }) |closing| {
        errdefer std.debug.print("closing={}\n", .{closing});
        var client = test_host.init(std.testing.allocator, @splat(0x69), options);
        defer client.deinit();
        var server = test_host.init(std.testing.allocator, @splat(0x6a), options);
        defer server.deinit();
        _ = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7304");
        var meddling: Meddling = .{ .host = &client };
        const lookup: Host.PublicationLookup = .{ .context = &meddling, .idle = Meddling.idle, .start = Meddling.start, .cancel = Meddling.cancel };
        try client.setPublicationLookup(&lookup);
        defer client.clearPublicationLookup(&lookup) catch unreachable;
        if (closing) {
            client.beginClose(.cancel, 0);
            try client.progressClose(0);
        } else driver.core.testing.condemnRemainingSessions(&client, error.VatReleased, "host failed");
        // One call for the session, and one for a Host that closes.
        try std.testing.expectEqual(@as(usize, if (closing) 2 else 1), meddling.refused);
    }
}
