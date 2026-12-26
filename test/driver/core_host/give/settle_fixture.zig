//! Three Hosts at the moment a gift's exporter has answered the withdraw and
//! the recipient's Node lane has not run the settle it queued.
const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("../harness.zig");
const support = @import("../../../support/core_host.zig");
const driver = glowcap.driver;
const Host = driver.core.Host;
const model = glowcap.ocapn.model;
const a = std.testing.allocator;

/// The exporter's object, which counts the notes it is told.
pub const Gift = struct {
    pub var told: usize = 0;
    pub fn handle(_: *@This(), _: *glowcap.actors.Turn, msg: glowcap.actors.Delivery) !model.Argument {
        if (!msg.is("note")) return error.NoSuchMethod;
        told += 1;
        return .{ .void = {} };
    }
};

/// Keeps the capability its call carries, which arrives as an inline give,
/// and waits on it.
pub const Keeper = struct {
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

pub fn fetchHeld(host: *Host, hosts: []const *Host, pairs: []const h.Pair, dials: *std.ArrayList(h.ParkedDial), session: *driver.core.HostSession, name: []const u8) !driver.Capability {
    var captured: h.CapturedRef = .{};
    try host.vowOn(try host.fetch(session, name), .{ .ctx = &captured, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, hosts, pairs, dials);
    return host.liftCapability(session, try captured.require());
}

/// Three Hosts with the recipient's settle queued and not yet run. `dialed` is
/// the recipient's session to the exporter, which the redeemed route names.
pub const Fixture = struct {
    exporter: Host,
    gifter: Host,
    recipient: Host,
    dials: std.ArrayList(h.ParkedDial),
    arena: std.heap.ArenaAllocator,
    g_to_e: h.Pair,
    r_to_g: h.Pair,
    r_to_e: h.Pair,
    dialed: *driver.core.HostSession,
    widget: driver.Capability,
    keeper: driver.Capability,
    kept_vow: u64,
    promise: driver.Capability,
    route_id: model.CapabilityRouteId,

    pub fn promiseIs(f: *Fixture, comptime state: anytype) bool {
        const id = f.recipient.capabilities.resolve(f.promise).?.deferred;
        return f.recipient.capability_promises.get(id).?.state == state;
    }

    pub fn hosts(f: *Fixture) [3]*Host {
        return .{ &f.exporter, &f.gifter, &f.recipient };
    }

    pub fn pairs(f: *Fixture) [3]h.Pair {
        return .{ f.g_to_e, f.r_to_g, f.r_to_e };
    }

    pub fn init(f: *Fixture) !void {
        Keeper.kept = null;
        Keeper.heard = .{};
        Gift.told = 0;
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
        _ = try f.g_to_e.b.served.publish(&f.exporter.vat, "widget", Gift, .{});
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
        f.r_to_e = .{ .ah = &f.recipient, .a = f.dialed, .bh = &f.exporter, .b = accepted };
        try h.pumpToQuiescence(a, &all, &f.pairs(), &f.dials);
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

    pub fn deinit(f: *Fixture) void {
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
