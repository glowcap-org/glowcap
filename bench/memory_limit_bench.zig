//! Run `zig build bench-memory-limit` to measure what a Host's memory limit
//! costs. One partner calls an echo on the measured Host, which is built
//! three ways: with no counting, counting with no limit, and counting under
//! a limit it is far from. A fourth row is the cost of one call the Host
//! holds at its soft limit, which is a refused feed that records nothing.
//! `--gate` (run by `perf-check`) holds the limited call to
//! `gate_limited_ratio_ceiling` times the uncounted one and the held feed
//! to `gate_held_ceiling_ns`. `--smoke` runs small counts.
const std = @import("std");
const glowcap = @import("glowcap");
const nowNs = @import("support/clock.zig").nowNs;

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const Allocator = glowcap.foundation.pressure.Allocator;

/// The enforced ceilings under `--gate` (ReleaseFast). Counting adds one
/// add and one compare to each allocation, so the ratio sits near one and
/// only a structural regression crosses the ceiling.
const gate_limited_ratio_ceiling: f64 = 1.5;
const gate_held_ceiling_ns: f64 = 600;
const gate_batches = 5;

const Mode = enum { uncounted, counted, limited };

const Echo = struct {
    pub fn handle(_: *@This(), _: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        return .{ .void = {} };
    }
};

const Settled = struct {
    count: usize = 0,

    fn record(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const self: *Settled = @ptrCast(@alignCast(ctx.?));
        if (resolution == .fulfilled) self.count += 1;
    }
};

/// The highest import position a peer holds.
const Newest = struct {
    position: u64 = 0,

    fn take(self: *Newest, view: glowcap.ocapn.session.ImportView) void {
        if (view.refcount != 0) self.position = @max(self.position, view.position.int());
    }
};

fn options() Host.Options {
    return .{ .thread_policy = .unchecked, .verify_partner = false };
}

/// The measured Host, one partner Host, and the echo the partner imported.
const Pair = struct {
    memory: Allocator,
    measured: Host,
    partner: Host,
    session: *HostSession,
    served: *HostSession,
    echo: u64,

    fn open(self: *Pair, gpa: std.mem.Allocator, mode: Mode) !void {
        self.memory = .counting(gpa);
        self.measured = switch (mode) {
            .uncounted => try Host.init(gpa, @splat(0x51), @splat(0x52), options()),
            .counted, .limited => try Host.initLimited(&self.memory, @splat(0x51), @splat(0x52), options()),
        };
        errdefer self.measured.deinit();
        if (mode == .limited) try self.measured.setMemoryLimit(1 << 30);
        try self.measured.ensureAdvertisedLocator("tcp");
        self.partner = try Host.init(gpa, @splat(0x61), @splat(0x62), options());
        errdefer self.partner.deinit();
        const locator: model.PeerLocator = .{ .transport = "tcp", .designator = "127.0.0.1:7301", .hints = model.Hints.emptyFalse() };
        try self.partner.setAdvertisedLocator(locator);
        self.served = try self.partner.openAcceptedAdvertised("tcp");
        self.session = try self.measured.openDialedLocator(locator);
        try self.shuttle();
        _ = try self.session.served.publish(&self.measured.vat, "echo", driver.core.Hosting(Echo), .{ .inner = .{} });
        var settled: Settled = .{};
        try self.partner.vowOn(try self.partner.fetch(self.served, "echo"), .{ .ctx = &settled, .func = Settled.record });
        try self.shuttle();
        if (settled.count != 1) return error.FetchUnsettled;
        var newest: Newest = .{};
        glowcap.ocapn.session.inspect.forEachImport(&self.served.served.port.peer.session_state, &newest, Newest.take);
        self.echo = newest.position;
    }

    fn close(self: *Pair) void {
        self.partner.deinit();
        self.measured.deinit();
    }

    /// Move frames both ways until neither side has any.
    fn shuttle(self: *Pair) !void {
        while (true) {
            _ = try self.measured.flushHeldReleases();
            _ = try self.partner.flushHeldReleases();
            try self.session.served.port.peer.stepToIdle();
            var moved = false;
            while (try self.session.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try self.partner.feed(self.served, frame.view());
                moved = true;
            }
            while (try self.served.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try self.measured.feed(self.session, frame.view());
                moved = true;
            }
            if (!moved) return;
        }
    }

    fn call(self: *Pair) !u64 {
        return self.partner.send(self.served, .{ .far = model.FarRef.object(self.echo) }, .{ .verb = "echo" });
    }
};

/// Nanoseconds for one answered call into the measured Host.
fn measureCall(io: std.Io, gpa: std.mem.Allocator, mode: Mode, count: usize) !f64 {
    var pair: Pair = undefined;
    try pair.open(gpa, mode);
    defer pair.close();
    var settled: Settled = .{};
    const start = nowNs(io);
    for (0..count) |_| {
        try pair.partner.vowOn(try pair.call(), .{ .ctx = &settled, .func = Settled.record });
        try pair.shuttle();
    }
    const elapsed = nowNs(io) - start;
    if (settled.count != count) return error.Unsettled;
    return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(count));
}

/// Nanoseconds for one feed of a call the Host holds at its soft limit.
fn measureHeld(io: std.Io, gpa: std.mem.Allocator, count: usize) !f64 {
    var pair: Pair = undefined;
    try pair.open(gpa, .counted);
    defer pair.close();
    const band = Host.memoryBandFor(pair.measured.opts.limits.max_frame_bytes);
    const soft = pair.memory.allocated();
    try pair.measured.setMemoryLimits(.{ .soft = soft, .hard = soft + band, .limit = soft + 2 * band });
    _ = try pair.call();
    var frame = (try pair.served.takeOutbound()) orelse return error.NoCallFrame;
    defer frame.deinit();
    const start = nowNs(io);
    for (0..count) |_| {
        if (pair.measured.feed(pair.session, frame.view())) |_| return error.CallNotHeld else |err| if (err != error.OutOfMemory) return err;
    }
    const elapsed = nowNs(io) - start;
    if (!pair.measured.memoryStanding().refusing) return error.HostNotRefusing;
    return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(count));
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var smoke = false;
    var gate = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) smoke = true;
        if (std.mem.eql(u8, arg, "--gate")) gate = true;
    }
    const count: usize = if (smoke) 64 else 20_000;
    var best: [3]f64 = @splat(std.math.floatMax(f64));
    var held = std.math.floatMax(f64);
    for (0..if (gate) gate_batches else 1) |_| {
        inline for (comptime std.enums.values(Mode), 0..) |mode, index| best[index] = @min(best[index], try measureCall(io, gpa, mode, count));
        held = @min(held, try measureHeld(io, gpa, count));
    }
    inline for (comptime std.enums.values(Mode), 0..) |mode, index| std.debug.print("memory_limit call_{s}_ns={d:.1}\n", .{ @tagName(mode), best[index] });
    std.debug.print("memory_limit held_feed_ns={d:.1}\n", .{held});
    if (!gate) return;
    const ratio = best[2] / best[0];
    const failed = ratio > gate_limited_ratio_ceiling or held > gate_held_ceiling_ns;
    std.debug.print("perf_gate {s} memory_limit ratio={d:.2} ceiling={d:.2} held_ns={d:.1} ceiling_ns={d:.1} (bench/memory_limit_bench.zig)\n", .{ if (failed) "FAIL" else "ok", ratio, gate_limited_ratio_ceiling, held, gate_held_ceiling_ns });
    if (failed) std.process.exit(1);
}
