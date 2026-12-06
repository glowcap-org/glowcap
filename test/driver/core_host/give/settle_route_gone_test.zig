//! An inline give whose exporter answered the withdraw, then closed before
//! the recipient's Node lane ran the settle. The route is gone and never
//! comes back, so the settle breaks the promise and leaves the queue, and
//! the recipient's later verbs on other sessions run.
const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("../harness.zig");
const support = @import("../../../support/core_host.zig");
const driver = glowcap.driver;
const Host = driver.core.Host;
const model = glowcap.ocapn.model;
const a = std.testing.allocator;

/// Keeps the capability its call carries, which arrives as an inline give.
const Keeper = struct {
    pub var kept: ?driver.Capability = null;
    pub fn handle(_: *@This(), _: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        kept = try args.capability(0);
        return .{ .void = {} };
    }
};

fn fetchHeld(host: *Host, hosts: []const *Host, pairs: []const h.Pair, dials: *std.ArrayList(h.ParkedDial), session: *driver.core.HostSession, name: []const u8) !driver.Capability {
    var captured: h.CapturedRef = .{};
    try host.vowOn(try host.fetch(session, name), .{ .ctx = &captured, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, hosts, pairs, dials);
    return host.liftCapability(session, try captured.require());
}

test "core host: an inline give whose exporter closed after answering its withdraw breaks, and the Host moves on" {
    Keeper.kept = null;
    const options = Host.Options.init(.unchecked, h.frame_cap);
    var exporter = support.init(a, @splat(0xd1), options);
    defer exporter.deinit();
    var gifter = support.init(a, @splat(0xd2), options);
    defer gifter.deinit();
    var recipient = support.init(a, @splat(0xd3), options);
    defer recipient.deinit();
    const hosts = [_]*Host{ &exporter, &gifter, &recipient };
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer h.deinitParked(a, &dials);

    const g_to_e = try h.openPair(a, &gifter, &exporter, "127.0.0.1:7991", &dials);
    _ = try g_to_e.b.served.publish(&exporter.vat, "widget", h.Widget, .{});
    const r_to_g = try h.openPair(a, &recipient, &gifter, "127.0.0.1:7992", &dials);
    _ = try r_to_g.a.served.publish(&recipient.vat, "keeper", driver.core.Hosting(Keeper), .{ .inner = .{} });
    _ = try r_to_g.b.served.publish(&gifter.vat, "probe", h.Widget, .{});
    const widget = try fetchHeld(&gifter, &hosts, &.{g_to_e}, &dials, g_to_e.a, "widget");
    const keeper = try fetchHeld(&gifter, &hosts, &.{r_to_g}, &dials, r_to_g.b, "keeper");

    // The gifter passes the exporter's widget, so the recipient holds an
    // inline give and dials the exporter to withdraw it.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const kept_vow = try gifter.sendValues(r_to_g.b, keeper, "keep", &.{.{ .capability = widget }}, arena.allocator());
    try h.pumpToQuiescence(a, &hosts, &.{ g_to_e, r_to_g }, &dials);
    const promise = Keeper.kept orelse return error.NothingKept;
    const promise_id = recipient.capabilities.resolve(promise).?.deferred;
    try std.testing.expectEqual(@as(usize, 1), dials.items.len);
    const parked = dials.items[0];
    const accepted = try h.publishAndOpenAccepted(&exporter, "tcp", "127.0.0.1:7991", &.{});
    const pending = recipient.pendingDial(parked.ticket, 0) orelse return error.MissingPendingDial;
    const dialed = try recipient.openDialedLocator(.{
        .transport = pending.locator.transport,
        .designator = pending.locator.designator,
        .hints = model.Hints.emptyFalse(),
    });
    const r_to_e = h.Pair{ .ah = &recipient, .a = dialed, .bh = &exporter, .b = accepted };
    const pairs = [_]h.Pair{ g_to_e, r_to_g, r_to_e };
    try h.pumpToQuiescence(a, &hosts, &pairs, &dials);
    _ = try recipient.exporterDialed(parked.ticket, 0, dialed);
    for (dials.items) |dial| a.free(dial.designator);
    dials.clearRetainingCapacity();

    // A spent quantum leaves the settle the withdraw answer queues for a later
    // pump, as a pump that ran out of its slice does. Feed the exporter's
    // frames one at a time until the settle is there.
    recipient.opts.host_work_quantum = 0;
    const queued = feed: for (0..64) |_| {
        _ = try h.drainActions(a, &hosts, &dials);
        _ = try h.shuttle(g_to_e);
        while (try dialed.takeOutbound()) |frame_value| {
            var frame = frame_value;
            defer frame.deinit();
            try exporter.feed(accepted, frame.view());
        }
        while (try accepted.takeOutbound()) |frame_value| {
            var frame = frame_value;
            defer frame.deinit();
            try recipient.feed(dialed, frame.view());
            const action = recipient.node.peekAction() orelse continue;
            if (action == .settle and action.settle.dest == .deferred) break :feed true;
        }
    } else false;
    try std.testing.expect(queued);
    try std.testing.expect(recipient.capability_promises.get(promise_id).?.state == .pending);

    // The exporter session closes before the settle runs.
    try driver.core.testing.condemn(&recipient, dialed, .normal_shutdown, "exporter closed");
    recipient.opts.host_work_quantum = options.host_work_quantum;

    // A later verb on another session runs, and the settle has broken the
    // promise instead of heading the queue.
    const probe = try fetchHeld(&recipient, &hosts, &.{r_to_g}, &dials, r_to_g.a, "probe");
    try std.testing.expect(recipient.capability_promises.get(promise_id).?.state == .broken);
    try std.testing.expect(!recipient.node.hasAction());

    try recipient.releaseCapability(probe, 1);
    try recipient.releaseCapability(promise, 1);
    try gifter.vowRelease(kept_vow);
    try gifter.releaseCapability(keeper, 1);
    try gifter.releaseCapability(widget, 1);
}
