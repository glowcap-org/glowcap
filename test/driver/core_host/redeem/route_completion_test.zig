//! Route completion at the Host seam: selected physical paths, authenticated
//! identity requirements, and route-advice publication after withdrawal.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");

const model = glowcap.ocapn.model;
const driver = glowcap.driver;
const crypto = glowcap.crypto;
const Host = driver.core.Host;

const harness = @import("../harness.zig");
const frame_cap = harness.frame_cap;
const tcpLocator = harness.tcpLocator;
const ParkedDial = harness.ParkedDial;
const openPair = harness.openPair;
const keyedDesignator = harness.keyedDesignator;
const nextRouteOptions = harness.nextRouteOptions;
const publishAndOpenAccepted = harness.publishAndOpenAccepted;
const Pair = harness.Pair;
const pumpToQuiescence = harness.pumpToQuiescence;

test "core host: pending completion must match the selected physical route" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x5f)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    try host.setAdvertisedLocator(tcpLocator("127.0.0.1:7599"));
    const staged = try host.node.stageDial("ocapn://127.0.0.1%3A7600.tcp");
    try std.testing.expectEqual(staged.pending, host.node.nextAction().?.dial.pending);
    const session = try host.openDialedLocator(tcpLocator("127.0.0.1:7601"));
    var session_released = false;
    errdefer if (!session_released) host.releaseSession(session) catch {};
    try std.testing.expectError(
        driver.core.HostError.PeerIdentityMismatch,
        host.exporterDialed(staged.pending, 0, session),
    );
    try std.testing.expect(host.pendingDial(staged.pending, 0) != null);
    session_released = true;
    try host.releaseSession(session);
}

test "core host: an id dial's matching session must finish handshaking before its report" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x60)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    try host.setAdvertisedLocator(tcpLocator("127.0.0.1:7600"));
    const key = crypto.SecretKey.fromSeed(@as([crypto.seed_bytes]u8, @splat(0x61))).publicKey().toDesignator();
    const id_locator = try allocator.print(
        "ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh",
        .{ key[0..], key[0..] },
    );
    defer allocator.free(id_locator);

    const staged = try host.node.stageDial(id_locator);
    const ticket = staged.pending;
    try std.testing.expectEqual(ticket, host.node.nextAction().?.dial.pending);
    const view = host.pendingDial(ticket, 0) orelse return error.MissingPendingDial;
    try std.testing.expectEqualStrings(model.transport.iroh, view.locator.transport);
    try std.testing.expect(view.demanded_partner != null);

    const session = (try host.openPendingDial(ticket, 0)) orelse return error.MissingPendingDial;
    var session_released = false;
    errdefer if (!session_released) host.releaseSession(session) catch {};
    try std.testing.expectError(
        driver.core.HostError.HandshakeIncomplete,
        host.exporterDialed(ticket, 0, session),
    );
    try std.testing.expect(host.pendingDial(ticket, 0) != null);
    session_released = true;
    try host.releaseSession(session);
}

test "core host: public dial completion refuses an authenticated accepted session" {
    const allocator = std.testing.allocator;
    const client_seed = @as([32]u8, @splat(0x65));
    const remote_seed = @as([32]u8, @splat(0x66));
    var client = test_host.init(allocator, client_seed, nextRouteOptions());
    defer client.deinit();
    var remote = test_host.init(allocator, remote_seed, nextRouteOptions());
    defer remote.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const client_key = keyedDesignator(client_seed);
    const remote_key = keyedDesignator(remote_seed);
    const accepted = try publishAndOpenAccepted(&client, model.transport.iroh, &client_key, &.{});
    var accepted_released = false;
    errdefer if (!accepted_released) client.releaseSession(accepted) catch {};
    try remote.ensureAdvertisedLocator(model.transport.iroh);
    const dialed = try remote.openDialedLocator(.{
        .transport = model.transport.iroh,
        .designator = &client_key,
        .hints = model.Hints.emptyFalse(),
    });
    var dialed_released = false;
    errdefer if (!dialed_released) remote.releaseSession(dialed) catch {};
    try client.bindVerifiedChannelKey(accepted, &remote_key);
    try remote.bindVerifiedChannelKey(dialed, &client_key);
    const pair = Pair{ .ah = &remote, .a = dialed, .bh = &client, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &remote }, &.{pair}, &dials);
    try std.testing.expect(accepted.sessionOpen());

    const id_locator = try allocator.print(
        "ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh",
        .{ remote_key[0..], remote_key[0..] },
    );
    defer allocator.free(id_locator);
    const staged = try client.node.stageDial(id_locator);
    try std.testing.expectEqual(staged.pending, client.node.nextAction().?.dial.pending);

    try std.testing.expectError(
        driver.core.HostError.PeerIdentityMismatch,
        client.exporterDialed(staged.pending, 0, accepted),
    );
    try std.testing.expect(client.pendingDial(staged.pending, 0) != null);
    accepted_released = true;
    try client.releaseSession(accepted);
    dialed_released = true;
    try remote.releaseSession(dialed);
}

test "core host: weak id fallback dials only its own concrete identity" {
    const allocator = std.testing.allocator;
    const client_seed = @as([32]u8, @splat(0x62));
    const server_seed = @as([32]u8, @splat(0x63));
    var client = test_host.init(allocator, client_seed, nextRouteOptions());
    defer client.deinit();
    var server = test_host.init(allocator, server_seed, nextRouteOptions());
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const outer_key = keyedDesignator(@as([32]u8, @splat(0x64)));
    const server_key = keyedDesignator(server_seed);
    const accepted = try publishAndOpenAccepted(&server, model.transport.clear_keyed_tcp, &server_key, &.{});
    try client.ensureAdvertisedLocator(model.transport.clear_keyed_tcp);
    const locator = try allocator.print(
        "ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh&alt-locators=ocapn%3A%2F%2F{s}.clear-keyed-tcp",
        .{ outer_key[0..], outer_key[0..], server_key[0..] },
    );
    defer allocator.free(locator);

    const staged = try client.node.stageDial(locator);
    const ticket = staged.pending;
    _ = try client.nextAction();
    try client.dialFailed(ticket, 0, .peer_unreachable, "identity route unavailable");
    _ = try client.nextAction();
    const weak = client.pendingDial(ticket, 1) orelse return error.MissingPendingDial;
    try std.testing.expectEqualStrings(model.transport.clear_keyed_tcp, weak.locator.transport);
    try std.testing.expect(weak.demanded_partner == null);
    try std.testing.expect(!weak.authenticated_partner_required);

    const dialed = try client.openPendingDial(ticket, 1) orelse return error.MissingPendingDial;
    const demanded = dialed.served.port.peer.demandedPartnerName() orelse return error.MissingDemandedKey;
    try std.testing.expect(demanded.eql(crypto.DurableName.fromDesignator(server_key[0..]).?));
    try std.testing.expect(!demanded.eql(crypto.DurableName.fromDesignator(outer_key[0..]).?));

    const pair = Pair{ .ah = &client, .a = dialed, .bh = &server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(try client.exporterDialed(ticket, 1, dialed));
    try std.testing.expect(client.pendingDial(ticket, 1) == null);
}

test "core host: baseline introducing sessions cannot redeem id vocabulary out of band" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x72)), nextRouteOptions());
    defer client.deinit();
    var introducer = test_host.init(allocator, @as([32]u8, @splat(0x73)), Host.Options.init(.unchecked, frame_cap));
    defer introducer.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const introducing_pair = try openPair(allocator, &client, &introducer, "127.0.0.1:7603", &dials);
    const exporter_key = keyedDesignator(@as([32]u8, @splat(0x74)));
    const id_locator = try allocator.print(
        "ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh",
        .{ exporter_key[0..], exporter_key[0..] },
    );
    defer allocator.free(id_locator);

    try introducing_pair.a.served.port.peer.session_state.installOutboundAnswer(.from(47));
    try std.testing.expectError(
        error.FeatureNotNegotiated,
        client.acceptGive(introducing_pair.a, 47, "give-id", id_locator),
    );
    try std.testing.expect((try client.nextAction()) == null);
}

test "core host: a malformed id give cannot retain route advice" {
    const allocator = std.testing.allocator;
    const client_seed = @as([32]u8, @splat(0x77));
    const exporter_seed = @as([32]u8, @splat(0x78));
    var client = test_host.init(allocator, client_seed, nextRouteOptions());
    defer client.deinit();
    var exporter = test_host.init(allocator, exporter_seed, nextRouteOptions());
    defer exporter.deinit();
    var introducer = test_host.init(allocator, @as([32]u8, @splat(0x79)), nextRouteOptions());
    defer introducer.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const introducing_pair = try openPair(allocator, &client, &introducer, "127.0.0.1:7602", &dials);
    const client_key = keyedDesignator(client_seed);
    const exporter_key = keyedDesignator(exporter_seed);
    const accepted = try publishAndOpenAccepted(&exporter, model.transport.iroh, &exporter_key, &.{});
    try client.ensureAdvertisedLocator(model.transport.iroh);

    const id_locator = try allocator.print(
        "ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh&alt-locators=ocapn%3A%2F%2Fbaseline-service.onion",
        .{ exporter_key[0..], exporter_key[0..] },
    );
    defer allocator.free(id_locator);
    // Model the pending introducing question on both ends of the session.
    try introducing_pair.a.served.port.peer.session_state.installOutboundAnswer(.from(46));
    try introducing_pair.b.served.port.peer.session_state.installInboundAnswer(.from(46));
    try client.acceptGive(introducing_pair.a, 46, "give-id", id_locator);
    const action = (try client.nextAction()).?;
    try std.testing.expect(action == .dial);

    const dialed = try client.openPendingDial(action.dial.ticket, 0) orelse return error.MissingPendingDial;
    try client.bindVerifiedChannelKey(dialed, &exporter_key);
    try exporter.bindVerifiedChannelKey(accepted, &client_key);
    const exporter_pair = Pair{ .ah = &client, .a = dialed, .bh = &exporter, .b = accepted };
    try pumpToQuiescence(
        allocator,
        &.{ &client, &exporter, &introducer },
        &.{ introducing_pair, exporter_pair },
        &dials,
    );
    _ = try client.exporterDialed(action.dial.ticket, 0, dialed);

    try std.testing.expect(client.node.gifts.recipe.by_exporter.get(dialed.peer_handle) == null);
}

test "core host: a bare keyed sturdyref matches the channel-proved key, whatever the hello advertises" {
    // A Rooms server with a tcp listener and a noise-relay listener advertises
    // its tcp locator in hellos. A browser that typed the relay door alone
    // redeems a sturdyref whose peer is that door, and the sealed channel has
    // already proved the key the door names.
    const allocator = std.testing.allocator;
    const client_seed = @as([32]u8, @splat(0x71));
    const server_seed = @as([32]u8, @splat(0x72));
    var client = test_host.init(allocator, client_seed, nextRouteOptions());
    defer client.deinit();
    var server = test_host.init(allocator, server_seed, nextRouteOptions());
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const client_key = keyedDesignator(client_seed);
    const server_key = keyedDesignator(server_seed);
    try server.setAdvertisedLocator(tcpLocator("127.0.0.1:7777"));
    try server.retainAdvertisedLocator(.{
        .transport = model.transport.iroh,
        .designator = &server_key,
        .hints = model.Hints.emptyFalse(),
    });
    const accepted = try server.openAcceptedAdvertised(model.transport.iroh);
    _ = try accepted.served.publish(&accepted.host.vat, "widget", harness.Widget, .{});
    try client.ensureAdvertisedLocator(model.transport.iroh);
    const dialed = try client.openDialedLocator(.{
        .transport = model.transport.iroh,
        .designator = &server_key,
        .hints = model.Hints.emptyFalse(),
    });
    try client.bindVerifiedChannelKey(dialed, &server_key);
    try server.bindVerifiedChannelKey(accepted, &client_key);
    const pair = Pair{ .ah = &client, .a = dialed, .bh = &server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(dialed.sessionOpen());
    try std.testing.expectEqualStrings("127.0.0.1:7777", (try client.partnerIdentity(dialed)).designator);

    const vow = try client.enliven(dialed, .{
        .peer = .{ .transport = model.transport.iroh, .designator = &server_key, .hints = model.Hints.emptyFalse() },
        .swissnum = "widget",
    });
    var settled = harness.CapturedRef{};
    try client.vowOn(vow, .{ .ctx = &settled, .func = harness.CapturedRef.record });
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    _ = try settled.require();

    // Another key is still another peer.
    const other_key = keyedDesignator(@as([32]u8, @splat(0x73)));
    try std.testing.expectError(
        driver.core.HostError.PeerIdentityMismatch,
        client.enliven(dialed, .{
            .peer = .{ .transport = model.transport.iroh, .designator = &other_key, .hints = model.Hints.emptyFalse() },
            .swissnum = "widget",
        }),
    );
}

test "core host: a later identity route takes the opening seat a failed route held" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x74)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    try host.setAdvertisedLocator(tcpLocator("127.0.0.1:7602"));
    const key = keyedDesignator(@as([32]u8, @splat(0x75)));
    const id_locator = try allocator.print(
        "ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh%7Cocapn%3A%2F%2F{s}.iroh%7Cocapn%3A%2F%2F{s}.iroh",
        .{ key[0..], key[0..], key[0..], key[0..] },
    );
    defer allocator.free(id_locator);

    // Two identity routes race. The third waits for one of them to fail.
    const ticket = (try host.node.stageDial(id_locator)).pending;
    try std.testing.expectEqual(@as(usize, 0), host.node.nextAction().?.dial.route_index);
    try std.testing.expectEqual(@as(usize, 1), host.node.nextAction().?.dial.route_index);
    const first = (try host.openPendingDial(ticket, 0)) orelse return error.MissingPendingDial;
    defer host.releaseSession(first) catch |err| std.debug.panic("release first: {s}", .{@errorName(err)});
    const second = (try host.openPendingDial(ticket, 1)) orelse return error.MissingPendingDial;
    defer host.releaseSession(second) catch |err| std.debug.panic("release second: {s}", .{@errorName(err)});

    try host.dialFailed(ticket, 0, .peer_unreachable, "first route unavailable");
    const retry = while (try host.nextAction()) |action| switch (action) {
        .dial => |dial| break dial,
        else => {},
    } else return error.MissingPendingDial;
    try std.testing.expectEqual(@as(usize, 2), retry.route_index);
    const third = (try host.openPendingDial(ticket, 2)) orelse return error.MissingPendingDial;
    defer host.releaseSession(third) catch |err| std.debug.panic("release third: {s}", .{@errorName(err)});

    // The failed route reports nothing. Each running route keeps its own
    // session, and neither opens twice.
    try std.testing.expect(host.pendingDial(ticket, 0) == null);
    try std.testing.expectEqual(second.peer_handle, host.pendingDial(ticket, 1).?.opening_peer.?);
    try std.testing.expectEqual(third.peer_handle, host.pendingDial(ticket, 2).?.opening_peer.?);
    try std.testing.expect((try host.openPendingDial(ticket, 1)) == null);
    try std.testing.expect((try host.openPendingDial(ticket, 2)) == null);
}

test "core host: a cancelled exporter session leaves the identity cache before its release" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x7a)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x7b)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try openPair(allocator, &client, &server, "127.0.0.1:7611", &dials);

    // The staged dial selects the open session and caches it for its identity.
    _ = try client.node.stageDial("ocapn://127.0.0.1%3A7611.tcp");
    while (try client.nextAction()) |_| {}
    try std.testing.expectEqual(@as(usize, 1), client.node.redeems.dials.exporters.count());

    try client.beginSessionClose(pair.a, .cancel, 0);
    var saw_close = false;
    while (try client.nextAction()) |action| switch (action) {
        .flush => while (try pair.a.takeOutbound()) |frame_value| {
            var frame = frame_value;
            frame.deinit();
        },
        .close => {
            try std.testing.expect(pair.a.isTerminating());
            try std.testing.expectEqual(@as(usize, 0), client.node.redeems.dials.exporters.count());
            try client.releaseSession(pair.a);
            saw_close = true;
        },
        else => {},
    };
    try std.testing.expect(saw_close);
}

/// Open the client's id dial over its iroh route to `server` and drive the
/// handshake open. `bind_channel` installs both realizers' channel proofs.
fn openIdDial(
    allocator: std.mem.Allocator,
    client: *Host,
    server: *Host,
    client_key: []const u8,
    server_key: []const u8,
    bind_channel: bool,
    dials: *std.ArrayList(ParkedDial),
) !struct { ticket: glowcap.ocapn.engine.Node.PendingId, session: *driver.core.HostSession } {
    const iroh: model.PeerLocator = .{ .transport = model.transport.iroh, .designator = server_key, .hints = model.Hints.emptyFalse() };
    try server.setAdvertisedLocator(iroh);
    try client.ensureAdvertisedLocator(model.transport.iroh);
    const id_locator = try allocator.print("ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh", .{ server_key, server_key });
    defer allocator.free(id_locator);
    const ticket = (try client.node.stageDial(id_locator)).pending;
    try std.testing.expectEqual(ticket, client.node.nextAction().?.dial.pending);
    const dialed = (try client.openPendingDial(ticket, 0)) orelse return error.MissingPendingDial;
    const accepted = try server.openAcceptedAdvertised(model.transport.iroh);
    if (bind_channel) {
        try client.bindVerifiedChannelKey(dialed, server_key);
        try server.bindVerifiedChannelKey(accepted, client_key);
    }
    const pair = Pair{ .ah = client, .a = dialed, .bh = server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ client, server }, &.{pair}, dials);
    try std.testing.expect(dialed.sessionOpen());
    return .{ .ticket = ticket, .session = dialed };
}

test "core host: an id dial's open session without channel proof is refused as unverified" {
    const allocator = std.testing.allocator;
    const client_seed = @as([32]u8, @splat(0x7c));
    const server_seed = @as([32]u8, @splat(0x7d));
    var client = test_host.init(allocator, client_seed, nextRouteOptions());
    defer client.deinit();
    var server = test_host.init(allocator, server_seed, nextRouteOptions());
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const opened = try openIdDial(allocator, &client, &server, &keyedDesignator(client_seed), &keyedDesignator(server_seed), false, &dials);
    try std.testing.expectError(
        driver.core.HostError.PeerIdentityUnverified,
        client.exporterDialed(opened.ticket, 0, opened.session),
    );
    try std.testing.expect(client.pendingDial(opened.ticket, 0) != null);
}

test "core host: partner verification off proves no durable key, even over a proved channel" {
    const allocator = std.testing.allocator;
    const client_seed = @as([32]u8, @splat(0x7e));
    const server_seed = @as([32]u8, @splat(0x7f));
    var client_options = nextRouteOptions();
    client_options.verify_partner = false;
    var client = test_host.init(allocator, client_seed, client_options);
    defer client.deinit();
    var server = test_host.init(allocator, server_seed, nextRouteOptions());
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const opened = try openIdDial(allocator, &client, &server, &keyedDesignator(client_seed), &keyedDesignator(server_seed), true, &dials);
    try std.testing.expectError(
        driver.core.HostError.PeerIdentityUnverified,
        client.exporterDialed(opened.ticket, 0, opened.session),
    );
    try std.testing.expect(client.pendingDial(opened.ticket, 0) != null);
    try std.testing.expectEqual(@as(usize, 0), client.node.redeems.dials.exporters.count());
}
