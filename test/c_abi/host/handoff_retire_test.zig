//! A session the Host opened only to redeem a handoff ends when that handoff
//! fails. Nothing was wrong with the session, so C reads it as closed with no
//! recorded failure, and a transport that fails afterwards ends it clean.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");

const harness = @import("harness.zig");
const behaviors = @import("behaviors.zig");
const expectOk = harness.expectOk;

test "libglowcap_host: a session opened only for a handoff that fails ends clean" {
    const exporter = try harness.newHost(0x2e);
    defer _ = cd.glowcap_host_release(exporter);
    const gifter = try harness.newHost(0x26);
    defer _ = cd.glowcap_host_release(gifter);
    const recipient = try harness.newHost(0x2c);
    defer _ = cd.glowcap_host_release(recipient);
    const hosts = [_]?*cd.GlowcapHost{ exporter, gifter, recipient };
    var dials: harness.Dials = .{};
    var watches: harness.Watches = .{};

    const g_to_e = try harness.openPair(&hosts, gifter, exporter, "127.0.0.1:7061", &dials, &watches);
    try expectOk(cd.glowcap_host_publish(exporter, "widget", 6, behaviors.widgetBehavior, null, null));
    var widget: harness.CapturedSettle = .{};
    var widget_vow: u64 = 0;
    try expectOk(cd.glowcap_host_session_fetch(g_to_e.a, "widget", 6, &widget_vow));
    watches.add(gifter, widget_vow, &widget);
    try harness.pump(&hosts, &.{g_to_e}, &dials, &watches);

    const r_to_g = try harness.openPair(&hosts, recipient, gifter, "127.0.0.1:7062", &dials, &watches);
    var introducer_ctx: behaviors.IntroducerCtx = .{ .widget = try widget.requireRef() };
    var introducer_local: c.GlowcapReference = .{ .id = 0 };
    try expectOk(cd.glowcap_host_session_publish(r_to_g.b, "introducer", 10, behaviors.introducerBehavior, &introducer_ctx, null, &introducer_local));
    var introducer: harness.CapturedSettle = .{};
    var introducer_vow: u64 = 0;
    try expectOk(cd.glowcap_host_session_fetch(r_to_g.a, "introducer", 10, &introducer_vow));
    watches.add(recipient, introducer_vow, &introducer);
    try harness.pump(&hosts, &.{ g_to_e, r_to_g }, &dials, &watches);
    const introducer_ref = try introducer.requireRef();

    var introduce_vow: u64 = 0;
    try expectOk(cd.glowcap_host_session_send(r_to_g.a, &introducer_ref, "introduce", 9, null, 0, &introduce_vow));
    var redeemed: harness.CapturedSettle = .{};
    watches.add(recipient, introduce_vow, &redeemed);
    try harness.pump(&hosts, &.{ g_to_e, r_to_g }, &dials, &watches);
    try std.testing.expectEqual(@as(usize, 1), dials.len);
    const parked = dials.items[0];

    // The gifter leaves the exporter before the recipient arrives, and the
    // gift it deposited there leaves with its session.
    try expectOk(cd.glowcap_host_session_close(g_to_e.a, &harness.close_cancel, 0));
    try harness.pump(&hosts, &.{ g_to_e, r_to_g }, &dials, &watches);

    var accepted: ?*cd.GlowcapHostSession = null;
    try expectOk(harness.openAccepted(exporter, "tcp", 3, &accepted));
    var dialed: ?*cd.GlowcapHostSession = null;
    try expectOk(harness.openDialed(recipient, "tcp", 3, parked.designator[0..parked.designator_len].ptr, parked.designator_len, &dialed));
    try harness.pump(&hosts, &.{ r_to_g, .{ .a = dialed, .b = accepted } }, &dials, &watches);
    try std.testing.expect(cd.glowcap_host_session_is_open(dialed) != 0);
    var adopted: u8 = 0;
    try expectOk(cd.glowcap_host_dialed(recipient, parked.ticket, parked.route_index, dialed, &adopted));
    try std.testing.expectEqual(@as(u8, 1), adopted);

    // The exporter refuses the withdraw. Its answer ends the recipient's
    // session inside the feed, and that session takes no frame after it.
    _ = try harness.shuttle(dialed, accepted);
    _ = try harness.drainActions(&hosts, &dials, &watches);
    var refused: usize = 0;
    while (true) {
        var frame: c.GlowcapManagedFrame = undefined;
        const taken = harness.takeOutbound(accepted, &frame);
        if (taken == c.GLOWCAP_ERR_WOULD_BLOCK) break;
        try expectOk(taken);
        defer c.glowcap_managed_frame_release(&frame);
        const borrowed: c.GlowcapFrame = .{ .bytes = frame.bytes, .len = frame.len, .shape = frame.shape };
        const fed = cd.glowcap_host_session_feed(dialed, &borrowed);
        if (fed == c.GLOWCAP_OK) continue;
        try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, fed);
        refused += 1;
    }
    try std.testing.expect(refused != 0);
    _ = try harness.drainActions(&hosts, &dials, &watches);

    // The handoff failed, and the session it opened went with it.
    try std.testing.expect(redeemed.fired);
    try std.testing.expectEqual(.failed, redeemed.kind);
    try std.testing.expect(cd.glowcap_host_session_is_open(dialed) == 0);
    var abort: c.GlowcapLastAbort = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_session_last_abort(dialed, &abort));
    for (0..2) |_| try std.testing.expectEqual(
        @as(u32, cd.GLOWCAP_SESSION_END_CLEAN),
        try harness.transportClosed(dialed, "transport gone", cd.GLOWCAP_TRANSPORT_READ_FAILED, 0),
    );
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_session_last_abort(dialed, &abort));
}
