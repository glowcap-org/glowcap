//! Run `zig build bench-vow-close` to measure a session's close on a Host
//! whose sessions hold vow rows. One dialing Host holds a crowd session with
//! 0 and then 4,096 pending vows, and closes a holder session that holds 0,
//! 1, and 64 of its own. `mint-settle` times one vow sent to a partner that
//! answers at once, from mint to its listener's settle. `zig build
//! profile-vow-close` attributes each phase under callgrind. `--smoke` runs
//! small counts.
const std = @import("std");
const glowcap = @import("glowcap");
const profile = @import("support/profile.zig");
const nowNs = @import("support/clock.zig").nowNs;

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

/// Defers every answer, so the caller's vow stays pending.
const Greeter = struct {
    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        _ = try ht.deferAnswer();
        return .{ .void = {} };
    }
};

/// Answers at once.
const Echo = struct {
    pub fn handle(_: *@This(), _: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        return .{ .void = {} };
    }
};

/// The highest import position the dialer holds.
const Newest = struct {
    position: u64 = 0,

    fn take(self: *Newest, view: glowcap.ocapn.session.ImportView) void {
        if (view.refcount != 0) self.position = @max(self.position, view.position.int());
    }

    fn of(peer: *const glowcap.ocapn.engine.Peer) u64 {
        var newest: Newest = .{};
        glowcap.ocapn.session.inspect.forEachImport(&peer.session_state, &newest, Newest.take);
        return newest.position;
    }
};

const Settled = struct {
    count: usize = 0,

    fn record(ctx: ?*anyopaque, _: actors.Resolution) void {
        const self: *Settled = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
    }
};

/// One partner Host and the measured Host's session to it, with the greeter
/// and echo it imported.
const Partner = struct {
    host: Host,
    session: *HostSession,
    served: *HostSession,
    greeter: u64 = 0,
    echo: u64 = 0,

    fn open(self: *Partner, gpa: std.mem.Allocator, seed: u8, measured: *Host, designator: []const u8) !void {
        self.* = .{ .host = undefined, .session = undefined, .served = undefined };
        self.host = try Host.init(gpa, @splat(seed), @splat(seed +% 1), options());
        errdefer self.host.deinit();
        const locator: model.PeerLocator = .{ .transport = "tcp", .designator = designator, .hints = model.Hints.emptyFalse() };
        try self.host.setAdvertisedLocator(locator);
        self.served = try self.host.openAcceptedAdvertised("tcp");
        self.session = try measured.openDialedLocator(locator);
        try self.shuttle(measured);
        _ = try self.served.served.publish(&self.host.vat, "greeter", driver.core.Hosting(Greeter), .{ .inner = .{} });
        _ = try self.served.served.publish(&self.host.vat, "echo", driver.core.Hosting(Echo), .{ .inner = .{} });
        self.greeter = try self.fetch(measured, "greeter");
        self.echo = try self.fetch(measured, "echo");
    }

    /// Move frames both ways until neither side has any.
    fn shuttle(self: *Partner, measured: *Host) !void {
        while (true) {
            _ = try measured.flushHeldReleases();
            _ = try self.host.flushHeldReleases();
            try self.session.served.port.peer.stepToIdle();
            var moved = false;
            while (try self.session.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try self.host.feed(self.served, frame.view());
                moved = true;
            }
            while (try self.served.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try measured.feed(self.session, frame.view());
                moved = true;
            }
            if (!moved) return;
        }
    }

    /// Fetch `name` and return the one import it added.
    fn fetch(self: *Partner, measured: *Host, name: []const u8) !u64 {
        const before = Newest.of(self.session.served.port.peer);
        var settled: Settled = .{};
        try measured.vowOn(try measured.fetch(self.session, name), .{ .ctx = &settled, .func = Settled.record });
        try self.shuttle(measured);
        const after = Newest.of(self.session.served.port.peer);
        if (settled.count != 1 or after <= before) return error.FetchUnsettled;
        return after;
    }

    /// Leave `count` vows pending on the measured Host, each a call the
    /// greeter defers.
    fn hold(self: *Partner, measured: *Host, count: usize) !void {
        for (0..count) |index| {
            _ = try measured.send(self.session, .{ .far = model.FarRef.object(self.greeter) }, .{ .verb = "greet" });
            if (index % 64 == 63) try self.shuttle(measured);
        }
        try self.shuttle(measured);
    }
};

fn options() Host.Options {
    return .{ .thread_policy = .unchecked, .verify_partner = false };
}

/// The callgrind part name for one phase.
fn phaseName(buffer: *[48]u8, comptime format: []const u8, args: anytype) ![:0]const u8 {
    const name = try std.mem.print(buffer[0 .. buffer.len - 1], format, args);
    buffer[name.len] = 0;
    return buffer[0..name.len :0];
}

/// Close one holder session with `held` pending vows on each of the
/// measured Host's crowd sizes.
fn measureClose(io: std.Io, gpa: std.mem.Allocator, others: usize, helds: []const usize) !void {
    var measured = try Host.init(gpa, @splat(0x51), @splat(0x52), options());
    defer measured.deinit();
    try measured.ensureAdvertisedLocator("tcp");
    var crowd: Partner = undefined;
    try crowd.open(gpa, 0x61, &measured, "127.0.0.1:7301");
    defer crowd.host.deinit();
    try crowd.hold(&measured, others);
    if (measured.pendingVowCount() != others) return error.CrowdMissing;

    for (helds, 0..) |held, index| {
        var holder: Partner = undefined;
        var designator: [32]u8 = undefined;
        try holder.open(gpa, 0x71 +% @as(u8, @intCast(2 * index)), &measured, try std.mem.print(&designator, "127.0.0.1:{d}", .{7302 + index}));
        defer holder.host.deinit();
        try holder.hold(&measured, held);
        if (measured.pendingVowCount() != others + held) return error.HeldMissing;

        var phase: [48]u8 = undefined;
        const name = try phaseName(&phase, "close-{d}-{d}", .{ held, others });
        profile.begin();
        const start = nowNs(io);
        try measured.releaseSession(holder.session);
        const elapsed = nowNs(io) - start;
        profile.end(name);
        if (measured.pendingVowCount() != others) return error.CloseLeftRows;
        std.debug.print("vow_close others={d} held={d} close_ns={d}\n", .{ others, held, elapsed });
    }
}

/// Mint `count` vows against a partner that answers at once and settle each
/// to a listener, one at a time.
fn measureMintSettle(io: std.Io, gpa: std.mem.Allocator, count: usize) !void {
    var measured = try Host.init(gpa, @splat(0x51), @splat(0x52), options());
    defer measured.deinit();
    try measured.ensureAdvertisedLocator("tcp");
    var partner: Partner = undefined;
    try partner.open(gpa, 0x61, &measured, "127.0.0.1:7301");
    defer partner.host.deinit();
    var settled: Settled = .{};

    profile.begin();
    const start = nowNs(io);
    for (0..count) |_| {
        const id = try measured.send(partner.session, .{ .far = model.FarRef.object(partner.echo) }, .{ .verb = "echo" });
        try measured.vowOn(id, .{ .ctx = &settled, .func = Settled.record });
        try partner.shuttle(&measured);
    }
    const elapsed = nowNs(io) - start;
    profile.end("mint-settle");
    if (settled.count != count or measured.pendingVowCount() != 0) return error.Unsettled;
    std.debug.print("vow_close mint_settle_ns={d:.1}\n", .{@as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(count))});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var smoke = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) smoke = true;
    }
    const crowds: []const usize = if (smoke) &.{ 0, 64 } else &.{ 0, 4_096 };
    for (crowds) |others| try measureClose(io, gpa, others, &.{ 0, 1, 64 });
    try measureMintSettle(io, gpa, if (smoke) 8 else 64);
}
