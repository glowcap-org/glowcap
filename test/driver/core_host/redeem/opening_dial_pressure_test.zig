//! Overlap and admission limits while opening dials hold public waiters.

const std = @import("std");
const glowcap = @import("glowcap");
const fixtures = @import("opening_dial_test.zig");
const harness = @import("../harness.zig");
const test_host = @import("../../../support/core_host.zig");
const pressure_support = @import("../../../support/pressure.zig");
const capture = @import("../../../support/capture.zig");
const FailingOnce = @import("../../../support/failing_once.zig").FailingOnce;

const tcp = glowcap.ocapn.model.transport.tcp;
const iroh = glowcap.ocapn.model.transport.iroh;
const address = "127.0.0.1:7123";

test "core host: opening dial: retiring either overlap preserves the other target owner" {
    const allocator = std.testing.allocator;
    const model = glowcap.ocapn.model;
    const server_key = harness.keyedDesignator(@as([32]u8, @splat(0x88)));
    const locator = model.PeerLocator.hintless(iroh, &server_key);
    const route = try model.uri.writePeer(allocator, locator);
    defer allocator.free(route);
    const via = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = route } }};

    for ([_]bool{ false, true }) |retire_newest| {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x87)), harness.nextRouteOptions());
        defer client.deinit();
        const first = try fixtures.openDial(&client, iroh, .{ .peer = locator, .swissnum = "widget" });
        const second = try fixtures.openDial(&client, iroh, .{
            .peer = .{ .transport = model.transport.id, .designator = &server_key, .hints = .{ .entries = &via } },
            .swissnum = "widget",
        });
        try std.testing.expectEqual(second.session, client.dialedSessionFor(iroh, &server_key).?);

        try client.ensureAdvertisedLocator("tcp");
        const unrelated = try client.openDialedLocator(harness.tcpLocator("127.0.0.1:7822"));
        try client.releaseSession(unrelated);
        try std.testing.expectEqual(@as(usize, 1), client.dial_targets.predecessors.count());

        try client.releaseSession(if (retire_newest) second.session else first.session);
        const survivor = if (retire_newest) first.session else second.session;
        try std.testing.expectEqual(survivor, client.dialedSessionFor(iroh, &server_key).?);
        try std.testing.expectEqual(@as(usize, 0), client.dial_targets.predecessors.count());
        try std.testing.expect(client.dial_targets.predecessors.capacity() > 0);
    }
}

test "core host: opening dial: a concrete enliven finds its ticket beneath another route opening" {
    const allocator = std.testing.allocator;
    const model = glowcap.ocapn.model;
    var client = test_host.init(allocator, @splat(0x87), harness.nextRouteOptions());
    defer client.deinit();
    const key = harness.keyedDesignator(@as([32]u8, @splat(0x88)));
    const locator = model.PeerLocator.hintless(iroh, &key);
    const route = try model.uri.writePeer(allocator, locator);
    defer allocator.free(route);
    const via = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = route } }};
    const concrete = try fixtures.stageDial(&client, .{ .peer = locator, .swissnum = "first" });
    const identity = try fixtures.stageDial(&client, .{
        .peer = .{ .transport = model.transport.id, .designator = &key, .hints = .{ .entries = &via } },
        .swissnum = "second",
    });
    _ = (try client.openPendingDial(concrete.ticket, 0)) orelse return error.MissingPendingDial;
    _ = (try client.openPendingDial(identity.ticket, 0)) orelse return error.MissingPendingDial;
    _ = try client.enlivenSelectOrDial(.{ .peer = locator, .swissnum = "third" });
    try std.testing.expectEqual(@as(usize, 2), client.pending_enlivens.get(concrete.ticket).?.waiters.len());
    try std.testing.expectEqual(@as(usize, 1), client.pending_enlivens.get(identity.ticket).?.waiters.len());
    while (try client.nextAction()) |action| if (action == .dial) return error.UnexpectedDial;
}

test "core host: opening dial: retiring either dial keeps the other indexed" {
    for ([_]bool{ false, true }) |retire_newer| {
        var client = fixtures.newHost(std.testing.allocator, 0x82);
        defer client.deinit();
        const key = harness.keyedDesignator(@as([32]u8, @splat(0x83)));
        const ref: glowcap.ocapn.model.SturdyRef = .{ .peer = .hintless(iroh, &key), .swissnum = "widget" };
        try client.ensureAdvertisedLocator(iroh);
        const first = try fixtures.stageDial(&client, ref);
        const app = try client.openDialedLocator(ref.peer);
        const route = (try client.openPendingDial(first.ticket, 0)) orelse return error.MissingPendingDial;
        try client.releaseSession(if (retire_newer) route else app);
        const survivor = if (retire_newer) app else route;
        try std.testing.expectEqual(survivor, client.dialedSessionFor(iroh, &key) orelse return error.MissingPendingDial);
        if (retire_newer) {
            try client.dialFailed(first.ticket, 0, .peer_unreachable, "route ended");
            try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(ref));
        }
        try client.releaseSession(survivor);
        try std.testing.expect(client.dialedSessionFor(iroh, &key) == null);
    }
}

test "core host: opening dial: a verified open predecessor can serve a concrete fetch" {
    const allocator = std.testing.allocator;
    const model = glowcap.ocapn.model;
    const client_seed: [32]u8 = @splat(0x89);
    const server_seed: [32]u8 = @splat(0x8a);
    var client = test_host.init(allocator, client_seed, harness.nextRouteOptions());
    defer client.deinit();
    var server = test_host.init(allocator, server_seed, harness.nextRouteOptions());
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const client_key = harness.keyedDesignator(client_seed);
    const server_key = harness.keyedDesignator(server_seed);
    const locator = model.PeerLocator.hintless(iroh, &server_key);
    try server.setAdvertisedLocator(harness.tcpLocator(address));
    try server.retainAdvertisedLocator(locator);
    const accepted = try server.openAcceptedAdvertised(iroh);
    _ = try accepted.served.publish(&server.vat, "widget", harness.Widget, .{});
    try client.ensureAdvertisedLocator(iroh);
    const app = try client.openDialedLocator(locator);
    const route = try model.uri.writePeer(allocator, locator);
    defer allocator.free(route);
    const via = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = route } }};
    const identity = try fixtures.stageDial(&client, .{
        .peer = .{ .transport = model.transport.id, .designator = &server_key, .hints = .{ .entries = &via } },
        .swissnum = "other",
    });
    const newer = (try client.openPendingDial(identity.ticket, 0)) orelse return error.MissingPendingDial;

    try client.bindVerifiedChannelKey(app, &server_key);
    try server.bindVerifiedChannelKey(accepted, &client_key);
    const pair = harness.Pair{ .ah = &client, .a = app, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(app.sessionOpen());
    try std.testing.expectEqual(newer, client.dialedSessionFor(iroh, &server_key).?);
    try std.testing.expectEqualStrings(address, (try client.partnerIdentity(app)).designator);

    const fetched = try client.enlivenCapability(allocator, .{ .peer = locator, .swissnum = "widget" });
    defer fetched.deinit();
    try std.testing.expectEqual(app.peer_handle, fetched.fetchPeer().?);
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(fetched.result() == .ready);
}

test "core host: opening dial: session admission leaves the locator catalog intact" {
    var client = fixtures.newHost(std.testing.allocator, 0x70);
    defer client.deinit();
    try client.setSessionLimits(null, null, null, null, 1);
    _ = try harness.publishAndOpenAccepted(&client, tcp, address, &.{});
    try client.removeAdvertisedLocator(tcp);
    const key = harness.keyedDesignator(@as([32]u8, @splat(0x71)));
    const dial = try fixtures.stageDial(&client, .{ .peer = .hintless(iroh, &key), .swissnum = "one" });
    try std.testing.expectError(error.SessionLimitReached, client.openPendingDial(dial.ticket, 0));
    try std.testing.expect(client.acceptableLocator() == null);
    try std.testing.expect(client.advertisedLocator(iroh) == null);
}

test "core host: opening dial: session operation pressure settles parked recipients" {
    const allocator = std.testing.allocator;
    var client = fixtures.newHost(allocator, 0x72);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x73);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    const first = try fixtures.openDial(&client, tcp, ref);
    const joined = try client.enlivenCapability(allocator, ref);
    defer joined.deinit();
    const pair = harness.Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    const previous = first.session.control.pending_operations;
    first.session.control.pending_operations = std.math.maxInt(u24);
    defer first.session.control.pending_operations = previous;
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    try std.testing.expect(joined.result() == .failed);
    try std.testing.expectEqualStrings("SessionOperationLimitReached", joined.result().failed.message);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
}

test "core host: opening dial: outbound drain resumes adopted waiters" {
    const allocator = std.testing.allocator;
    var client = fixtures.newHost(allocator, 0x76);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x77);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    _ = try accepted.served.publish(&server.vat, "one", harness.Widget, .{});
    const first = try fixtures.openDial(&client, tcp, ref);
    const joined = try client.enlivenCapability(allocator, ref);
    defer joined.deinit();
    const detached = try client.enlivenCapability(allocator, ref);
    var detached_live = true;
    defer if (detached_live) detached.deinit();
    const pair = harness.Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    // Consume the waterline with an already committed request. Adopting the
    // dial may park its new fetch but cannot change admission for its callers.
    const other_name: [1500]u8 = @splat('x');
    _ = try client.fetch(first.session, &other_name);
    const bytes = first.session.served.queuedOutboundBytes();
    try std.testing.expect(bytes > 1000);
    first.session.served.port.peer.outbound_budget = bytes;
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    try std.testing.expectEqual(@as(usize, 3), client.pending_enliven_count);
    try std.testing.expect(joined.result() == .pending);
    try std.testing.expectEqual(first.session.peer_handle, joined.fetchPeer().?);

    detached.deinit();
    detached_live = false;
    try std.testing.expectEqual(@as(usize, 2), client.pending_enliven_count);
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(joined.result() == .ready);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_sessions.count());
}

test "core host: opening dial: a waiter refused at the waterline resumes when the charge falls with no frame to take" {
    const allocator = std.testing.allocator;
    var client = fixtures.newHost(allocator, 0x78);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x79);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    _ = try accepted.served.publish(&server.vat, "one", harness.Widget, .{});
    const first = try fixtures.openDial(&client, tcp, ref);
    const joined = try client.enlivenCapability(allocator, ref);
    defer joined.deinit();
    const pair = harness.Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    // The session holds a charge and no encoded frame, so no outbound drain
    // will ever report the relief.
    const held = try pressure_support.hold(first.session.served.port.peer);
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    _ = try harness.drainActions(allocator, &.{&client}, &dials);
    try std.testing.expect(first.session.flow.enliven == .pressured);
    try std.testing.expect(!first.session.served.hasOutbound());

    held.release();
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(joined.result() == .ready);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_sessions.count());
}

test "core host: a session ended for memory settles its calls, waiters, and turns while the shortage lasts, and says nothing" {
    const allocator = std.testing.allocator;
    var failing: FailingOnce = .init(allocator, std.math.maxInt(usize));
    failing.lasting = true;
    var client = fixtures.newHost(failing.allocator(), 0x7a);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x7b);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    _ = try accepted.served.publish(&server.vat, "one", harness.Widget, .{});
    const first = try fixtures.openDial(&client, tcp, ref);
    const session = first.session;
    const joined = try client.enlivenCapability(allocator, ref);
    defer joined.deinit();
    const pair = harness.Pair{ .ah = &client, .a = session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    // A call the partner never hears, a turn not yet run, and two parked waiters.
    var call_broken = false;
    try client.vowOn(try client.fetch(session, "one"), .{ .ctx = &call_broken, .func = capture.captureBroken });
    while (try session.takeOutbound()) |taken| {
        var frame = taken;
        frame.deinit();
    }
    const held = try pressure_support.hold(session.served.port.peer);
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, session));
    _ = try harness.drainActions(allocator, &.{&client}, &dials);
    try std.testing.expect(session.flow.enliven == .pressured);
    var turn_broken = false;
    const actor = try client.vat.spawn(harness.Widget, .{});
    const queued = try session.served.port.send(&client.vat, actor, .{ .verb = "poke" });
    try client.vat.on(queued, .{ .ctx = &turn_broken, .func = capture.captureBroken });

    failing.fail_index = failing.alloc_index;
    glowcap.driver.core.testing.endSession(&client, session, error.OutOfMemory);
    try std.testing.expect(call_broken and turn_broken);
    try std.testing.expect(joined.result() == .failed);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
    try std.testing.expect(session.isTerminating() and session.control.ingress_cancelled);
    const cause = session.lastAbort().?;
    try std.testing.expectEqualStrings("OutOfMemory", cause.error_name);
    try std.testing.expectEqual(@as(?[]const u8, null), cause.secondary_error_name.name());
    failing.fail_index = std.math.maxInt(usize);
    held.release();

    // The partner gets no frame and no abort, only the end of the stream.
    try std.testing.expect(!session.served.hasOutbound());
    var closes: usize = 0;
    while (try client.nextAction()) |action| closes += @intFromBool(action == .close);
    try std.testing.expectEqual(@as(usize, 1), closes);
    try std.testing.expect(accepted.sessionOpen());
    try std.testing.expectEqual(@import("glowcap").driver.core.SessionEnd.clean, try server.transportClosed(accepted, "stream ended", .ended, 0));
    try std.testing.expect(accepted.served.partnerAbort() == null);
    try std.testing.expect(accepted.lastAbort() == null);
}

test "core host: opening dial: one session pass serves every parked waiter" {
    const allocator = std.testing.allocator;
    var options = glowcap.driver.core.Host.Options.init(.unchecked, harness.frame_cap);
    options.host_work_quantum = 1;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x7c)), options);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x7d);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    _ = try accepted.served.publish(&server.vat, "one", harness.Widget, .{});
    const first = try fixtures.openDial(&client, tcp, ref);
    const joined = try client.enlivenCapability(allocator, ref);
    defer joined.deinit();
    const also = try client.enlivenCapability(allocator, ref);
    defer also.deinit();
    const pair = harness.Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expectEqual(@as(usize, 3), client.pending_enliven_count);

    // The verb's pump has one session pass, and the waterline admits all three.
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_sessions.count());
}

test "core host: opening dial: backpressured waiters retain their transport close reason" {
    const allocator = std.testing.allocator;
    var client = fixtures.newHost(allocator, 0x76);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x77);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    const first = try fixtures.openDial(&client, tcp, ref);
    const joined = try client.enlivenCapability(allocator, ref);
    defer joined.deinit();
    const pair = harness.Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    const other_name: [1500]u8 = @splat('x');
    _ = try client.fetch(first.session, &other_name);
    const bytes = first.session.served.queuedOutboundBytes();
    first.session.served.port.peer.outbound_budget = bytes;
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    try std.testing.expectEqual(@as(usize, 2), client.pending_enliven_count);

    // The fetch that fills the queue is discarded with the session.
    try std.testing.expectEqual(@import("glowcap").driver.core.SessionEnd.session, try client.transportClosed(first.session, "relay disconnected", .ended, 0));
    try std.testing.expect(joined.result() == .failed);
    try std.testing.expectEqualStrings("relay disconnected", joined.result().failed.message);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
}

test "core host: opening dial: a parking allocation refusal leaves the last ticket available" {
    const last = std.math.maxInt(u64) - 1;
    for (0..128) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var client = fixtures.newHost(failing.allocator(), 0x74);
        defer client.deinit();
        client.node.actions.next_ticket = last;
        const ref = harness.tcpSturdyref(address, "one");
        failing.fail_index = failing.alloc_index + offset;
        _ = client.enlivenSelectOrDial(ref) catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(u64, last), client.node.actions.next_ticket);
            try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
            try std.testing.expectEqual(@as(u64, last), (try fixtures.stageDial(&client, ref)).ticket);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(offset > 0);
        return;
    }
    return error.AllocationSweepIncomplete;
}

test "core host: opening dial: releasing the first waiter preserves the remaining order" {
    var client = fixtures.newHost(std.testing.allocator, 0x72);
    defer client.deinit();
    const first = try fixtures.stageDial(&client, harness.tcpSturdyref(address, "a"));
    const second = try client.enlivenSelectOrDial(harness.tcpSturdyref(address, "b"));
    const third = try client.enlivenSelectOrDial(harness.tcpSturdyref(address, "c"));

    try client.vowRelease(first.vow);
    try client.dialFailed(first.ticket, 0, .peer_unreachable, "gone");
    for ([_]u64{ second, third }) |expected| {
        const action = (try client.nextAction()) orelse return error.MissingFailure;
        try std.testing.expect(action == .failed);
        try std.testing.expectEqual(expected, action.failed.vow_id);
    }
    try std.testing.expect((try client.nextAction()) == null);
}

test "core host: opening dial: settled waiters keep their vow index warm only within its steady bound" {
    var client = fixtures.newHost(std.testing.allocator, 0x7e);
    defer client.deinit();
    for ([_]usize{ 3, 300 }) |waiters| {
        const first = try fixtures.stageDial(&client, harness.tcpSturdyref(address, "a"));
        for (1..waiters) |_| _ = try client.enlivenSelectOrDial(harness.tcpSturdyref(address, "a"));
        try std.testing.expectEqual(waiters, client.pending_enliven_vows.count());
        try client.dialFailed(first.ticket, 0, .peer_unreachable, "gone");
        while (try client.nextAction()) |_| {}
        try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_vows.count());
        // A few waiters leave one warm allocation. A burst returns its peak.
        if (waiters == 3)
            try std.testing.expect(client.pending_enliven_vows.capacity() > 0)
        else
            try std.testing.expectEqual(@as(u32, 0), client.pending_enliven_vows.capacity());
    }
}

test "core host: opening dial: detached callers leave cancellation capacity for their routes" {
    var client = fixtures.newHost(std.testing.allocator, 0x7a);
    defer client.deinit();
    const dials = 32;
    for (0..dials) |index| {
        var endpoint_buf: [32]u8 = undefined;
        const endpoint = try std.mem.print(&endpoint_buf, "127.0.0.1:{d}", .{8000 + index});
        const dial = try fixtures.stageDial(&client, harness.tcpSturdyref(endpoint, "publication"));
        try client.vowRelease(dial.vow);
    }
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, dials), client.node.pendingDialCount());
    try std.testing.expect(client.actions.list.capacity - client.actions.liveLen() >= dials);
    client.beginClose(.cancel, 0);
    for (0..dials) |_| {
        const action = (try client.nextAction()) orelse return error.MissingCancellation;
        try std.testing.expect(action == .cancel_dial);
        try client.dialCancelled(action.cancel_dial.ticket, action.cancel_dial.route_index);
    }
    try std.testing.expectEqual(@as(usize, 0), client.node.pendingDialCount());
}

test "core host: opening dial: separately prepared dial plans get distinct committed tickets" {
    var client = fixtures.newHost(std.testing.allocator, 0x75);
    defer client.deinit();
    var first = try client.node.prepareDialLocator(.hintless(tcp, "127.0.0.1:7123"));
    defer first.deinit();
    var second = try client.node.prepareDialLocator(.hintless(tcp, "127.0.0.1:7124"));
    defer second.deinit();
    const one = (try first.commit()).pending;
    const two = (try second.commit()).pending;
    try std.testing.expect(one != two);
    try std.testing.expectEqualStrings("127.0.0.1:7123", client.pendingDial(one, 0).?.locator.designator);
    try std.testing.expectEqualStrings("127.0.0.1:7124", client.pendingDial(two, 0).?.locator.designator);
}

test "core host: opening an issued route encodes its hello without driving other Node work" {
    var client = fixtures.newHost(std.testing.allocator, 0x75);
    defer client.deinit();
    const opening = try fixtures.stageDial(&client, harness.tcpSturdyref("127.0.0.1:7131", "widget"));
    const unrelated = try client.node.stageDial("ocapn://127.0.0.1%3A7132.tcp");

    const session = (try client.openPendingDial(opening.ticket, 0)) orelse return error.MissingPendingDial;
    try std.testing.expectEqual(session.peer_handle, client.pendingDial(opening.ticket, 0).?.opening_peer.?);
    var hello = (try session.takeOutbound()) orelse return error.MissingHello;
    defer hello.deinit();
    const queued = client.node.peekAction() orelse return error.MissingPendingDial;
    try std.testing.expectEqual(unrelated.pending, queued.dial.pending);
}

test "core host: opening dial: releasing waiters in arrival or reverse order keeps the rest in order" {
    const orders = [_][3]usize{ .{ 0, 1, 3 }, .{ 3, 1, 0 } };
    for (orders) |released| {
        var client = fixtures.newHost(std.testing.allocator, 0x78);
        defer client.deinit();
        const ref = harness.tcpSturdyref(address, "a");
        const first = try fixtures.stageDial(&client, ref);
        var vows: [5]u64 = undefined;
        vows[0] = first.vow;
        for (vows[1..]) |*vow| vow.* = try client.enlivenSelectOrDial(ref);

        for (released) |index| try client.vowRelease(vows[index]);
        try std.testing.expectEqual(@as(usize, 2), client.pending_enliven_count);
        try client.dialFailed(first.ticket, 0, .peer_unreachable, "gone");
        for ([_]u64{ vows[2], vows[4] }) |expected| {
            const action = (try client.nextAction()) orelse return error.MissingFailure;
            try std.testing.expect(action == .failed);
            try std.testing.expectEqual(expected, action.failed.vow_id);
        }
        try std.testing.expect((try client.nextAction()) == null);
    }
}

test "core host: opening dial: releasing every waiter of a selected dial retires its group and indexes" {
    const allocator = std.testing.allocator;
    var client = fixtures.newHost(allocator, 0x79);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x7a);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    const first = try fixtures.openDial(&client, tcp, ref);
    var vows: [4]u64 = undefined;
    vows[0] = first.vow;
    for (vows[1..]) |*vow| vow.* = try client.enlivenSelectOrDial(ref);
    const pair = harness.Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    // A full outbound queue keeps every waiter parked on the selected session.
    const other_name: [1500]u8 = @splat('x');
    _ = try client.fetch(first.session, &other_name);
    const bytes = first.session.served.queuedOutboundBytes();
    first.session.served.port.peer.outbound_budget = bytes;
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    try std.testing.expectEqual(@as(usize, 4), client.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_sessions.count());

    for ([_]usize{ 2, 0, 3 }) |index| try client.vowRelease(vows[index]);
    try std.testing.expectEqual(@as(usize, 1), client.pending_enlivens.count());
    try client.vowRelease(vows[1]);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enlivens.count());
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_vows.count());
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_sessions.count());
    try std.testing.expect(first.session.flow.enliven == .idle);
}

test "core host: opening dial: parking and releasing a waiter again and again leaves no storage behind" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var client = fixtures.newHost(counting.allocator(), 0x7b);
    defer client.deinit();
    const ref = harness.tcpSturdyref(address, "a");
    // This waiter stays, so the dial and its group live through every cycle.
    _ = try fixtures.stageDial(&client, ref);
    var live: usize = undefined;
    for (0..64) |cycle| {
        try client.vowRelease(try client.enlivenSelectOrDial(ref));
        const held = counting.allocated_bytes - counting.freed_bytes;
        if (cycle == 0) live = held else try std.testing.expectEqual(live, held);
    }
    try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);
}
