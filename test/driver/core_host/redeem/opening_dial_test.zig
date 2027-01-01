//! Select-or-dial while a dialed session to the peer is still handshaking.
//! That session carries nothing yet and a second dial would race it, so the
//! enliven joins this Host's pending dial to the peer and fetches after the
//! embedder reports it reached. With no pending dial to join, the enliven is
//! refused without effect and the caller asks again.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");

const model = glowcap.ocapn.model;
const driver = glowcap.driver;
const BreakCause = glowcap.foundation.break_cause.BreakCause;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

const harness = @import("../harness.zig");
const frame_cap = harness.frame_cap;
const Widget = harness.Widget;
const Pair = harness.Pair;
const ParkedDial = harness.ParkedDial;
const CapturedRef = harness.CapturedRef;
const shuttleAll = harness.shuttleAll;
const keyedDesignator = harness.keyedDesignator;
const tcpSturdyref = harness.tcpSturdyref;
const publishAndOpenAccepted = harness.publishAndOpenAccepted;
const pumpToQuiescence = harness.pumpToQuiescence;

fn keyLocator(designator: []const u8) model.PeerLocator {
    return .{ .transport = model.transport.iroh, .designator = designator, .hints = model.Hints.emptyFalse() };
}

fn keySturdyref(designator: []const u8, swissnum: []const u8) model.SturdyRef {
    return .{ .peer = keyLocator(designator), .swissnum = swissnum };
}

/// The key peer named through an identity route, with `via` as its route
/// advice.
fn idSturdyref(designator: []const u8, via: *const [1]model.HintEntry, swissnum: []const u8) model.SturdyRef {
    return .{
        .peer = .{ .transport = model.transport.id, .designator = designator, .hints = .{ .entries = via } },
        .swissnum = swissnum,
    };
}

pub fn newHost(allocator: std.mem.Allocator, seed: u8) Host {
    return test_host.init(allocator, @as([32]u8, @splat(seed)), Host.Options.init(.unchecked, frame_cap));
}

/// Drain the client's actions, refusing any second dial.
fn expectNoDial(client: *Host) !void {
    while (try client.nextAction()) |action| if (action == .dial) return error.UnexpectedDial;
}

/// The ticket of the dial action `sturdyref` stages.
pub fn stageDial(client: *Host, sturdyref: model.SturdyRef) !struct { vow: u64, ticket: u64 } {
    const vow = try client.enlivenSelectOrDial(sturdyref);
    while (try client.nextAction()) |action| {
        if (action == .dial) return .{ .vow = vow, .ticket = action.dial.ticket };
    }
    return error.MissingDial;
}

const Dial = struct { vow: u64, ticket: u64, session: *HostSession };

/// Stage a dial for `sturdyref` and open its session by ticket. Neither the
/// channel key nor the partner's hello has arrived yet.
pub fn openDial(client: *Host, transport: []const u8, sturdyref: model.SturdyRef) !Dial {
    try client.ensureAdvertisedLocator(transport);
    const staged = try stageDial(client, sturdyref);
    const session = try client.openPendingDial(staged.ticket, 0) orelse return error.MissingPendingDial;
    try std.testing.expect(!session.sessionOpen());
    return .{ .vow = staged.vow, .ticket = staged.ticket, .session = session };
}

/// Shuttle and drain until the network is quiet. Each of `vows` that settles
/// must be a capability reached over `session`. A dial, a failure of one of
/// them, or any outcome for one of `parked` fails the test.
fn expectSettledOn(
    client: *Host,
    others: []const *Host,
    pairs: []const Pair,
    session: *const HostSession,
    vows: []const u64,
    seen: []bool,
    parked: []const u64,
) !void {
    var rounds: usize = 0;
    while (rounds < 64) : (rounds += 1) {
        const moved = try shuttleAll(pairs);
        var acted = false;
        while (try client.nextAction()) |action| {
            acted = true;
            switch (action) {
                .dial => return error.UnexpectedDial,
                .failed => |failure| {
                    for (vows) |vow| if (failure.vow_id == vow) return error.UnexpectedFailure;
                    for (parked) |vow| if (failure.vow_id == vow) return error.SettledEarly;
                },
                .settled => |result| {
                    for (parked) |vow| if (result.vow_id == vow) return error.SettledEarly;
                    for (vows, 0..) |vow, index| {
                        if (result.vow_id != vow) continue;
                        try std.testing.expect(!seen[index]);
                        try std.testing.expect(result.value == .capability);
                        try std.testing.expect(std.meta.eql(result.peer_handle.?, session.peer_handle));
                        seen[index] = true;
                    }
                },
                else => {},
            }
        }
        for (others) |host| {
            while (try host.nextAction()) |_| acted = true;
        }
        if (!moved and !acted) return;
    }
    return error.PumpDidNotQuiesce;
}

test "core host: opening dial: a second enliven joins it and settles when the dial is reported" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x7a);
    defer client.deinit();
    var server = newHost(allocator, 0x7b);
    defer server.deinit();

    const server_key = keyedDesignator(@as([32]u8, @splat(0x7b)));
    const accepted = try publishAndOpenAccepted(&server, model.transport.iroh, &server_key, &.{});
    _ = try accepted.served.publish(&accepted.host.vat, "widget", Widget, .{});
    _ = try accepted.served.publish(&accepted.host.vat, "gadget", Widget, .{});
    _ = try accepted.served.publish(&accepted.host.vat, "clock", Widget, .{});
    const first = try openDial(&client, model.transport.iroh, keySturdyref(&server_key, "widget"));

    // A second link to the same peer asks while that handshake is in progress. It
    // waits on the same dial instead of refusing or dialing again.
    const second = try client.enlivenSelectOrDial(keySturdyref(&server_key, "gadget"));
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());

    try client.bindVerifiedChannelKey(first.session, &server_key);
    const pair = Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try expectSettledOn(&client, &.{&server}, &.{pair}, first.session, &.{}, &.{}, &.{ first.vow, second });
    try std.testing.expect(first.session.sessionOpen());
    // New work uses the open session. Already parked vows wait for the report.
    const third = try client.enlivenSelectOrDial(keySturdyref(&server_key, "clock"));
    var third_settled = [1]bool{false};
    try expectSettledOn(&client, &.{&server}, &.{pair}, first.session, &.{third}, &third_settled, &.{ first.vow, second });
    try std.testing.expect(third_settled[0]);
    var settled = [2]bool{ false, false };
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    try expectSettledOn(&client, &.{&server}, &.{pair}, first.session, &.{ first.vow, second }, &settled, &.{});
    try std.testing.expect(settled[0] and settled[1]);
}

test "core host: opening dial: a joined enliven breaks with that dial's failure" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x7c);
    defer client.deinit();

    const server_key = keyedDesignator(@as([32]u8, @splat(0x7d)));
    const first = try openDial(&client, model.transport.iroh, keySturdyref(&server_key, "widget"));
    const second = try client.enlivenSelectOrDial(keySturdyref(&server_key, "gadget"));
    try expectNoDial(&client);

    // The handshake never completes: the embedder retires the session and
    // reports the dial failed. Both waiters hear that cause at once.
    try client.releaseSession(first.session);
    try client.dialFailed(first.ticket, 0, .peer_unreachable, "handshake deadline elapsed");
    var broke = [2]bool{ false, false };
    while (try client.nextAction()) |action| switch (action) {
        .failed => |failure| for ([_]u64{ first.vow, second }, 0..) |vow, index| {
            if (failure.vow_id != vow) continue;
            try std.testing.expectEqual(driver.core.VowFailure.broken, failure.failure);
            try std.testing.expectEqual(BreakCause.local(.peer_unreachable).withFetch(), failure.cause);
            broke[index] = true;
        },
        .settled => return error.UnexpectedSettle,
        else => {},
    };
    try std.testing.expect(broke[0] and broke[1]);
}

test "core host: opening dial: a separate application open cannot claim an issued dial" {
    var client = newHost(std.testing.allocator, 0x82);
    defer client.deinit();
    try client.ensureAdvertisedLocator("tcp");
    const ref = tcpSturdyref("127.0.0.1:7829", "widget");
    _ = try stageDial(&client, ref);

    const session = try client.openDialedLocator(ref.peer);
    try std.testing.expect(!session.sessionOpen());
    try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(ref));
    try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);
}

test "core host: opening dial: an address transport's dial is joined the same way" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x7e);
    defer client.deinit();
    var server = newHost(allocator, 0x7f);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const address = "127.0.0.1:7831";
    const accepted = try publishAndOpenAccepted(&server, "tcp", address, &.{});
    _ = try accepted.served.publish(&accepted.host.vat, "widget", Widget, .{});
    _ = try accepted.served.publish(&accepted.host.vat, "gadget", Widget, .{});
    const first = try openDial(&client, "tcp", tcpSturdyref(address, "widget"));

    const second = try client.enlivenSelectOrDial(tcpSturdyref(address, "gadget"));
    try std.testing.expectError(error.HandshakeIncomplete, client.exporterDialed(first.ticket, 0, first.session));
    try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 2), client.pending_enliven_count);

    const pair = Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(first.session.sessionOpen());
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));

    var settled = [2]bool{ false, false };
    try expectSettledOn(&client, &.{&server}, &.{pair}, first.session, &.{ first.vow, second }, &settled, &.{});
    try std.testing.expect(settled[0] and settled[1]);

    // The closed shell remains retained until release. It cannot serve
    // new enlivens, including during an application's new handshake.
    try std.testing.expectEqual(driver.core.SessionEnd.clean, try client.transportClosed(first.session, "transport gone", .ended, 0));
    const replacement = try client.openDialedLocator(.hintless("tcp", address));
    try std.testing.expect(!replacement.sessionOpen());
    try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(tcpSturdyref(address, "gadget")));
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
    try client.releaseSession(replacement);
    const retry = try stageDial(&client, tcpSturdyref(address, "gadget"));
    try std.testing.expect(retry.ticket != first.ticket);
}

test "core host: opening dial: a route owns one live keyed session and can reopen after release" {
    var client = newHost(std.testing.allocator, 0x70);
    defer client.deinit();
    const key = keyedDesignator(@as([32]u8, @splat(0x71)));
    const first = try openDial(&client, model.transport.iroh, keySturdyref(&key, "one"));

    try std.testing.expect((try client.openPendingDial(first.ticket, 0)) == null);
    try std.testing.expectEqual(first.session.peer_handle, client.pendingDial(first.ticket, 0).?.opening_peer.?);
    try client.releaseSession(first.session);
    const replacement = (try client.openPendingDial(first.ticket, 0)) orelse return error.MissingPendingDial;
    try std.testing.expectEqual(replacement.peer_handle, client.pendingDial(first.ticket, 0).?.opening_peer.?);
}

test "core host: opening dial: releasing a waiting public vow leaves the other waiter" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x72);
    defer client.deinit();
    var server = newHost(allocator, 0x73);
    defer server.deinit();
    const address = "127.0.0.1:7123";
    const accepted = try publishAndOpenAccepted(&server, "tcp", address, &.{});
    _ = try accepted.served.publish(&accepted.host.vat, "widget", Widget, .{});
    const first = try openDial(&client, "tcp", tcpSturdyref(address, "widget"));
    const second = try client.enlivenSelectOrDial(tcpSturdyref(address, "gadget"));
    try client.vowRelease(second);
    try client.vowRelease(second);
    try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);

    const pair = Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try expectSettledOn(&client, &.{&server}, &.{pair}, first.session, &.{}, &.{}, &.{ first.vow, second });
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    var settled = [1]bool{false};
    try expectSettledOn(&client, &.{&server}, &.{pair}, first.session, &.{first.vow}, &settled, &.{second});
    try std.testing.expect(settled[0]);
}

test "core host: opening dial: an application session opened before the dial action does not own it" {
    var client = newHost(std.testing.allocator, 0x82);
    defer client.deinit();

    const ref = tcpSturdyref("127.0.0.1:7831", "widget");
    try client.ensureAdvertisedLocator(ref.peer.transport);
    _ = try client.enlivenSelectOrDial(ref);
    const session = try client.openDialedLocator(ref.peer);
    try std.testing.expect(!session.sessionOpen());
    // Taking the action after opening the shell must not associate the two.
    while (try client.nextAction()) |action| {
        if (action == .dial) break;
    } else return error.MissingDial;

    try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(ref));
    try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);
}

test "core host: opening dial: cached exporter proof permits reuse across transports" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x82);
    defer client.deinit();
    var exporter = newHost(allocator, 0x83);
    defer exporter.deinit();
    var introducer = newHost(allocator, 0x84);
    defer introducer.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const source = try harness.openPair(allocator, &client, &introducer, "127.0.0.1:7830", &dials);
    const client_key = keyedDesignator(@as([32]u8, @splat(0x82)));
    const exporter_key = keyedDesignator(@as([32]u8, @splat(0x83)));
    const sturdyref = keySturdyref(&exporter_key, "widget");
    try client.ensureAdvertisedLocator(model.transport.iroh);
    const opening = try client.openDialedLocator(sturdyref.peer);
    try std.testing.expect(!opening.sessionOpen());

    const transport = model.transport.clear_keyed_tcp;
    const accepted = try publishAndOpenAccepted(&client, transport, &client_key, "127.0.0.1:7832");
    try exporter.ensureAdvertisedLocator(transport);
    const dialed = try exporter.openDialedLocator(.hintless(transport, &client_key));
    try client.bindVerifiedChannelKey(accepted, &exporter_key);
    try exporter.bindVerifiedChannelKey(dialed, &client_key);
    _ = try dialed.served.publish(&exporter.vat, "widget", Widget, .{});
    const pair = Pair{ .ah = &client, .a = accepted, .bh = &exporter, .b = dialed };
    try pumpToQuiescence(allocator, &.{ &client, &exporter, &introducer }, &.{ source, pair }, &dials);
    try std.testing.expect(accepted.sessionOpen());

    const locator = try model.uri.writePeer(allocator, sturdyref.peer);
    defer allocator.free(locator);
    try source.a.served.port.peer.session_state.installOutboundAnswer(.from(46));
    try client.acceptGive(source.a, 46, "give-id", locator);
    try expectNoDial(&client);
    try std.testing.expect(!opening.sessionOpen());

    try std.testing.expectError(error.PeerIdentityMismatch, client.enliven(accepted, sturdyref));
    const vow = try client.enlivenSelectOrDial(sturdyref);
    var settled = [1]bool{false};
    try expectSettledOn(&client, &.{&exporter}, &.{pair}, accepted, &.{vow}, &settled, &.{});
    try std.testing.expect(settled[0]);
}

test "core host: opening dial: an observed enliven joins it and reads ready when the dial is reported" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x90);
    defer client.deinit();
    var server = newHost(allocator, 0x91);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const server_key = keyedDesignator(@as([32]u8, @splat(0x91)));
    const accepted = try publishAndOpenAccepted(&server, model.transport.iroh, &server_key, &.{});
    _ = try accepted.served.publish(&accepted.host.vat, "widget", Widget, .{});
    _ = try accepted.served.publish(&accepted.host.vat, "gadget", Widget, .{});
    const first = try openDial(&client, model.transport.iroh, keySturdyref(&server_key, "widget"));

    const observed = try client.enlivenCapability(allocator, keySturdyref(&server_key, "gadget"));
    defer observed.deinit();
    try std.testing.expect(observed.result() == .pending);
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());

    try client.bindVerifiedChannelKey(first.session, &server_key);
    const pair = Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(observed.result() == .pending);
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));

    var settled = [1]bool{false};
    try expectSettledOn(&client, &.{&server}, &.{pair}, first.session, &.{first.vow}, &settled, &.{});
    try std.testing.expect(settled[0]);
    try std.testing.expect(observed.result() == .ready);
}

test "core host: opening dial: a joined enliven waits for its own peer's dial" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x84);
    defer client.deinit();
    var near = newHost(allocator, 0x85);
    defer near.deinit();
    var far = newHost(allocator, 0x86);
    defer far.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const near_key = keyedDesignator(@as([32]u8, @splat(0x85)));
    const far_key = keyedDesignator(@as([32]u8, @splat(0x86)));
    const near_accepted = try publishAndOpenAccepted(&near, model.transport.iroh, &near_key, &.{});
    _ = try near_accepted.served.publish(&near_accepted.host.vat, "widget", Widget, .{});
    _ = try near_accepted.served.publish(&near_accepted.host.vat, "gadget", Widget, .{});
    const far_accepted = try publishAndOpenAccepted(&far, model.transport.iroh, &far_key, &.{});
    _ = try far_accepted.served.publish(&far_accepted.host.vat, "widget", Widget, .{});

    const near_dial = try openDial(&client, model.transport.iroh, keySturdyref(&near_key, "widget"));
    const far_dial = try openDial(&client, model.transport.iroh, keySturdyref(&far_key, "widget"));
    const joined = try client.enlivenSelectOrDial(keySturdyref(&near_key, "gadget"));
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 2), client.node.pendingDialCount());

    try client.bindVerifiedChannelKey(near_dial.session, &near_key);
    try client.bindVerifiedChannelKey(far_dial.session, &far_key);
    const pairs = [_]Pair{
        .{ .ah = &client, .a = near_dial.session, .bh = &near, .b = near_accepted },
        .{ .ah = &client, .a = far_dial.session, .bh = &far, .b = far_accepted },
    };
    try pumpToQuiescence(allocator, &.{ &client, &near, &far }, &pairs, &dials);

    // The other peer's dial completes first. The joined enliven stays parked.
    try std.testing.expect(try client.exporterDialed(far_dial.ticket, 0, far_dial.session));
    var far_settled = [1]bool{false};
    try expectSettledOn(&client, &.{ &near, &far }, &pairs, far_dial.session, &.{far_dial.vow}, &far_settled, &.{ near_dial.vow, joined });
    try std.testing.expect(far_settled[0]);

    try std.testing.expect(try client.exporterDialed(near_dial.ticket, 0, near_dial.session));
    var near_settled = [2]bool{ false, false };
    try expectSettledOn(&client, &.{ &near, &far }, &pairs, near_dial.session, &.{ near_dial.vow, joined }, &near_settled, &.{});
    try std.testing.expect(near_settled[0] and near_settled[1]);
}

test "core host: opening dial: a joined enliven breaks when the channel never proves the key" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x8d);
    defer client.deinit();
    var server = newHost(allocator, 0x8e);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const server_key = keyedDesignator(@as([32]u8, @splat(0x8e)));
    const accepted = try publishAndOpenAccepted(&server, model.transport.iroh, &server_key, &.{});
    _ = try accepted.served.publish(&accepted.host.vat, "widget", Widget, .{});
    _ = try accepted.served.publish(&accepted.host.vat, "gadget", Widget, .{});
    const first = try openDial(&client, model.transport.iroh, keySturdyref(&server_key, "widget"));
    const second = try client.enlivenSelectOrDial(keySturdyref(&server_key, "gadget"));
    try expectNoDial(&client);

    // No channel key is bound: the hello alone proves no durable key.
    const pair = Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(first.session.sessionOpen());
    _ = try client.exporterDialed(first.ticket, 0, first.session);

    var broke = [2]bool{ false, false };
    while (try client.nextAction()) |action| switch (action) {
        .failed => |failure| for ([_]u64{ first.vow, second }, 0..) |vow, index| {
            if (failure.vow_id != vow) continue;
            try std.testing.expectEqual(BreakCause.local(.identity_unverified).withFetch(), failure.cause);
            broke[index] = true;
        },
        .settled => |result| if (result.vow_id == first.vow or result.vow_id == second)
            return error.UnexpectedSettle,
        else => {},
    };
    try std.testing.expect(broke[0] and broke[1]);
}

test "core host: opening dial: a join refused for memory parks nothing" {
    const allocator = std.testing.allocator;
    const server_key = keyedDesignator(@as([32]u8, @splat(0x8a)));
    for (0..64) |offset| {
        var failing = std.testing.FailingAllocator.init(allocator, .{});
        var client = newHost(failing.allocator(), 0x89);
        defer client.deinit();
        _ = try openDial(&client, model.transport.iroh, keySturdyref(&server_key, "widget"));
        try expectNoDial(&client);
        failing.fail_index = failing.alloc_index + offset;
        _ = client.enlivenSelectOrDial(keySturdyref(&server_key, "gadget")) catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);
            try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());
            try expectNoDial(&client);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(@as(usize, 2), client.pending_enliven_count);
        // The sweep reached the join's first allocation, so it refused at least once.
        try std.testing.expect(offset > 0);
        return;
    }
    return error.AllocationSweepIncomplete;
}

test "core host: opening dial: an application connect still handshaking refuses the enliven and stages nothing" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x80);
    defer client.deinit();
    var server = newHost(allocator, 0x81);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const server_key = keyedDesignator(@as([32]u8, @splat(0x81)));
    const accepted = try publishAndOpenAccepted(&server, model.transport.iroh, &server_key, &.{});
    _ = try accepted.served.publish(&accepted.host.vat, "widget", Widget, .{});
    try client.ensureAdvertisedLocator(model.transport.iroh);
    const dialed = try client.openDialedLocator(keyLocator(&server_key));
    try std.testing.expect(!dialed.sessionOpen());

    const hints = [_]model.HintEntry{.{
        .name = model.transport.hint_alt_locators,
        .value = .{ .string = "unusable fallback advice" },
    }};
    var with_advice = keySturdyref(&server_key, "widget");
    with_advice.peer.hints = .{ .entries = &hints };
    // The application owns that connect, so there is no route plan to compare.
    for ([_]model.SturdyRef{ keySturdyref(&server_key, "widget"), with_advice }) |sturdyref| {
        try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(sturdyref));
        try expectNoDial(&client);
        try std.testing.expectEqual(@as(usize, 0), client.node.pendingDialCount());
        try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
    }
    try std.testing.expectEqual(driver.core.HostFailure.Kind.would_block, driver.core.HostFailure.classify(error.HandshakeIncomplete));

    // Once the handshake completes the same call rides the session.
    try client.bindVerifiedChannelKey(dialed, &server_key);
    const pair = Pair{ .ah = &client, .a = dialed, .bh = &server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(dialed.sessionOpen());
    const vow = try client.enlivenSelectOrDial(with_advice);
    var settled = CapturedRef{};
    try client.vowOn(vow, .{ .ctx = &settled, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    _ = try settled.require();
    try std.testing.expectEqual(@as(usize, 0), dials.items.len);
}

test "core host: opening dial: an address transport's application connect refuses the same way" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x92);
    defer client.deinit();
    const address = "127.0.0.1:7833";
    try client.ensureAdvertisedLocator("tcp");
    const dialed = try client.openDialedLocator(harness.tcpLocator(address));
    try std.testing.expect(!dialed.sessionOpen());

    try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(tcpSturdyref(address, "widget")));
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 0), client.node.pendingDialCount());
}

test "core host: opening dial: an enliven refused beside an application connect claims no dial ticket" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x8b);
    defer client.deinit();
    const server_key = keyedDesignator(@as([32]u8, @splat(0x8c)));
    try client.ensureAdvertisedLocator(model.transport.iroh);
    const dialed = try client.openDialedLocator(keyLocator(&server_key));
    try std.testing.expect(!dialed.sessionOpen());

    const before = try stageDial(&client, tcpSturdyref("127.0.0.1:7841", "probe"));
    try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(keySturdyref(&server_key, "widget")));
    const after = try stageDial(&client, tcpSturdyref("127.0.0.1:7842", "probe"));
    try std.testing.expectEqual(before.ticket + 1, after.ticket);
}

test "core host: opening dial: other route advice for the peer waits instead of mismatching" {
    const allocator = std.testing.allocator;
    var client = newHost(allocator, 0x93);
    defer client.deinit();
    var server = newHost(allocator, 0x94);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const server_key = keyedDesignator(@as([32]u8, @splat(0x94)));
    const accepted = try publishAndOpenAccepted(&server, model.transport.iroh, &server_key, &.{});
    _ = try accepted.served.publish(&accepted.host.vat, "widget", Widget, .{});
    _ = try accepted.served.publish(&accepted.host.vat, "gadget", Widget, .{});
    var hint: [1]model.HintEntry = undefined;
    const advised: model.SturdyRef = .{
        .peer = .{
            .transport = model.transport.iroh,
            .designator = &server_key,
            .hints = model.Hints.forDirectAddresses("127.0.0.1:7835", &hint),
        },
        .swissnum = "gadget",
    };

    // The dial is staged under the bare locator. A link to the same key with
    // other route advice cannot join it, and the caller's advice is not
    // dropped to make it fit. The refusal is the same before the dial's
    // session exists and while it handshakes.
    try client.ensureAdvertisedLocator(model.transport.iroh);
    const first = try stageDial(&client, keySturdyref(&server_key, "widget"));
    try std.testing.expectError(error.ConflictingDialPlan, client.enlivenSelectOrDial(advised));
    const session = try client.openPendingDial(first.ticket, 0) orelse return error.MissingPendingDial;
    try std.testing.expectError(error.ConflictingDialPlan, client.enlivenSelectOrDial(advised));
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);
    try std.testing.expectEqual(driver.core.HostFailure.Kind.would_block, driver.core.HostFailure.classify(error.ConflictingDialPlan));

    // It clears with the dial: the open session serves the key whatever the
    // advice said about reaching it.
    try client.bindVerifiedChannelKey(session, &server_key);
    const pair = Pair{ .ah = &client, .a = session, .bh = &server, .b = accepted };
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, session));
    const second = try client.enlivenSelectOrDial(advised);
    var settled = [2]bool{ false, false };
    try expectSettledOn(&client, &.{&server}, &.{pair}, session, &.{ first.vow, second }, &settled, &.{});
    try std.testing.expect(settled[0] and settled[1]);
}

test "core host: opening dial: other route advice for an identity route waits the same way" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x95)), harness.nextRouteOptions());
    defer client.deinit();
    const server_key = keyedDesignator(@as([32]u8, @splat(0x96)));
    const direct = try model.uri.writePeer(allocator, keyLocator(&server_key));
    defer allocator.free(direct);
    const server_sealed = @import("../../../support/sealed_ends.zig").nameOnlyDesignator(glowcap.crypto.PeerKey.fromDesignator(&server_key).?);
    const relayed = try allocator.print("ocapn://{s}.noise-tcp|{s}", .{ server_sealed[0..], direct });
    defer allocator.free(relayed);
    const via_direct = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = direct } }};
    const via_relayed = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = relayed } }};

    try client.ensureAdvertisedLocator(model.transport.iroh);
    _ = try stageDial(&client, idSturdyref(&server_key, &via_direct, "widget"));
    try std.testing.expectError(error.ConflictingDialPlan, client.enlivenSelectOrDial(idSturdyref(&server_key, &via_relayed, "gadget")));
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());
}

test "core host: opening dial: a concrete enliven beside an identity route's opening session is refused" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x87)), harness.nextRouteOptions());
    defer client.deinit();
    const server_key = keyedDesignator(@as([32]u8, @splat(0x88)));
    const route = try model.uri.writePeer(allocator, keyLocator(&server_key));
    defer allocator.free(route);
    const via = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = route } }};
    _ = try openDial(&client, model.transport.iroh, idSturdyref(&server_key, &via, "widget"));

    // The pending dial serves the identity route, a different locator. Joining
    // it would settle a concrete link under another plan, and a second dial
    // would race the opening session.
    try std.testing.expectError(error.HandshakeIncomplete, client.enlivenSelectOrDial(keySturdyref(&server_key, "gadget")));
    try expectNoDial(&client);
    try std.testing.expectEqual(@as(usize, 1), client.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 1), client.pending_enliven_count);
}
