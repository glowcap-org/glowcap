//! Session selection when a memory wait expires. The Host weighs output
//! left in the queue throughout the wait against each session's holdings.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const fixture = @import("memory_limit_fixture.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const pressure = glowcap.foundation.pressure;
const model = glowcap.ocapn.model;
const widget_pair = @import("vow/widget_pair.zig");
const openWidgetPair = widget_pair.open;
/// How long these Hosts wait on refused input before ending a session, the default.
const patience_ms: i64 = driver.core.transport_close_ms;

fn options() Host.Options {
    var set = Host.Options.init(.unchecked, harness.frame_cap);
    set.captp_version = .next;
    set.features = model.FeatureSet.full().forCaptpVersion(.next);
    return set;
}

/// Keep the first frame the Host refused. With a moving limit each
/// call starts one byte under soft until an answer table cannot grow.
fn fillToRefusal(opened: widget_pair.Opened, moving: ?*pressure.Allocator) !glowcap.foundation.Frame {
    const pair = opened.pair;
    for (0..4096) |_| {
        _ = try pair.ah.send(pair.a, opened.widget, .{ .verb = "poke" });
        while (try pair.ah.nextAction()) |_| {}
        var call = (try pair.a.takeOutbound()) orelse return error.MissingCall;
        errdefer call.deinit();
        if (moving) |limit| try limit.setLimits(fixture.refusingFrom(limit.allocated() + 1));
        pair.bh.feed(pair.b, call.view()) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            return call;
        };
        try answerUnread(pair.bh, pair.b);
        call.deinit();
    }
    return error.NoCallRefused;
}

/// Feed `calls` calls from the client to the server and take nothing the
/// server answers, so the server's session holds every answer.
fn flood(client: *Host, server: *Host, opened: widget_pair.Opened, calls: usize) !void {
    for (0..calls) |_| {
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        while (try client.nextAction()) |_| {}
        while (try opened.pair.a.takeOutbound()) |taken| {
            var call = taken;
            defer call.deinit();
            try server.feed(opened.pair.b, call.view());
        }
    }
}

/// Write `server`'s answers to a partner that never reads them, so the
/// session keeps a row for each.
fn answerUnread(server: *Host, session: *driver.core.HostSession) !void {
    while (try server.nextAction()) |_| {}
    while (try session.takeOutbound()) |taken| {
        var answer = taken;
        answer.deinit();
    }
}

test "the bytes a session is measured to hold grow as the allocator's count does" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x94)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x95), @splat(0x96), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);

        const counted = limit.allocated();
        const measured = Host.sessionHeldBytes(opened.pair.b);
        try flood(&client, &server, opened, 60);
        const counted_growth = limit.allocated() - counted;
        const measured_growth = Host.sessionHeldBytes(opened.pair.b) - measured;
        try std.testing.expect(counted_growth > 16 * 1024);
        // Within a quarter either way: tables are measured at capacity and
        // queued output at its charge.
        try std.testing.expect(measured_growth >= counted_growth - counted_growth / 4);
        try std.testing.expect(measured_growth <= counted_growth + counted_growth / 4);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a Host whose memory stays held ends the flooded session and no other" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x98), @splat(0x99), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);

        // A second partner opens beside the first and has sent only its hello.
        var quiet_peer = test_host.init(allocator, @as([32]u8, @splat(0x9a)), options());
        defer quiet_peer.deinit();
        const quiet = try harness.publishAndOpenAccepted(&server, "tcp", "127.0.0.1:7311", &.{});
        try quiet_peer.ensureAdvertisedLocator("tcp");
        const dialed = try quiet_peer.openDialedLocator(harness.tcpLocator("127.0.0.1:7311"));
        defer quiet_peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();
        // A third is refused beside it.
        var late_peer = test_host.init(allocator, @as([32]u8, @splat(0x9b)), options());
        defer late_peer.deinit();
        const late = try harness.publishAndOpenAccepted(&server, "tcp", "127.0.0.1:7312", &.{});
        try late_peer.ensureAdvertisedLocator("tcp");
        const late_dialed = try late_peer.openDialedLocator(harness.tcpLocator("127.0.0.1:7312"));
        defer late_peer.releaseSession(late_dialed) catch unreachable;
        var late_hello = (try late_dialed.takeOutbound()) orelse return error.MissingHello;
        defer late_hello.deinit();

        // The first partner's calls fill the server, which then refuses.
        try flood(&client, &server, opened, 60);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(Host.sessionHeldBytes(opened.pair.b) > Host.sessionHeldBytes(quiet));
        const held = limit.allocated();
        try server.setMemoryLimits(fixture.refusingFrom(held));

        // The quiet partner's hello is refused, and offered again as a pump
        // would. However often it is offered, a drain ends nothing until
        // that whole wait has passed on the clock the Host is given.
        var now_ms: i64 = 1_000;
        for (0..40) |_| {
            try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
            try std.testing.expectError(error.OutOfMemory, server.feed(late, late_hello.view()));
            _ = server.progressMemory(now_ms);
        }
        _ = server.progressMemory(now_ms + patience_ms - 1);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(!server.hasRunnableWork());
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expectEqual(held, limit.allocated());

        // When the wait runs out, with nothing offered again, the next
        // drain ends the session that holds the most, and what it held
        // comes back.
        now_ms += patience_ms;
        _ = server.progressMemory(now_ms);
        try std.testing.expect(server.hasRunnableWork());
        // Its embedder is told to write what is left and to close.
        var flushes: usize = 0;
        var closes: usize = 0;
        while (try server.nextAction()) |action| switch (action) {
            .flush => |handle| flushes += @intFromBool(handle == opened.pair.b.peer_handle),
            .close => |handle| closes += @intFromBool(handle == opened.pair.b.peer_handle),
            else => {},
        };
        try std.testing.expect(flushes >= 1);
        try std.testing.expectEqual(1, closes);
        try std.testing.expect(opened.pair.b.sessionClosed());
        try std.testing.expectEqualStrings("OutOfMemory", opened.pair.b.lastAbort().?.error_name);
        // Its partner is told why, in the last frame it is sent.
        var told = false;
        while (try opened.pair.b.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            told = std.mem.find(u8, frame.bytes(), "session ended to give memory back") != null;
        }
        try std.testing.expect(told);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(limit.allocated() < held);

        // While the Host still refuses and the ended session is not yet
        // released, a second wait that runs out ends no one.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
        try std.testing.expectError(error.OutOfMemory, server.feed(late, late_hello.view()));
        _ = server.progressMemory(now_ms);
        now_ms += patience_ms;
        _ = server.progressMemory(now_ms);
        try std.testing.expect(server.hasRunnableWork());
        while (try server.nextAction()) |_| {}
        try std.testing.expect(!quiet.sessionClosed() and !late.sessionClosed());
        // Once it is released, the third partner's next refusal starts a
        // new wait, though it had waited that long before.
        try server.releaseSession(opened.pair.b);
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(late, late_hello.view()));
        _ = server.progressMemory(now_ms);
        _ = server.progressMemory(now_ms + patience_ms - 1);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(!quiet.sessionClosed() and !late.sessionClosed());
        try server.setMemoryLimits(fixture.refusingFrom(held));

        // The quiet partner was never ended, and its hello is read now.
        try server.feed(quiet, hello.view());
        try std.testing.expect(quiet.sessionOpen());

        // With the ended session released, a later wait that runs out ends
        // one of the two that are left.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(late, late_hello.view()));
        now_ms += 10 * patience_ms;
        _ = server.progressMemory(now_ms);
        _ = server.progressMemory(now_ms + patience_ms);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(quiet.sessionClosed() != late.sessionClosed());
        try server.setMemoryLimits(fixture.roomy);
        try server.releaseSession(late);
        try server.releaseSession(quiet);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a Host waits on a session that ended holding the most before it ends another" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x98), @splat(0x99), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        var quiet_peer = test_host.init(allocator, @as([32]u8, @splat(0x9a)), options());
        defer quiet_peer.deinit();
        const quiet = try harness.publishAndOpenAccepted(&server, "tcp", "127.0.0.1:7311", &.{});
        try quiet_peer.ensureAdvertisedLocator("tcp");
        const dialed = try quiet_peer.openDialedLocator(harness.tcpLocator("127.0.0.1:7311"));
        defer quiet_peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();

        // The flooded session ends by its partner's own fault, a second
        // hello, and its embedder has not released it yet.
        try flood(&client, &server, opened, 60);
        while (try server.nextAction()) |_| {}
        // tolerant: the fault ends the session however the feed reports it, and the close is asserted below.
        server.feed(opened.pair.b, hello.view()) catch {};
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionClosed());
        try std.testing.expect(Host.sessionHeldBytes(opened.pair.b) > Host.sessionHeldBytes(quiet));

        // The quiet partner's wait runs out while the Host still refuses.
        // What the Host waits for is that release, so it ends no one.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
        _ = server.progressMemory(0);
        _ = server.progressMemory(patience_ms);
        try std.testing.expect(server.hasRunnableWork());
        while (try server.nextAction()) |_| {}
        try std.testing.expect(!quiet.sessionClosed());
        // It measures again at the next wait, so a session that grows past
        // the ended one can still be ended.
        try std.testing.expectEqual(0, server.memoryStanding().counts.sessions_ended);
        try server.setMemoryLimits(fixture.roomy);
        try server.releaseSession(quiet);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a call whose rows do not fit below the hard limit waits with its session open, and is read when they fit" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x98), @splat(0x99), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);

        // Each call is offered with the Host just under its soft limit, so
        // it starts as work with room. The table of unread answers doubles
        // as it fills, and one doubling is larger than the room a frame has.
        var refused = try fillToRefusal(opened, &limit);
        defer refused.deinit();

        // Nothing of the call was recorded. The Host refuses new work while
        // the doubling does not fit, though it is under its soft limit.
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expect(limit.allocated() < limit.limitsNow().?.soft);
        try std.testing.expect(server.memoryStanding().refusing);
        const held = limit.allocated();
        // The call waits as any refused input does, and offered again short
        // of room it is refused again with nothing kept.
        try std.testing.expectEqual(patience_ms, server.progressMemory(1_000));
        try std.testing.expectError(error.OutOfMemory, server.feed(opened.pair.b, refused.view()));
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expectEqual(held, limit.allocated());

        // With room, the same bytes are read whole and the Host refuses
        // nothing.
        try server.setMemoryLimits(fixture.roomy);
        try server.feed(opened.pair.b, refused.view());
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expect(!server.memoryStanding().refusing);
        // The wait that was measured runs out with nothing waiting, and
        // ends no one.
        _ = server.progressMemory(1_000 + patience_ms);
        while (try server.nextAction()) |_| {}
        try std.testing.expectEqual(-1, server.progressMemory(1_000 + patience_ms));
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expectEqual(@as(u64, 0), server.memoryStanding().counts.sessions_ended);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a call whose rows never fit ends the session that holds the most when the wait runs out" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x98), @splat(0x99), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);

        var refused = try fillToRefusal(opened, &limit);
        defer refused.deinit();

        try std.testing.expectEqual(patience_ms, server.progressMemory(1_000));
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        var closes: usize = 0;
        while (try server.nextAction()) |action| switch (action) {
            .close => |handle| closes += @intFromBool(handle == opened.pair.b.peer_handle),
            else => {},
        };
        try std.testing.expectEqual(1, closes);
        try std.testing.expect(!opened.pair.b.sessionOpen());
        try std.testing.expectEqual(@as(u64, 1), server.memoryStanding().counts.sessions_ended);
        // Its partner is told why, in the last frame it is sent.
        var told = false;
        while (try opened.pair.b.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            told = std.mem.find(u8, frame.bytes(), "session ended to give memory back") != null;
        }
        try std.testing.expect(told);
        while (try server.nextAction()) |_| {}
        try server.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "memory selection distinguishes an undrained queue from a larger one that refilled" {
    for (std.enums.values(Drain)) |drain| try expectSelection(drain);
}

const Drain = enum { stalled, partial, blocked_before, blocked_during, shortfall };

fn expectSelection(drain: Drain) !void {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    var first = test_host.init(allocator, @as([32]u8, @splat(0xa1)), options());
    defer first.deinit();
    var second = test_host.init(allocator, @as([32]u8, @splat(0xa2)), options());
    defer second.deinit();
    var server = try Host.initLimited(&limit, @splat(0xa3), @splat(0xa4), options());
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const stalled = (try harness.openPair(allocator, &first, &server, "127.0.0.1:7411", &dials)).b;
    const moving = (try harness.openPair(allocator, &second, &server, "127.0.0.1:7412", &dials)).b;
    const name: [2560]u8 = @splat('s');
    _ = try server.fetch(stalled, name[0..1024]);
    _ = try server.fetch(stalled, name[0..1024]);
    _ = try server.fetch(moving, &name);
    while (try server.nextAction()) |_| {}

    try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
    moving.bufferRefused(.read_buffer);
    if (drain == .blocked_before) stalled.bufferRefused(.write_buffer);
    try std.testing.expect(server.progressMemory(0) > 0);
    if (drain == .blocked_during) stalled.bufferRefused(.write_buffer);
    if (drain == .blocked_before or drain == .blocked_during) stalled.bufferMade(.write_buffer);

    // Queue a replacement before taking the first frame, so even the
    // queue that makes progress is never empty during the wait.
    _ = try server.fetch(moving, &name);
    while (try server.nextAction()) |_| {}
    var taken = (try moving.takeOutbound()).?;
    taken.deinit();
    if (drain == .partial) {
        var part = (try stalled.takeOutbound()).?;
        part.deinit();
    }
    const old = stalled.served.port.peer.encodedOutboundBytes();
    const smaller = Host.sessionHeldBytes(stalled);
    const larger = Host.sessionHeldBytes(moving);
    try std.testing.expect(larger > smaller);
    try std.testing.expectEqual(drain == .partial, larger - smaller >= old);
    try std.testing.expect(moving.served.port.peer.encodedOutboundBytes() > old);
    // The old bytes either cover the refusal exactly or fall one byte short.
    const need = if (drain == .shortfall) old + 1 else old;
    try server.setMemoryLimits(fixture.refusingFrom(limit.allocated() - (need - 1)));
    try std.testing.expectEqual(need, limit.refusal().bytes);
    try std.testing.expectEqual(0, server.progressMemory(patience_ms));
    while (try server.nextAction()) |_| {}
    const favor_stall = drain == .stalled;
    try std.testing.expect(if (favor_stall) stalled.sessionClosed() else moving.sessionClosed());
    try std.testing.expect(if (favor_stall) moving.sessionOpen() else stalled.sessionOpen());
}

test "memory selection spares pending work only when another close leaves room to reconnect" {
    for (std.enums.values(Relief)) |mode| try expectRelief(mode);
}

const Relief = enum { pipeline, reply, enough, gap, floor, hard, retry, early, refill, falling, even, raised, unobserved };

fn expectRelief(mode: Relief) !void {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    var first = test_host.init(allocator, @splat(0xc1), options());
    defer first.deinit();
    var second = test_host.init(allocator, @splat(0xc2), options());
    defer second.deinit();
    var server = try Host.initLimited(&limit, @splat(0xc3), @splat(0xc4), options());
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer dials.deinit(allocator);
    // Another user of the same allocator can give room back during a wait.
    var other: ?[]u8 = if (mode == .refill) try limit.allocator().alloc(u8, fixture.band) else null;
    defer if (other) |block| limit.allocator().free(block);
    const a = try openWidgetPair(allocator, &first, &server, &dials);
    const b = try openWidgetPair(allocator, &second, &server, &dials);
    const busy = a.pair.b;
    const quiet = b.pair.b;
    var deferred = harness.PendingDeferral{};
    if (mode == .reply) _ = try deferred.open(allocator, &first, &server, a.pair, &dials);
    try retainAnswers(&first, &server, a);
    try retainAnswers(&second, &server, b);
    var result = harness.CapturedRef{};
    if (mode == .pipeline) {
        // The partner parked its call on an unanswered question. The
        // Host has made no request of its own on this session.
        const state = &busy.served.port.peer.session_state;
        try state.recordRecv(.{ .deliver = .{
            .target = .{ .near = model.NearRef.object(0) },
            .args = &.{},
            .answer = .from(101),
            .resolve_me_desc = .{ .far = model.FarRef.object(101) },
        } });
        try state.enqueuePipelinedCall(.from(101), .{ .deliver = .{
            .target = .{ .promise = .{ .answer_position = .from(101) } },
            .args = &.{},
        } });
        try std.testing.expect(state.queued_call_bytes != 0 and busy.pendingOperations() == 0);
    } else if (mode == .reply) {
        try std.testing.expectEqual(1, busy.pendingOperations());
        try std.testing.expectEqual(1, busy.pending_replies);
    } else {
        // The Host sent a fetch. Its request has left the output queue.
        _ = try a.pair.a.served.publish(&first.vat, "pending", harness.Widget, .{});
        try server.vowOn(try server.fetch(busy, "pending"), .{ .ctx = &result, .func = harness.CapturedRef.record });
        try std.testing.expect(try harness.shuttle(a.pair));
        while (try server.nextAction()) |_| {}
        try std.testing.expect(busy.pendingOperations() != 0);
    }
    try std.testing.expectEqual(0, quiet.pendingOperations());
    const held = Host.sessionHeldBytes(quiet);
    const gap = Host.sessionHeldBytes(busy) - held;
    try std.testing.expect(gap > 0 and gap + 1 <= held / 2);
    const need = if (mode == .gap) gap else gap + 1;
    const floor = held - need + @as(usize, @intFromBool(mode == .floor));
    try server.setMemorySessionFloor(@intCast(floor));
    try server.setMemoryLimits(fixture.refusingFrom(limit.allocated() - (need - 1)));
    if (mode == .hard) {
        // A hard refusal survives even after the scratch allocation goes.
        const fill = try limit.allocator().alloc(u8, fixture.band - (need - 1));
        try std.testing.expectError(error.OutOfMemory, limit.allocator().alloc(u8, 1));
        limit.allocator().free(fill);
    }
    busy.bufferRefused(.read_buffer);
    try std.testing.expectEqual(patience_ms, server.progressMemory(0));
    try expireWait(&server, 0);
    const spare = switch (mode) {
        .pipeline, .reply, .gap, .floor, .hard => false,
        .enough, .retry, .early, .refill, .falling, .even, .raised, .unobserved => true,
    };
    try std.testing.expectEqual(spare, quiet.sessionClosed());
    try std.testing.expectEqual(!spare, busy.sessionClosed());
    if (mode == .reply) {
        try server.releaseSession(busy);
        try std.testing.expectError(error.AlreadySettled, server.resolverFulfill(deferred.resolver, .{ .void = {} }));
    }
    if (!spare) return;
    try std.testing.expect(busy.pendingOperations() != 0);
    try server.releaseSession(quiet);
    try std.testing.expect(!limit.refusesNew());
    try second.releaseSession(b.pair.a);
    // The clock may or may not have seen room between sessions.
    if (mode != .retry and mode != .unobserved) _ = server.progressMemory(patience_ms);
    const restored = try openWidgetPair(allocator, &second, &server, &dials);
    if (other) |block| {
        // Fill the original limit again. Keep the refused frame and
        // retry it before patience expires, with neither session lost.
        var held_call = try fillToRefusal(restored, null);
        defer held_call.deinit();
        try std.testing.expect(limit.refusesNew());
        try std.testing.expectEqual(patience_ms, server.progressMemory(patience_ms));
        limit.allocator().free(block);
        other = null;
        try server.feed(restored.pair.b, held_call.view());
        try answerUnread(&server, restored.pair.b);
        try std.testing.expectEqual(-1, server.progressMemory(2 * patience_ms));
        while (try server.nextAction()) |_| {}
        try std.testing.expect(busy.sessionOpen() and restored.pair.b.sessionOpen());
        try std.testing.expectEqual(1, server.memoryStanding().counts.sessions_ended);
        return;
    }
    // The new handshake and widget lookup fit under the original limit.
    // Rebuild without backpressure, then recreate the same shortage.
    try server.setMemoryLimits(fixture.roomy);
    try retainAnswers(&second, &server, restored);
    try std.testing.expectEqual(held, Host.sessionHeldBytes(restored.pair.b));
    const soft = limit.allocated() - (need - 1);
    try server.setMemoryLimits(fixture.refusingFrom(if (mode == .raised) soft - need else soft));
    const again = 2 * patience_ms - @as(i64, @intFromBool(mode != .enough));
    // Under renewed pressure, giving back exactly the difference between
    // the two sessions leaves no gain. One byte more should save the fetch.
    const drop = switch (mode) {
        .falling, .unobserved => gap + 1,
        .even => gap,
        else => 0,
    };
    const returning = try limit.allocator().alloc(u8, drop);
    busy.bufferRefused(.read_buffer);
    const wait = server.progressMemory(again);
    limit.allocator().free(returning);
    try std.testing.expectEqual(patience_ms, wait);
    if (mode == .raised) try server.setMemoryLimits(fixture.refusingFrom(soft));
    try expireWait(&server, again);
    const saved = mode == .enough or mode == .falling;
    try std.testing.expectEqual(saved, restored.pair.b.sessionClosed());
    try std.testing.expectEqual(saved, busy.sessionOpen());
    if (saved) {
        try server.releaseSession(restored.pair.b);
        try std.testing.expect(!limit.refusesNew());
        try harness.shuttleUntilQuiet(&.{a.pair});
        _ = try result.require();
    }
}

fn retainAnswers(client: *Host, server: *Host, opened: widget_pair.Opened) !void {
    for (0..60) |_| {
        try flood(client, server, opened, 1);
        try answerUnread(server, opened.pair.b);
    }
}

fn expireWait(server: *Host, now: i64) !void {
    try std.testing.expectEqual(0, server.progressMemory(now + patience_ms));
    while (try server.nextAction()) |_| {}
}

test "an expired allocation follows its waiter through selection even with a newer wait" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |winner_waited| {
        var limit = try pressure.Allocator.init(allocator, fixture.roomy);
        var server = try Host.initLimited(&limit, @splat(0xa3), @splat(0xa4), options());
        defer server.deinit();
        const largest = try harness.publishAndOpenAccepted(&server, "tcp", "127.0.0.1:7411", &.{});
        const earlier = try server.openAcceptedAdvertised("tcp");
        const later = try server.openAcceptedAdvertised("tcp");
        // One session holds more transport input than the others.
        largest.transport_input_bytes = 512;
        while (try server.nextAction()) |_| {}
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated() + fixture.band));
        try std.testing.expectError(error.OutOfMemory, limit.allocator().alloc(u8, 2 * fixture.band + 1));
        try server.setMemoryPatience(10);
        (if (winner_waited) largest else earlier).bufferRefused(.read_buffer);
        later.bufferRefused(.write_buffer);
        try std.testing.expectEqual(10, server.progressMemory(0));
        later.bufferRefused(.read_buffer);
        try std.testing.expectEqual(0, server.progressMemory(10));
        try std.testing.expectEqual(later.peer_handle, (try server.nextAction()).?.flush);
        try std.testing.expect((try server.nextAction()).? == .resume_work);
        // The last offer succeeds. Finding the old wait now requires
        // wrapping past the writer, whose new read must keep its place.
        const retry = driver.core.memory_retry_ms;
        try std.testing.expectEqual(retry, server.progressMemory(10));
        later.bufferMade(.write_buffer);
        try std.testing.expectEqual(0, server.progressMemory(10 + retry));
        while (try server.nextAction()) |_| {}
        try std.testing.expect(largest.sessionClosed());
        try std.testing.expectEqual(!winner_waited, limit.refusesNew());
        try std.testing.expectEqual(.since, later.room.wait.read_buffer);
    }
}
