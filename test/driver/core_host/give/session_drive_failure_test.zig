//! A Host drives one session's queued event in its pump, and serving that
//! event fails outside the retry set. Only that session ends, with the cause,
//! and its close reaches the embedder. The verb that ran the pump, a feed on
//! another session or a session release, succeeds, and every other session
//! stays open.
const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");
const host_pair = @import("../../../support/host_pair.zig");
const support_actors = @import("../../../support/actors.zig");
const capture = @import("../../../support/capture.zig");
const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const driver = glowcap.driver;
const Host = driver.core.Host;
const a = std.testing.allocator;

const frame_cap = 4096;

/// A serve step that refuses every event as a protocol violation the partner
/// committed, the way the Host's own serve policy refuses a frame that
/// passed receive validation.
fn refuseServe(_: ?*anyopaque, _: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
    return error.UnexpectedMessage;
}

/// A refusal the abort table gives no abort: a Host configuration failure
/// with no wire meaning.
fn refuseServeWithoutAbort(_: ?*anyopaque, _: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
    return error.MissingAdvertisedLocator;
}

/// A refusal in the retry set: the partner's outbound queue is full.
fn refuseServeUnderBackpressure(_: ?*anyopaque, _: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
    return error.OutboundBackpressure;
}

/// The same refusal after the Peer already projected its abort and closed, as
/// the engine's own step does for a protocol failure it meets.
fn projectAndRefuseServe(_: ?*anyopaque, served: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
    served.port.peer.emitFailure(error.UnexpectedMessage);
    return error.UnexpectedMessage;
}

/// The same after the Peer recorded a refusal the abort table gives no abort,
/// which leaves it recorded and not closed.
fn projectWithoutAbortAndRefuseServe(_: ?*anyopaque, served: *driver.core.Served, _: *engine.Event) driver.core.BeforeServeError!bool {
    served.port.peer.emitFailure(error.MissingAdvertisedLocator);
    return error.MissingAdvertisedLocator;
}

/// `session` holds `cause_name` as its cause, recorded once, with nothing
/// beside it.
fn expectCauseOnce(session: *const driver.core.HostSession, cause_name: []const u8, kind: ?model.AbortKind) !void {
    const cause = session.lastAbort() orelse return error.NoCauseRecorded;
    try std.testing.expectEqualStrings(cause_name, cause.error_name);
    try std.testing.expectEqual(kind, cause.kind);
    try std.testing.expect(cause.secondary_error_name.text == null);
    try std.testing.expectEqual(@as(u8, 0), cause.secondary_error_count);
}

/// A server with two partners, each holding a counter the server publishes on
/// its session.
const Fixture = struct {
    server: Host,
    client_a: Host,
    client_b: Host,
    pair_a: host_pair.Pair,
    pair_b: host_pair.Pair,
    counter_a: model.Reference,
    counter_b: model.Reference,

    fn init(f: *Fixture) !void {
        const options = Host.Options.init(.unchecked, frame_cap);
        f.server = test_host.init(a, @splat(0xe1), options);
        errdefer f.server.deinit();
        f.client_a = test_host.init(a, @splat(0xe2), options);
        errdefer f.client_a.deinit();
        f.client_b = test_host.init(a, @splat(0xe3), options);
        errdefer f.client_b.deinit();
        f.pair_a = try host_pair.openPair(&f.client_a, &f.server, "127.0.0.1:7801");
        f.pair_b = try host_pair.openPair(&f.client_b, &f.server, "127.0.0.1:7802");
        _ = try f.pair_a.b.served.publish(&f.server.vat, "counter", support_actors.Counter, .{});
        _ = try f.pair_b.b.served.publish(&f.server.vat, "counter", support_actors.Counter, .{});
        f.counter_a = try fetchRef(f.pair_a, "counter");
        f.counter_b = try fetchRef(f.pair_b, "counter");
    }

    /// Receive the second partner's call without serving it, refuse its
    /// serve, and leave its session in the dirty queue for the next pump.
    fn queueRefusedCall(f: *Fixture, refuse: driver.core.BeforeServeHook) !void {
        try f.client_b.tell(f.pair_b.a, f.counter_b, .{ .verb = "hit", .args = &.{} });
        var frame = (try f.pair_b.a.takeOutbound()) orelse return error.MissingDeliver;
        defer frame.deinit();
        try f.pair_b.b.served.port.peer.recvBorrowed(frame.view());
        f.pair_b.b.served.serve_options = .{ .before_serve = refuse };
        driver.core.testing.markDirty(&f.server, f.pair_b.b.peer_handle);
    }

    fn deinit(f: *Fixture) void {
        f.client_b.deinit();
        f.client_a.deinit();
        f.server.deinit();
    }

    /// Feed the partner every frame the refusing session queued, and return
    /// how many there were.
    fn deliverToPartner(f: *Fixture) !usize {
        var frames: usize = 0;
        while (try f.pair_b.b.takeOutbound()) |sent_value| {
            var sent = sent_value;
            defer sent.deinit();
            frames += 1;
            // tolerant: the partner refuses what follows an abort, and what
            // it took is asserted by the caller.
            f.client_b.feed(f.pair_b.a, sent.view()) catch {};
        }
        return frames;
    }

    /// The refusing session ended with its cause and its close reached the
    /// embedder. The other session stays open and answers a call, and the
    /// dirty queue drained.
    fn expectOnlyRefusingSessionEnded(f: *Fixture, cause_name: []const u8, kind: ?model.AbortKind) !void {
        try std.testing.expect(f.server.pending_flush.peek() == null);
        try std.testing.expect(f.pair_a.b.sessionOpen());
        try std.testing.expect(f.pair_a.b.lastAbort() == null);
        try std.testing.expect(f.pair_b.b.isTerminating());
        try expectCauseOnce(f.pair_b.b, cause_name, kind);

        var closed_b = false;
        while (try f.server.nextAction()) |action| switch (action) {
            .close => |peer_handle| {
                try std.testing.expectEqual(f.pair_b.b.peer_handle, peer_handle);
                closed_b = true;
            },
            else => {},
        };
        try std.testing.expect(closed_b);

        var reply = capture.CapturedInt{};
        const vow = try f.client_a.send(f.pair_a.a, f.counter_a, .{ .verb = "hit", .args = &.{} });
        try f.client_a.vowOn(vow, .{ .ctx = &reply, .func = capture.CapturedInt.record });
        try host_pair.pumpToQuiescence(&.{f.pair_a});
        _ = reply.value orelse return error.CallDidNotSettle;
    }
};

fn fetchRef(pair: host_pair.Pair, name: []const u8) !model.Reference {
    var fetched = capture.CapturedRef{};
    const vow = try pair.ah.fetch(pair.a, name);
    try pair.ah.vowOn(vow, .{ .ctx = &fetched, .func = capture.CapturedRef.record });
    try host_pair.pumpToQuiescence(&.{pair});
    return fetched.ref orelse error.FetchDidNotSettle;
}

test "core host: a session whose drive fails in a feed's pump ends alone and the feed succeeds" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.queueRefusedCall(refuseServe);

    try f.client_a.tell(f.pair_a.a, f.counter_a, .{ .verb = "hit", .args = &.{} });
    var frame = (try f.pair_a.a.takeOutbound()) orelse return error.MissingDeliver;
    defer frame.deinit();
    try f.server.feed(f.pair_a.b, frame.view());

    try f.expectOnlyRefusingSessionEnded("UnexpectedMessage", .protocol_error);
}

test "core host: a session whose drive fails in a session release's pump ends alone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var client_c = test_host.init(a, @splat(0xe4), Host.Options.init(.unchecked, frame_cap));
    defer client_c.deinit();
    const pair_c = try host_pair.openPair(&client_c, &f.server, "127.0.0.1:7803");
    try f.queueRefusedCall(refuseServe);

    try f.server.releaseSession(pair_c.b);

    try f.expectOnlyRefusingSessionEnded("UnexpectedMessage", .protocol_error);
}

test "core host: a drive failure the Peer already projected sends its partner one abort and keeps its cause once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.queueRefusedCall(projectAndRefuseServe);

    try f.client_a.tell(f.pair_a.a, f.counter_a, .{ .verb = "hit", .args = &.{} });
    var frame = (try f.pair_a.a.takeOutbound()) orelse return error.MissingDeliver;
    defer frame.deinit();
    try f.server.feed(f.pair_a.b, frame.view());

    try std.testing.expectEqual(@as(usize, 1), try f.deliverToPartner());
    const heard = f.pair_b.a.served.partnerAbort() orelse return error.NoAbortHeard;
    try std.testing.expectEqual(model.AbortKind.protocol_error, heard.kind);
    try f.expectOnlyRefusingSessionEnded("UnexpectedMessage", .protocol_error);
}

test "core host: a fed frame whose serve fails after the Peer projected keeps its cause once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.pair_b.b.served.serve_options = .{ .before_serve = projectAndRefuseServe };
    try f.client_b.tell(f.pair_b.a, f.counter_b, .{ .verb = "hit", .args = &.{} });
    var frame = (try f.pair_b.a.takeOutbound()) orelse return error.MissingDeliver;
    defer frame.deinit();

    try std.testing.expectError(error.UnexpectedMessage, f.server.feed(f.pair_b.b, frame.view()));

    try std.testing.expect(f.pair_b.b.sessionClosed());
    try expectCauseOnce(f.pair_b.b, "UnexpectedMessage", .protocol_error);
    try std.testing.expectEqual(@as(usize, 1), try f.deliverToPartner());
}

test "core host: an embedder's served event that fails after the Peer projected keeps its cause once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.client_b.tell(f.pair_b.a, f.counter_b, .{ .verb = "hit", .args = &.{} });
    var frame = (try f.pair_b.a.takeOutbound()) orelse return error.MissingDeliver;
    defer frame.deinit();
    try f.pair_b.b.served.port.peer.recvBorrowed(frame.view());
    var event = f.pair_b.b.served.port.peer.pollEvent() orelse return error.MissingEvent;
    defer event.deinit();
    f.pair_b.b.served.serve_options = .{ .before_serve = projectAndRefuseServe };

    try std.testing.expectError(error.UnexpectedMessage, f.server.serveEvent(f.pair_b.b, &event));

    try std.testing.expect(f.pair_b.b.sessionClosed());
    try expectCauseOnce(f.pair_b.b, "UnexpectedMessage", .protocol_error);
    try std.testing.expectEqual(@as(usize, 1), try f.deliverToPartner());
}

test "core host: a negotiating session whose fed serve fails without an abort ends closed and keeps its cause once" {
    var opts = Host.Options.init(.unchecked, frame_cap);
    // An onion acceptor with an upgraded profile holds its hello until the
    // initiator's arrives, so it serves that hello while still negotiating.
    opts.captp_version = .next;
    opts.codec = .capnp;
    var server = test_host.init(a, @splat(0xe5), opts);
    defer server.deinit();
    var client = test_host.init(a, @splat(0xe6), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    const service_id: [56]u8 = @splat('c');
    const onion: model.PeerLocator = .{
        .transport = model.transport.onion,
        .designator = &service_id,
        .hints = model.Hints.emptyFalse(),
    };
    try server.setAdvertisedLocator(onion);
    try client.ensureAdvertisedLocator("tcp");
    const accepted = try server.openAcceptedAdvertised(model.transport.onion);
    const dialed = try client.openDialedLocator(onion);
    var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
    defer hello.deinit();
    accepted.served.serve_options = .{ .before_serve = projectWithoutAbortAndRefuseServe };

    try std.testing.expectError(error.MissingAdvertisedLocator, server.feed(accepted, hello.view()));

    try std.testing.expect(accepted.sessionClosed());
    try expectCauseOnce(accepted, "MissingAdvertisedLocator", null);
    try std.testing.expect((try accepted.takeOutbound()) == null);
}

test "core host: a drive failure the abort table gives no abort ends its session and sends the partner nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.queueRefusedCall(refuseServeWithoutAbort);

    try f.client_a.tell(f.pair_a.a, f.counter_a, .{ .verb = "hit", .args = &.{} });
    var frame = (try f.pair_a.a.takeOutbound()) orelse return error.MissingDeliver;
    defer frame.deinit();
    try f.server.feed(f.pair_a.b, frame.view());

    _ = try f.deliverToPartner();
    try std.testing.expect(f.pair_b.a.served.partnerAbort() == null);
    try std.testing.expect(f.pair_b.a.sessionOpen());
    try f.expectOnlyRefusingSessionEnded("MissingAdvertisedLocator", null);
}

test "core host: condemning a session whose Peer closed without an abort sends the partner nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A fetch the partner never answers, whose break carries the close reason
    // the embedder sees.
    var fetched = capture.CapturedRef{};
    const vow = try f.server.fetch(f.pair_b.b, "counter");
    try f.server.vowOn(vow, .{ .ctx = &fetched, .func = capture.CapturedRef.record });
    while (try f.pair_b.b.takeOutbound()) |sent_value| {
        var sent = sent_value;
        sent.deinit();
    }
    f.pair_b.b.served.port.peer.closeSession();

    try driver.core.testing.condemn(&f.server, f.pair_b.b, .protocol_error, "condemned after close");

    try std.testing.expect(f.pair_b.b.isTerminating());
    try std.testing.expect(fetched.broken);
    try std.testing.expectEqualStrings("condemned after close", fetched.brokenReason());
    var closes: usize = 0;
    while (try f.server.nextAction()) |action| switch (action) {
        .close => |peer_handle| if (peer_handle == f.pair_b.b.peer_handle) {
            closes += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), closes);
    try std.testing.expectEqual(@as(usize, 0), try f.deliverToPartner());
    try std.testing.expect(f.pair_b.a.served.partnerAbort() == null);
}

test "core host: a drive refused under backpressure keeps its session open and in the encode queue for the next pump" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.queueRefusedCall(refuseServeUnderBackpressure);

    try std.testing.expectError(error.OutboundBackpressure, f.server.flushSession(f.pair_a.b));

    try std.testing.expect(f.pair_b.b.sessionOpen());
    try std.testing.expect(!f.pair_b.b.isTerminating());
    // Membership in the Host's encode-work queue, the dirty FIFO the next
    // pump drives.
    try std.testing.expect(f.pair_b.b.control.flush_pending);
    try std.testing.expect(f.pair_b.b.lastAbort() == null);
}

test "core host: a failure on a session already retired quietly keeps its cause, queues no abort, and is recorded beside it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Transport loss retires the session without an abort and leaves its
    // Peer open. The retired session cannot flush an abort from a later failure.
    try std.testing.expectEqual(driver.core.SessionEnd.clean, try f.server.transportClosed(f.pair_b.b, "transport lost", .ended, 0));
    try std.testing.expect(f.pair_b.b.isTerminating());
    try std.testing.expect(!f.pair_b.b.sessionClosed());
    f.pair_b.b.served.port.peer.recordFailure(error.PeerGone);

    driver.core.testing.endSession(&f.server, f.pair_b.b, error.MalformedMessage);

    try std.testing.expect(!f.pair_b.b.sessionClosed());
    try std.testing.expect(!f.pair_b.b.served.hasOutbound());
    try std.testing.expectEqual(@as(usize, 0), try f.deliverToPartner());
    const cause = f.pair_b.b.lastAbort() orelse return error.NoCauseRecorded;
    try std.testing.expectEqualStrings("PeerGone", cause.error_name);
    try std.testing.expectEqualStrings("MalformedMessage", cause.secondary_error_name.name() orelse return error.NoConsequenceRecorded);
}
