//! An inline give whose exporter answered the withdraw, and whose settle the
//! recipient's Node lane has not run yet. Whatever stops the settle's lift
//! never clears, so the settle breaks the promise, its waiter hears the
//! refusal's name, the queue moves on, and the recipient's later verbs on
//! other sessions run.
const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("../harness.zig");
const support = @import("../../../support/core_host.zig");
const driver = glowcap.driver;
const Host = driver.core.Host;
const model = glowcap.ocapn.model;
const a = std.testing.allocator;

/// Keeps the capability its call carries, which arrives as an inline give,
/// and waits on it.
const Keeper = struct {
    pub var kept: ?driver.Capability = null;
    pub var heard: h.CapturedRef = .{};
    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        const cap = try args.capability(0);
        kept = cap;
        switch (try ht.host.resolveCapability(ht.session.?, cap)) {
            .pending => |vow| try ht.host.vowOn(vow, .{ .ctx = &heard, .func = h.CapturedRef.record }),
            .resolved => return error.AlreadyResolved,
        }
        return .{ .void = {} };
    }
};

fn fetchHeld(host: *Host, hosts: []const *Host, pairs: []const h.Pair, dials: *std.ArrayList(h.ParkedDial), session: *driver.core.HostSession, name: []const u8) !driver.Capability {
    var captured: h.CapturedRef = .{};
    try host.vowOn(try host.fetch(session, name), .{ .ctx = &captured, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, hosts, pairs, dials);
    return host.liftCapability(session, try captured.require());
}

/// Three Hosts with the recipient's settle queued and not yet run. `dialed` is
/// the recipient's session to the exporter, which the redeemed route names.
const Fixture = struct {
    exporter: Host,
    gifter: Host,
    recipient: Host,
    dials: std.ArrayList(h.ParkedDial),
    arena: std.heap.ArenaAllocator,
    g_to_e: h.Pair,
    r_to_g: h.Pair,
    dialed: *driver.core.HostSession,
    widget: driver.Capability,
    keeper: driver.Capability,
    kept_vow: u64,
    promise: driver.Capability,
    route_id: model.CapabilityRouteId,

    fn promiseIs(f: *Fixture, comptime state: anytype) bool {
        const id = f.recipient.capabilities.resolve(f.promise).?.deferred;
        return f.recipient.capability_promises.get(id).?.state == state;
    }

    fn hosts(f: *Fixture) [3]*Host {
        return .{ &f.exporter, &f.gifter, &f.recipient };
    }

    fn init(f: *Fixture) !void {
        Keeper.kept = null;
        Keeper.heard = .{};
        const options = Host.Options.init(.unchecked, h.frame_cap);
        f.exporter = support.init(a, @splat(0xd1), options);
        errdefer f.exporter.deinit();
        f.gifter = support.init(a, @splat(0xd2), options);
        errdefer f.gifter.deinit();
        f.recipient = support.init(a, @splat(0xd3), options);
        errdefer f.recipient.deinit();
        f.dials = .empty;
        errdefer h.deinitParked(a, &f.dials);
        f.arena = std.heap.ArenaAllocator.init(a);
        errdefer f.arena.deinit();
        const all = f.hosts();

        f.g_to_e = try h.openPair(a, &f.gifter, &f.exporter, "127.0.0.1:7991", &f.dials);
        _ = try f.g_to_e.b.served.publish(&f.exporter.vat, "widget", h.Widget, .{});
        f.r_to_g = try h.openPair(a, &f.recipient, &f.gifter, "127.0.0.1:7992", &f.dials);
        _ = try f.r_to_g.a.served.publish(&f.recipient.vat, "keeper", driver.core.Hosting(Keeper), .{ .inner = .{} });
        _ = try f.r_to_g.b.served.publish(&f.gifter.vat, "probe", h.Widget, .{});
        f.widget = try fetchHeld(&f.gifter, &all, &.{f.g_to_e}, &f.dials, f.g_to_e.a, "widget");
        f.keeper = try fetchHeld(&f.gifter, &all, &.{f.r_to_g}, &f.dials, f.r_to_g.b, "keeper");

        // The gifter passes the exporter's widget, so the recipient holds an
        // inline give and dials the exporter to withdraw it.
        f.kept_vow = try f.gifter.sendValues(f.r_to_g.b, f.keeper, "keep", &.{.{ .capability = f.widget }}, f.arena.allocator());
        try h.pumpToQuiescence(a, &all, &.{ f.g_to_e, f.r_to_g }, &f.dials);
        f.promise = Keeper.kept orelse return error.NothingKept;
        try std.testing.expectEqual(@as(usize, 1), f.dials.items.len);
        const parked = f.dials.items[0];
        const accepted = try h.publishAndOpenAccepted(&f.exporter, "tcp", "127.0.0.1:7991", &.{});
        const pending = f.recipient.pendingDial(parked.ticket, 0) orelse return error.MissingPendingDial;
        f.dialed = try f.recipient.openDialedLocator(.{
            .transport = pending.locator.transport,
            .designator = pending.locator.designator,
            .hints = model.Hints.emptyFalse(),
        });
        const r_to_e = h.Pair{ .ah = &f.recipient, .a = f.dialed, .bh = &f.exporter, .b = accepted };
        try h.pumpToQuiescence(a, &all, &.{ f.g_to_e, f.r_to_g, r_to_e }, &f.dials);
        _ = try f.recipient.exporterDialed(parked.ticket, 0, f.dialed);
        for (f.dials.items) |dial| a.free(dial.designator);
        f.dials.clearRetainingCapacity();

        // A spent quantum leaves the settle the withdraw answer queues for a
        // later pump, as a pump that ran out of its slice does. Feed the
        // exporter's frames one at a time until the settle is there.
        f.recipient.opts.host_work_quantum = 0;
        f.route_id = feed: for (0..64) |_| {
            _ = try h.drainActions(a, &all, &f.dials);
            _ = try h.shuttle(f.g_to_e);
            while (try f.dialed.takeOutbound()) |frame_value| {
                var frame = frame_value;
                defer frame.deinit();
                try f.exporter.feed(accepted, frame.view());
            }
            while (try accepted.takeOutbound()) |frame_value| {
                var frame = frame_value;
                defer frame.deinit();
                try f.recipient.feed(f.dialed, frame.view());
                const action = f.recipient.node.peekAction() orelse continue;
                if (action == .settle and action.settle.dest == .deferred) break :feed action.settle.route_id;
            }
        } else return error.SettleNeverQueued;
        try std.testing.expect(f.promiseIs(.pending));
        f.recipient.opts.host_work_quantum = options.host_work_quantum;
    }

    /// Run a later verb on another session, which runs the settle, and hold
    /// the promise to the break its waiter heard.
    fn expectBrokenAfterProbe(f: *Fixture, reason: []const u8) !void {
        const all = f.hosts();
        const probe = try fetchHeld(&f.recipient, &all, &.{f.r_to_g}, &f.dials, f.r_to_g.a, "probe");
        defer f.recipient.releaseCapability(probe, 1) catch unreachable;
        try std.testing.expect(f.promiseIs(.broken));
        try std.testing.expect(!f.recipient.node.hasAction());
        try std.testing.expect(Keeper.heard.broken);
        try std.testing.expectEqualStrings(reason, Keeper.heard.brokenReason());
    }

    fn deinit(f: *Fixture) void {
        f.recipient.releaseCapability(f.promise, 1) catch unreachable;
        f.gifter.vowRelease(f.kept_vow) catch unreachable;
        f.gifter.releaseCapability(f.keeper, 1) catch unreachable;
        f.gifter.releaseCapability(f.widget, 1) catch unreachable;
        f.arena.deinit();
        h.deinitParked(a, &f.dials);
        f.recipient.deinit();
        f.gifter.deinit();
        f.exporter.deinit();
    }
};

test "core host: an inline give whose exporter closed after answering its withdraw breaks, and the Host moves on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try driver.core.testing.condemn(&f.recipient, f.dialed, .normal_shutdown, "exporter closed");
    try f.expectBrokenAfterProbe("SessionCondemned");
}

test "core host: an inline give whose exporter session is released before its settle breaks with the route gone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.recipient.releaseSession(f.dialed);
    try f.expectBrokenAfterProbe("UnknownCapability");
}

test "core host: an inline give whose route names a held import under the other kind condemns its exporter" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The recipient already holds the route's import as a promise, as if the
    // exporter had named that position under the other kind.
    const position = f.recipient.node.routeCapability(f.route_id).?.target.far.import_position;
    const conflicting = try f.recipient.liftCapability(f.dialed, .{ .far = .{ .import_position = position, .kind = .promise } });
    defer f.recipient.releaseCapability(conflicting, 1) catch unreachable;
    try f.expectBrokenAfterProbe("ImportKindConflict");
    // The route and its import have no Host row to release them, so the
    // exporter's session is condemned and its teardown does.
    try std.testing.expect(f.dialed.lifecyclePhase().condemned());
}
