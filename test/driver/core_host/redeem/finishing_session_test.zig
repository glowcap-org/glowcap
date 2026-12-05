//! A select-or-dial decision for a peer whose only session is finishing
//! waits for that session instead of dialing a second one beside it.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");
const harness = @import("../harness.zig");

const model = glowcap.ocapn.model;
const driver = glowcap.driver;
const Host = driver.core.Host;
const iroh = model.transport.iroh;

test "core host: a finishing accepted session that proves the key blocks the decision" {
    const allocator = std.testing.allocator;
    const client_seed = @as([32]u8, @splat(0x7a));
    const server_seed = @as([32]u8, @splat(0x7b));
    var client = test_host.init(allocator, client_seed, Host.Options.init(.unchecked, harness.frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, server_seed, Host.Options.init(.unchecked, harness.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    // The server dials the client, so the client's only session to the
    // server's key is an accepted one, outside the exporter cache.
    const client_key = harness.keyedDesignator(client_seed);
    const server_key = harness.keyedDesignator(server_seed);
    const accepted = try harness.publishAndOpenAccepted(&client, iroh, &client_key, &.{});
    try client.bindVerifiedChannelKey(accepted, &server_key);
    try server.ensureAdvertisedLocator(iroh);
    const dialed = try server.openDialedLocator(.{ .transport = iroh, .designator = &client_key, .hints = model.Hints.emptyFalse() });
    try server.bindVerifiedChannelKey(dialed, &client_key);
    _ = try dialed.served.publish(&dialed.host.vat, "widget", harness.Widget, .{});
    const pair = harness.Pair{ .ah = &client, .a = accepted, .bh = &server, .b = dialed };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    // An unanswered fetch keeps the accepted session finishing.
    const sturdyref: model.SturdyRef = .{ .peer = .hintless(iroh, &server_key), .swissnum = "widget" };
    _ = try client.enlivenSelectOrDial(sturdyref);
    try client.beginSessionClose(accepted, .{ .finish = .unbounded }, 0);
    const finishing = accepted.peer_handle;

    // A dial beside the finishing session would be refused at its open, so
    // the decision waits on that session and commits nothing.
    const pending_before = client.node.pendingDialCount();
    {
        var decision = try client.prepareEnlivenCapability(allocator, sturdyref);
        defer decision.deinit();
        const blocker = decision.blocker() orelse return error.MissingBlocker;
        try std.testing.expectEqual(finishing, blocker.session.peer);
        try std.testing.expect(blocker.session.phase == .finishing);
        try std.testing.expectError(error.HandshakeIncomplete, decision.commitAction());
    }
    try std.testing.expectEqual(pending_before, client.node.pendingDialCount());

    // Once the fetch is answered the session finishes, and the next decision
    // stages a dial no session refuses.
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(client.sessions.get(finishing).?.lifecyclePhase() == .terminating);
    var after = try client.prepareEnlivenCapability(allocator, sturdyref);
    defer after.deinit();
    try std.testing.expect(after.blocker() == null and after.selectedSession() == null);
    _ = try after.commitAction();
    const dial = while (try client.nextAction()) |action| {
        if (action == .dial) break action.dial;
    } else return error.MissingDial;
    const opened = try client.openPendingDial(dial.ticket, dial.route_index) orelse return error.MissingPendingDial;
    try client.releaseSession(opened);
}
