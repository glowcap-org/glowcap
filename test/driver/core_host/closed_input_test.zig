//! Input behind the end of a session. A session that ends while the Host
//! dispatches a chunk takes nothing more from it: the rest is dropped unread,
//! the feed succeeds, and neither the dropped bytes nor the interrupted drive
//! is a failure of the session (`session/stream_feed.zig`).

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const sealed_pair = @import("../../support/sealed_pair.zig");
const capture = @import("../../support/capture.zig");
const harness = @import("harness.zig");

const actors = glowcap.actors;
const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const stream_framing = glowcap.foundation.stream_framing;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const allocator = std.testing.allocator;

/// What follows the frame that ends the session, in the same chunk.
const behind = [_][]const u8{ "", "3:abc", "0:", "1:\xff", "9:ab", "x", "99999999:" };

/// Cancels its own session from inside a call.
const Canceller = struct {
    host: *Host,
    session: *HostSession,

    pub fn handle(self: *Canceller, _: *actors.Turn, _: actors.Delivery) !model.Argument {
        try self.host.beginSessionClose(self.session, .cancel, 0);
        return .{ .void = {} };
    }
};

/// `session` ended by something that is no failure of its own.
fn expectCleanEnd(host: *Host, session: *HostSession) !void {
    try std.testing.expect(session.lifecyclePhase().condemned());
    try std.testing.expect(!session.owesInput());
    try std.testing.expectError(error.SessionCondemned, session.resumeFeed());
    try std.testing.expectError(error.SessionCondemned, host.feedBytes(session, "3:abc"));
    try std.testing.expectError(error.SessionCondemned, host.feedTransportPacket(session, "3:abc"));
    try std.testing.expectError(error.SessionCondemned, host.feed(session, .{ .bytes = "abc", .shape = .byte }));
    if (session.lastAbort()) |recorded| {
        std.debug.print("recorded {s}\n", .{recorded.error_name});
        return error.RecordedAFailure;
    }
    try std.testing.expectEqual(driver.core.SessionEnd.clean, try host.transportClosed(session, "transport gone", .ended, 0));
}

fn appendFramed(stream: *std.ArrayList(u8), bytes: []const u8) !void {
    var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
    try stream.appendSlice(allocator, stream_framing.renderPrefix(&prefix, bytes.len));
    try stream.appendSlice(allocator, bytes);
}

/// Every frame `session` has queued, as a byte stream carries it.
fn takeStream(session: *HostSession, stream: *std.ArrayList(u8)) !void {
    while (try session.takeOutbound()) |taken| {
        var frame = taken;
        defer frame.deinit();
        try appendFramed(stream, frame.bytes());
    }
}

const End = enum { partner_abort, cancelled_in_call };

/// Queues more turns than one drive may run, then cancels its session.
const Flood = struct {
    canceller: Canceller,
    sink: actors.Ref,

    pub fn handle(self: *Flood, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        for (0..4) |_| try turn.tell(self.sink, .{ .verb = "poke", .args = &.{} });
        return self.canceller.handle(turn, msg);
    }
};

test "a drive that fails after the call cancelled its session is no failure of the feed" {
    var options = Host.Options.init(.unchecked, harness.frame_cap);
    var client = test_host.init(allocator, @splat(0x67), options);
    defer client.deinit();
    options.local_turn_budget = 1;
    var server = test_host.init(allocator, @splat(0x68), options);
    defer server.deinit();
    const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7294");
    const sink = try server.vat.spawn(harness.Widget, .{});
    _ = try pair.b.served.publish(&server.vat, "flood", Flood, .{ .sink = sink, .canceller = .{ .host = &server, .session = pair.b } });
    var fetched = capture.CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "flood"), .{ .ctx = &fetched, .func = capture.CapturedRef.record });
    try harness.host_pair.shuttleUntilQuiet(&.{pair});
    try client.tell(pair.a, try fetched.require(), .{ .verb = "flood", .args = &.{} });
    var frame = (try pair.a.takeOutbound()) orelse return error.MissingCall;
    defer frame.deinit();
    try server.feed(pair.b, frame.view());
    try std.testing.expect(pair.b.isTerminating());
    try std.testing.expectEqual(driver.core.SessionEnd.clean, try server.transportClosed(pair.b, "transport gone", .ended, 0));
    try std.testing.expectEqualStrings("LocalTurnLimitExceeded", pair.b.lastAbort().?.error_name);
}

test "a chunk drops what follows the frame that ended its session" {
    for (std.enums.values(End)) |end| for (behind) |rest| for ([_]bool{ false, true }) |split| {
        errdefer std.debug.print("end={t} rest={s} split={}\n", .{ end, rest, split });
        const options = Host.Options.init(.unchecked, harness.frame_cap);
        var client = test_host.init(allocator, @splat(0x61), options);
        defer client.deinit();
        var server = test_host.init(allocator, @splat(0x62), options);
        defer server.deinit();
        const pair = try harness.host_pair.openPair(&client, &server, "127.0.0.1:7291");
        _ = try pair.b.served.publish(&server.vat, "canceller", Canceller, .{ .host = &server, .session = pair.b });
        var fetched = capture.CapturedRef{};
        try client.vowOn(try client.fetch(pair.a, "canceller"), .{ .ctx = &fetched, .func = capture.CapturedRef.record });
        try harness.host_pair.shuttleUntilQuiet(&.{pair});
        switch (end) {
            .partner_abort => {
                try client.beginSessionClose(pair.a, .cancel, 0);
                while (try client.nextAction()) |_| {}
            },
            .cancelled_in_call => try client.tell(pair.a, try fetched.require(), .{ .verb = "cancel", .args = &.{} }),
        }
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(allocator);
        try takeStream(pair.a, &stream);
        try stream.appendSlice(allocator, rest);
        // Split, the first frame completes from the tail and not in place.
        const cut: usize = if (split) 5 else 0;
        try server.feedBytes(pair.b, stream.items[0..cut]);
        try server.feedBytes(pair.b, stream.items[cut..]);
        try expectCleanEnd(&server, pair.b);
    };
}

test "a sealed chunk drops the records that follow the one that ended its session" {
    for (std.enums.values(End)) |end| for (behind) |rest| {
        errdefer std.debug.print("end={t} rest={s}\n", .{ end, rest });
        const seed_a: [32]u8 = @splat(0x63);
        const seed_b: [32]u8 = @splat(0x64);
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
        switch (end) {
            .partner_abort => {
                try a.beginSessionClose(pair.a, .cancel, 0);
                while (try a.nextAction()) |_| {}
            },
            .cancelled_in_call => try a.tell(pair.a, try fetched.require(), .{ .verb = "cancel", .args = &.{} }),
        }
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(allocator);
        while (try pair.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try wire.appendSlice(allocator, frame.bytes());
        }
        if (rest.len != 0) try pair.a.sealed.?.sealBytes(allocator, &wire, rest);
        // And a record no key opens, which the channel would refuse.
        try pair.a.sealed.?.sealBytes(allocator, &wire, "x");
        wire.items[wire.items.len - 1] ^= 0xff;
        try b.feedBytes(pair.b, wire.items);
        try expectCleanEnd(&b, pair.b);
    };
}

test "a duplicate session the Host drops at its hello records no failure" {
    const Delivery = enum { frame, stream, packet };
    for (std.enums.values(Delivery)) |delivery| for (behind) |rest| {
        errdefer std.debug.print("delivery={t} rest={s}\n", .{ delivery, rest });
        const options = Host.Options.init(.unchecked, harness.frame_cap);
        var host = test_host.init(allocator, @splat(0x65), options);
        defer host.deinit();
        var peer = test_host.init(allocator, @splat(0x66), options);
        defer peer.deinit();
        const transport = if (delivery == .packet) "webrtc" else "tcp";
        // A message-framed transport names a key and not an address.
        const keyed = harness.keyedDesignator(@splat(0x65));
        const designator: []const u8 = if (delivery == .packet) &keyed else "127.0.0.1:7292";
        const first = try harness.publishAndOpenAccepted(&host, transport, designator, &.{});
        const second = try host.openAcceptedAdvertised(transport);
        try peer.ensureAdvertisedLocator(transport);
        const dialed = try peer.openDialedLocator(.{ .transport = transport, .designator = designator, .hints = model.Hints.emptyFalse() });
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();
        for ([_]*HostSession{ first, second }) |session| switch (delivery) {
            .frame => try host.feed(session, hello.view()),
            .packet => try host.feedTransportPacket(session, hello.bytes()),
            .stream => {
                var stream: std.ArrayList(u8) = .empty;
                defer stream.deinit(allocator);
                try appendFramed(&stream, hello.bytes());
                if (session == second) try stream.appendSlice(allocator, rest);
                try host.feedBytes(session, stream.items);
            },
        };
        try std.testing.expect(!first.isTerminating() and second.isTerminating());
        try expectCleanEnd(&host, second);
        if (delivery != .stream) break;
    };
}
