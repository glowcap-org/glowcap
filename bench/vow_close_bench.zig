//! Run `zig build bench-vow-close` to measure a session's close on a Host
//! whose sessions hold vow rows. Measure owned send rows and deferred reply
//! rows separately, closing a session with 0, 1, or 64 relevant rows beside
//! 0 or 4,096 unrelated rows. The churn phases send and settle an immediate
//! answer or a deferred reply. `zig build profile-vow-close` attributes each
//! phase under callgrind. `--smoke` runs small counts.
const std = @import("std");
const glowcap = @import("glowcap");
const profile = @import("support/profile.zig");
const nowNs = @import("support/clock.zig").nowNs;

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const Rows = enum { owned, deferred };

/// Defers every answer, so the caller's vow stays pending.
const Greeter = struct {
    resolver: ?*?u64 = null,

    pub fn handle(self: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        const id = try ht.deferAnswer();
        if (self.resolver) |dest| dest.* = id;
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

    fn record(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const self: *Settled = @ptrCast(@alignCast(ctx.?));
        if (resolution == .fulfilled) self.count += 1;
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
        self.greeter = try self.fetch(measured, "greeter", .owned);
        self.echo = try self.fetch(measured, "echo", .owned);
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
    fn fetch(self: *Partner, measured: *Host, name: []const u8, comptime rows: Rows) !u64 {
        const caller = if (rows == .owned) measured else &self.host;
        const session = if (rows == .owned) self.session else self.served;
        const before = Newest.of(session.served.port.peer);
        var settled: Settled = .{};
        try caller.vowOn(try caller.fetch(session, name), .{ .ctx = &settled, .func = Settled.record });
        try self.shuttle(measured);
        const after = Newest.of(session.served.port.peer);
        if (settled.count != 1 or after <= before) return error.FetchUnsettled;
        return after;
    }

    fn resolverTarget(self: *Partner, measured: *Host, resolver: ?*?u64) !u64 {
        _ = try self.session.served.publish(&measured.vat, "resolver", driver.core.Hosting(Greeter), .{ .inner = .{ .resolver = resolver } });
        return self.fetch(measured, "resolver", .deferred);
    }

    /// Leave `count` pending operations on the measured Host, as the caller
    /// for owned rows or the callee for deferred replies.
    fn hold(self: *Partner, measured: *Host, count: usize, comptime rows: Rows) !void {
        const caller = if (rows == .owned) measured else &self.host;
        const session = if (rows == .owned) self.session else self.served;
        const target = if (rows == .owned) self.greeter else try self.resolverTarget(measured, null);
        for (0..count) |index| {
            _ = try caller.send(session, .{ .far = model.FarRef.object(target) }, .{ .verb = "greet" });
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
fn measureClose(io: std.Io, gpa: std.mem.Allocator, others: usize, helds: []const usize, comptime rows: Rows) !void {
    var measured = try Host.init(gpa, @splat(0x51), @splat(0x52), options());
    defer measured.deinit();
    try measured.ensureAdvertisedLocator("tcp");
    var crowd: Partner = undefined;
    try crowd.open(gpa, 0x61, &measured, "127.0.0.1:7301");
    defer crowd.host.deinit();
    try crowd.hold(&measured, others, rows);
    if (measured.pendingVowCount() != others) return error.CrowdMissing;

    for (helds, 0..) |held, index| {
        var holder: Partner = undefined;
        var designator: [32]u8 = undefined;
        try holder.open(gpa, 0x71 +% @as(u8, @intCast(2 * index)), &measured, try std.mem.print(&designator, "127.0.0.1:{d}", .{7302 + index}));
        defer holder.host.deinit();
        try holder.hold(&measured, held, rows);
        if (measured.pendingVowCount() != others + held) return error.HeldMissing;

        var phase: [48]u8 = undefined;
        const name = try phaseName(&phase, "close-{s}-{d}-{d}", .{ @tagName(rows), held, others });
        profile.begin();
        const start = nowNs(io);
        try measured.releaseSession(holder.session);
        const elapsed = nowNs(io) - start;
        profile.end(name);
        if (measured.pendingVowCount() != others) return error.CloseLeftRows;
        std.debug.print("vow_close {s} others={d} held={d} close_ns={d}\n", .{ @tagName(rows), others, held, elapsed });
    }
}

/// Send and settle one answer at a time. Deferred replies exercise insertion
/// and removal on the measured Host's held list.
fn measureMintSettle(io: std.Io, gpa: std.mem.Allocator, count: usize, comptime rows: Rows) !void {
    var measured = try Host.init(gpa, @splat(0x51), @splat(0x52), options());
    defer measured.deinit();
    try measured.ensureAdvertisedLocator("tcp");
    var partner: Partner = undefined;
    try partner.open(gpa, 0x61, &measured, "127.0.0.1:7301");
    defer partner.host.deinit();
    var resolver: ?u64 = null;
    const caller = if (rows == .owned) &measured else &partner.host;
    const session = if (rows == .owned) partner.session else partner.served;
    const target = if (rows == .owned) partner.echo else try partner.resolverTarget(&measured, &resolver);
    var settled: Settled = .{};

    profile.begin();
    const start = nowNs(io);
    for (0..count) |_| {
        const id = try caller.send(session, .{ .far = model.FarRef.object(target) }, .{ .verb = "echo" });
        try caller.vowOn(id, .{ .ctx = &settled, .func = Settled.record });
        try partner.shuttle(&measured);
        if (rows == .deferred) {
            try measured.resolverFulfill(resolver orelse return error.Unsettled, .{ .void = {} });
            resolver = null;
            try partner.shuttle(&measured);
        }
    }
    const elapsed = nowNs(io) - start;
    profile.end("mint-settle-" ++ @tagName(rows));
    if (settled.count != count or measured.pendingVowCount() != 0 or partner.host.pendingVowCount() != 0)
        return error.Unsettled;
    std.debug.print("vow_close {s} mint_settle_ns={d:.1}\n", .{
        @tagName(rows),
        @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(count)),
    });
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
    inline for ([_]Rows{ .owned, .deferred }) |rows| {
        for (crowds) |others| try measureClose(io, gpa, others, &.{ 0, 1, 64 }, rows);
        try measureMintSettle(io, gpa, if (smoke) 8 else 4_096, rows);
    }
}
