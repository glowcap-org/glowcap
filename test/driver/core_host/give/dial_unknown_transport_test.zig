//! A gifter names its exporter on a transport the recipient Host does not
//! know, so the recipient's dial for the give can never be taken. The dial
//! ends with that cause, the recipient's question hears it, the dial leaves
//! the Node queue, and the Host's other sessions keep working.
const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("../harness.zig");
const support = @import("../../../support/core_host.zig");
const driver = glowcap.driver;
const Host = driver.core.Host;
const a = std.testing.allocator;

fn fetchHeld(host: *Host, hosts: []const *Host, pairs: []const h.Pair, dials: *std.ArrayList(h.ParkedDial), session: *driver.core.HostSession, name: []const u8) !driver.Capability {
    var captured: h.CapturedRef = .{};
    try host.vowOn(try host.fetch(session, name), .{ .ctx = &captured, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, hosts, pairs, dials);
    return host.liftCapability(session, try captured.require());
}

test "core host: a give dial over an unknown transport ends with its cause, and the Host moves on" {
    const options = Host.Options.init(.unchecked, h.frame_cap);
    var exporter = support.init(a, @splat(0xf1), options);
    defer exporter.deinit();
    var gifter = support.init(a, @splat(0xf2), options);
    defer gifter.deinit();
    var recipient = support.init(a, @splat(0xf3), options);
    defer recipient.deinit();
    var bystander = support.init(a, @splat(0xf4), options);
    defer bystander.deinit();
    const hosts = [_]*Host{ &exporter, &gifter, &recipient, &bystander };
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer h.deinitParked(a, &dials);

    const g_to_e = try h.openPair(a, &gifter, &exporter, "127.0.0.1:7996", &dials);
    _ = try g_to_e.b.served.publish(&exporter.vat, "widget", h.Widget, .{});
    var widget: h.CapturedRef = .{};
    try gifter.vowOn(try gifter.fetch(g_to_e.a, "widget"), .{ .ctx = &widget, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &hosts, &.{g_to_e}, &dials);
    try gifter.setExporterLocation(g_to_e.a, .{
        .transport = "x-unknown",
        .designator = "127.0.0.1:7996",
        .hints = glowcap.ocapn.model.Hints.emptyFalse(),
    });
    const r_to_g = try h.openPair(a, &recipient, &gifter, "127.0.0.1:7997", &dials);
    _ = try r_to_g.b.served.publish(&gifter.vat, "introducer", h.Introducer, .{ .widget = try widget.require() });
    const r_to_x = try h.openPair(a, &recipient, &bystander, "127.0.0.1:7998", &dials);
    _ = try r_to_x.b.served.publish(&bystander.vat, "probe", h.Widget, .{});
    var introducer: h.CapturedRef = .{};
    try recipient.vowOn(try recipient.fetch(r_to_g.a, "introducer"), .{ .ctx = &introducer, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &hosts, &.{r_to_g}, &dials);

    var redeemed: h.CapturedRef = .{};
    try recipient.vowOn(
        try recipient.send(r_to_g.a, try introducer.require(), .{ .verb = "introduce", .args = &.{} }),
        .{ .ctx = &redeemed, .func = h.CapturedRef.record },
    );
    // A spent quantum holds the recipient's Node lane, so the give's dial
    // waits at the queue head. Only the gifter and the exporter take their
    // actions meanwhile.
    recipient.opts.host_work_quantum = 0;
    var rounds: usize = 0;
    while (try h.shuttleAll(&.{ g_to_e, r_to_g }) or try h.drainActions(a, &.{ &exporter, &gifter }, &dials)) {
        rounds += 1;
        try std.testing.expect(rounds < 64);
    }
    const held = held: {
        const action = recipient.node.peekAction() orelse break :held false;
        break :held action == .dial;
    };
    try std.testing.expect(held);
    recipient.opts.host_work_quantum = options.host_work_quantum;

    // A later verb on another session runs and ends the dial on the way.
    const probe = try fetchHeld(&recipient, &hosts, &.{ r_to_g, r_to_x }, &dials, r_to_x.a, "probe");
    try std.testing.expect(r_to_x.a.sessionOpen());
    try std.testing.expect(r_to_g.a.sessionOpen());
    try std.testing.expect(g_to_e.a.sessionOpen());
    try std.testing.expect(redeemed.broken);
    try std.testing.expect(redeemed.cause.reason == .transport_unavailable);
    try std.testing.expect(std.mem.find(u8, redeemed.brokenReason(), "UnknownTransport") != null);
    try std.testing.expectEqual(@as(usize, 0), dials.items.len);
    try std.testing.expect(!recipient.node.hasAction());

    try recipient.releaseCapability(probe, 1);
}
