//! When a questioner's answer release leaves the Host: it waits at the peer's
//! queue tail, rides ahead of the session's next message, and leaves alone
//! when a borrowed drain reaches idle or the embedder explicitly parks.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const driver = glowcap.driver;
const Host = driver.core.Host;
const pressure = glowcap.foundation.pressure;

const harness = @import("harness.zig");
const frame_cap = harness.frame_cap;
const ParkedDial = harness.ParkedDial;
const openWidgetPair = @import("vow/widget_pair.zig").open;

/// Pop every queued action without the park's flush, so a held release
/// stays held: the drain an embedder runs before it decides to park.
fn drainWithoutPark(host: *Host) !void {
    while (try host.takeAction()) |action| {
        defer host.freeAction(action);
        switch (action) {
            .flush, .settled, .failed, .resume_work => {},
            else => return error.UnexpectedAction,
        }
    }
}

const Kind = enum { gc_answer, deliver, listen };

/// Take the next frame, require `kind`, and return how many answers an
/// `op:gc-answers` names (null for the other kinds).
fn expectFrame(session: *driver.core.HostSession, kind: Kind) !?usize {
    var frame = (try session.takeOutbound()) orelse return error.MissingFrame;
    defer frame.deinit();
    const body = try codec.syrup.decodeBodyForProfile(.next, frame.view());
    switch (kind) {
        .gc_answer => {
            if (body != .gc_answer) return error.UnexpectedFrame;
            return try body.gc_answer.positions.len();
        },
        .deliver => if (body != .deliver) return error.UnexpectedFrame,
        .listen => if (body != .listen) return error.UnexpectedFrame,
    }
    return null;
}

test "core host: answer releases ride the next message or leave at the park" {
    const allocator = std.testing.allocator;
    var options = Host.Options.init(.unchecked, frame_cap);
    options.captp_version = .next;
    options.features = model.FeatureSet.full().forCaptpVersion(.next);
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var client = test_host.init(failing.allocator(), @as([32]u8, @splat(0x61)), options);
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x62)), options);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const opened = try openWidgetPair(allocator, &client, &server, &dials);
    const session = opened.pair.a;
    const peer = session.served.port.peer;
    const baseline_answers = peer.session_state.outbound_answers.len();

    // A settled call releases its answer inside the feed that settled it.
    const first = try client.send(session, opened.widget, .{ .verb = "poke", .args = &.{} });
    var captured = harness.CapturedString{};
    try client.vowOn(first, .{ .ctx = &captured, .func = harness.CapturedString.record });
    var rounds: usize = 0;
    while (captured.len == 0 and !captured.broken) : (rounds += 1) {
        if (rounds == 16) return error.CallDidNotSettle;
        _ = try harness.shuttleAll(&.{opened.pair});
        try drainWithoutPark(&client);
        try drainWithoutPark(&server);
    }
    try std.testing.expectEqual(@as(usize, 0), client.vows.count());
    // Released, but held: no frame leaves and the answer row stays until it does.
    try std.testing.expect(peer.holdsAnswerReleases());
    try std.testing.expect((try session.takeOutbound()) == null);
    try std.testing.expectEqual(baseline_answers + 1, peer.session_state.outbound_answers.len());

    // The next message carries it, ahead of itself.
    const second = try client.send(session, opened.widget, .{ .verb = "poke", .args = &.{} });
    try std.testing.expectEqual(@as(?usize, 1), try expectFrame(session, .gc_answer));
    try std.testing.expectEqual(@as(?usize, null), try expectFrame(session, .deliver));
    try std.testing.expect((try session.takeOutbound()) == null);
    try std.testing.expectEqual(baseline_answers + 1, peer.session_state.outbound_answers.len());
    try drainWithoutPark(&client);

    // The park sends a held release alone.
    try client.vowRelease(second);
    try std.testing.expect(peer.holdsAnswerReleases());
    try std.testing.expect((try session.takeOutbound()) == null);
    try drainWithoutPark(&client);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, client.nextAction());
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(1, client.held_releases.count());
    try std.testing.expect(try client.flushHeldReleases());
    try std.testing.expect(!try client.flushHeldReleases());
    try std.testing.expectEqual(@as(?usize, 1), try expectFrame(session, .gc_answer));
    try std.testing.expect((try session.takeOutbound()) == null);
    try std.testing.expectEqual(baseline_answers, peer.session_state.outbound_answers.len());
    try drainWithoutPark(&client);

    // If a later frame runs out of space, the writer must be able to
    // drain the completed frame before it retries the rest.
    var pending: [33]@TypeOf(first) = undefined;
    for (&pending) |*id| {
        id.* = try client.send(session, opened.widget, .{ .verb = "poke", .args = &.{} });
        _ = try expectFrame(session, .deliver);
    }
    for (pending) |id| try client.vowRelease(id);
    try drainWithoutPark(&client);
    failing.fail_index = failing.alloc_index + 1;
    try std.testing.expectError(error.OutOfMemory, client.nextAction());
    try std.testing.expectEqual(baseline_answers + 1, peer.session_state.outbound_answers.len());
    try std.testing.expectEqual(session.peer_handle, (try client.nextAction()).?.flush);
    try std.testing.expectEqual(@as(?usize, 32), try expectFrame(session, .gc_answer));
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(session.peer_handle, (try client.nextAction()).?.flush);
    try std.testing.expectEqual(@as(?usize, 1), try expectFrame(session, .gc_answer));
    try std.testing.expectEqual(baseline_answers, peer.session_state.outbound_answers.len());
    try std.testing.expect(try client.nextAction() == null);

    // Releasing the session before the next park retires its work too.
    const third = try client.send(session, opened.widget, .{ .verb = "poke", .args = &.{} });
    try client.vowRelease(third);
    try std.testing.expectEqual(1, client.held_releases.count());
    try client.releaseSession(session);
    try std.testing.expectEqual(0, client.held_releases.count());
    try std.testing.expect(!try client.flushHeldReleases());
}

/// A byte-fed application drives only the actions its Host gives it.
/// No test shuttle may flush a release on the application's behalf.
const Writer = struct {
    from: *driver.core.HostSession,
    to: *driver.core.HostSession,
    writing: bool = false,

    fn transfer(self: *Writer) !bool {
        var moved = false;
        for (0..1024) |_| {
            if (!self.writing) {
                const action = try self.from.host.nextAction() orelse return moved;
                switch (action) {
                    .resume_work => continue,
                    .flush => |handle| try std.testing.expectEqual(self.from.peer_handle, handle),
                    else => return error.UnexpectedAction,
                }
                self.writing = true;
            }
            // Retain this wake until the reader has drained its replies.
            if (self.to.outboundPressured()) return moved;
            if (try self.from.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try self.to.host.feed(self.to, frame.view());
                moved = true;
            } else {
                self.writing = false;
                self.from.resumeAtDrain();
            }
        }
        return error.DrainDidNotStop;
    }
};

test "a byte-fed caller can go idle after a burst without leaving answers at its partner" {
    const limits = try Host.memoryLimitsUnder(1024 * 1024, frame_cap);
    for ([_]model.CaptpVersion{ .v1_0, .next }) |version| {
        for ([_]model.CodecId{ .syrup, .capnp }) |codec_id| {
            for ([_]usize{ 1, 64 }) |quantum| {
                var options = Host.Options.init(.unchecked, frame_cap);
                options.captp_version = version;
                options.features = model.FeatureSet.full().forCaptpVersion(version);
                options.codec = codec_id;
                options.host_work_quantum = quantum;
                const caller = try pressure.Heap.create(std.testing.allocator, .one_thread);
                defer caller.destroy();
                const partner = try pressure.Heap.create(std.testing.allocator, .one_thread);
                defer partner.destroy();
                var a = try pressure.Allocator.init(caller.allocator(), limits);
                var b = try pressure.Allocator.init(partner.allocator(), limits);
                try burstThenIdle(&a, &b, options);
                try std.testing.expectEqual(0, a.allocated());
                try std.testing.expectEqual(0, b.allocated());
            }
        }
    }
}

fn burstThenIdle(a: *pressure.Allocator, b: *pressure.Allocator, options: Host.Options) !void {
    const allocator = std.testing.allocator;
    var client = try Host.initLimited(a, @splat(0x61), @splat(0x71), options);
    defer client.deinit();
    var server = try Host.initLimited(b, @splat(0x62), @splat(0x72), options);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const opened = try openWidgetPair(allocator, &client, &server, &dials);
    const pair = opened.pair;
    const remote = &pair.b.served.port.peer.session_state.inbound_answers;
    const initial = remote.len();
    var requests = Writer{ .from = pair.a, .to = pair.b };
    var replies = Writer{ .from = pair.b, .to = pair.a };

    // Exercise both sides of the 32-position frame boundary. The last
    // single call must also release cleanly after the largest burst.
    var answers: [65]harness.CapturedString = undefined;
    for ([_]usize{ 1, 32, 65, 1 }) |n| {
        for (answers[0..n]) |*answer| {
            if (pair.a.outboundPressured()) {
                _ = try requests.transfer();
                _ = try replies.transfer();
            }
            answer.* = .{};
            const id = try client.send(pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
            try client.vowOn(id, .{ .ctx = answer, .func = harness.CapturedString.record });
        }
        for (0..16) |_| {
            const sent = try requests.transfer();
            if (!try replies.transfer() and !sent) break;
        } else return error.PairDidNotStop;
        for (answers[0..n]) |*answer| try std.testing.expectEqualStrings("poked over fed bytes", answer.buf[0..answer.len]);
        try std.testing.expectEqual(0, client.vows.count());
        try std.testing.expectEqual(initial, remote.len());
        try harness.host_pair.expectAgreement(pair);
    }
}

test "session accounting: a long suffix of unwritten releases costs no owed frame" {
    const Fixture = @import("pending_fixture.zig").Fixture;
    var f: Fixture = undefined;
    try f.init(0x66, "127.0.0.1:7943");
    defer f.deinit();
    const session = f.pair.a;
    const peer = session.served.port.peer;
    // Buffer one owed fetch, then releases. The two counts differ only
    // in whether the writer already flushed the fetch.
    _ = try f.host.fetch(session, "widget");
    var fetch = (try session.takeOutbound()) orelse return error.MissingFrame;
    defer fetch.deinit();
    for (0..512) |_| {
        try peer.pushEncodedFromPending(.{ .gc_export = .{ .positions = &.{1}, .deltas = &.{1} } });
        var frame = (try session.takeOutbound()) orelse return error.MissingFrame;
        frame.deinit();
    }
    try std.testing.expect(session.transportVerdict(.write_failed, 512, &.{}).end == .transport);
    try std.testing.expect(session.transportVerdict(.write_failed, 513, &.{}).end == .transport_discarded);
}
