//! A Host answered a partner's question with a capability from a third
//! session, and that session closed before the gift went out, so the Host
//! owes the partner a broken answer. The partner aborts before the break
//! runs. Nobody is left to tell, so the break leaves the Node queue, and the
//! Host's other sessions keep working.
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

test "core host: a broken answer owed to a partner that aborted leaves the queue, and the Host moves on" {
    const options = Host.Options.init(.unchecked, h.frame_cap);
    var exporter = support.init(a, @splat(0xe1), options);
    defer exporter.deinit();
    var gifter = support.init(a, @splat(0xe2), options);
    defer gifter.deinit();
    var recipient = support.init(a, @splat(0xe3), options);
    defer recipient.deinit();
    var bystander = support.init(a, @splat(0xe4), options);
    defer bystander.deinit();
    const hosts = [_]*Host{ &exporter, &gifter, &recipient, &bystander };
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer h.deinitParked(a, &dials);

    const g_to_e = try h.openPair(a, &gifter, &exporter, "127.0.0.1:7993", &dials);
    _ = try g_to_e.b.served.publish(&exporter.vat, "widget", h.Widget, .{});
    var widget: h.CapturedRef = .{};
    try gifter.vowOn(try gifter.fetch(g_to_e.a, "widget"), .{ .ctx = &widget, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &hosts, &.{g_to_e}, &dials);
    const r_to_g = try h.openPair(a, &recipient, &gifter, "127.0.0.1:7994", &dials);
    _ = try r_to_g.b.served.publish(&gifter.vat, "introducer", h.Introducer, .{ .widget = try widget.require() });
    const g_to_x = try h.openPair(a, &gifter, &bystander, "127.0.0.1:7995", &dials);
    _ = try g_to_x.b.served.publish(&bystander.vat, "probe", h.Widget, .{});
    var introducer: h.CapturedRef = .{};
    try recipient.vowOn(try recipient.fetch(r_to_g.a, "introducer"), .{ .ctx = &introducer, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &hosts, &.{r_to_g}, &dials);

    // The gifter answers with the exporter's widget, so the answer waits on a
    // gift id the embedder has not provided yet.
    _ = try recipient.send(r_to_g.a, try introducer.require(), .{ .verb = "introduce", .args = &.{} });
    try std.testing.expect(try h.shuttle(r_to_g));

    // A spent quantum holds the Node lane. The exporter session closes, which
    // fails the staged answer and queues its break for the recipient.
    gifter.opts.host_work_quantum = 0;
    try driver.core.testing.condemn(&gifter, g_to_e.a, .normal_shutdown, "exporter closed");
    const owed = owed: {
        const action = gifter.node.peekAction() orelse break :owed false;
        break :owed action == .fail and action.fail.dest == .served_answer;
    };
    try std.testing.expect(owed);

    // The recipient aborts its session before the break runs.
    try driver.core.testing.condemn(&recipient, r_to_g.a, .normal_shutdown, "recipient left");
    _ = try h.shuttle(r_to_g);
    try std.testing.expect(r_to_g.b.sessionClosed());
    gifter.opts.host_work_quantum = options.host_work_quantum;

    // A later verb on another session runs, and the break has left the queue.
    const probe = try fetchHeld(&gifter, &hosts, &.{g_to_x}, &dials, g_to_x.a, "probe");
    try std.testing.expect(g_to_x.a.sessionOpen());
    try std.testing.expect(!gifter.node.hasAction());

    try gifter.releaseCapability(probe, 1);
}
