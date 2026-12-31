//! Run `zig build bench-memory-limit` to measure what a Host's memory limit
//! costs. One partner calls an echo on the measured Host, which is built
//! four ways: with no counting, counting with no limit, counting under a
//! limit it is far from, and under that limit on a heap of its own
//! (`pressure.Heap`). A further row is the cost of one call the Host
//! holds at its soft limit. The second held feed is from a partner
//! that already holds 1,024 answers, over its 16 KiB session floor.
//! A store row is one commit with room and one refused at its soft limit.
//! The last rows open sessions under each of several limits until the Host
//! refuses one, and print how many fit, the bytes each holds, and the limit
//! that many sessions need.
//! `--pressure` isolates one expiry at increasing session counts. It
//! measures recovered and blocked reads and writes, then a mixed batch.
//! Two heap rows follow. The first allocates and frees a session's worth of
//! blocks on `std.heap.smp_allocator` and on the heap, with no Host around
//! them. The second leaves one small block in every pool and then asks for
//! blocks that need most of a pool, with no ceiling and under one, and
//! prints the bytes asked for beside the bytes the heap held.
//! `zig build profile-memory-limit` profiles the short run under Callgrind.
//! `--gate` (run by `perf-check`) holds both limited calls to
//! `gate_limited_ratio_ceiling` times the uncounted one and the held feed
//! to `gate_held_ceiling_ns`, and the refused commit to
//! `gate_store_refused_ratio_ceiling` times one with room. `--smoke` runs
//! small counts.
const std = @import("std");
const glowcap = @import("glowcap");
const profile = @import("support/profile.zig");
const nowNs = @import("support/clock.zig").nowNs;
const heap_cost = @import("heap_cost.zig");
const store_limit = @import("store_limit.zig");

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
/// A commit refused for room does the work of one with room and then stops,
/// so it may cost no more than this many times as much.
const gate_store_refused_ratio_ceiling: f64 = 1.5;
const gate_batches = 5;

const Mode = enum { uncounted, counted, limited, heap };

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
    /// The Host's own heap, for the row that allocates from one.
    heap: ?*glowcap.foundation.pressure.Heap = null,
    measured: Host,
    partner: Host,
    session: *HostSession,
    served: *HostSession,
    echo: u64,

    fn open(self: *Pair, gpa: std.mem.Allocator, mode: Mode) !void {
        self.heap = if (mode == .heap) try .create(gpa, .one_thread) else null;
        errdefer if (self.heap) |heap| heap.destroy();
        self.memory = .counting(if (self.heap) |heap| heap.allocator() else gpa);
        self.measured = switch (mode) {
            .uncounted => try Host.init(gpa, @splat(0x51), @splat(0x52), options()),
            .counted, .limited, .heap => try Host.initLimited(&self.memory, @splat(0x51), @splat(0x52), options()),
        };
        errdefer self.measured.deinit();
        if (mode != .uncounted and mode != .counted) try self.measured.setMemoryLimit(1 << 30);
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
        if (self.heap) |heap| heap.destroy();
    }

    /// Move frames both ways until neither side has any.
    fn shuttle(self: *Pair) !void {
        return self.shuttleBetween(&self.measured, &self.partner);
    }

    fn shuttleBetween(self: *Pair, measured: *Host, partner: *Host) !void {
        while (true) {
            _ = try measured.flushHeldReleases();
            _ = try partner.flushHeldReleases();
            try self.session.served.port.peer.stepToIdle();
            var moved = false;
            while (try self.session.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try partner.feed(self.served, frame.view());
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
    profile.begin();
    const start = nowNs(io);
    for (0..count) |_| {
        try pair.partner.vowOn(try pair.call(), .{ .ctx = &settled, .func = Settled.record });
        try pair.shuttle();
    }
    const elapsed = nowNs(io) - start;
    profile.end(@tagName(mode));
    if (settled.count != count) return error.Unsettled;
    return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(count));
}

const Held = enum { held_feed, over_floor };

/// The same refused feed with no floor and with a partner holding answers
/// beyond its floor. Keep setup and the one exact measurement outside timing.
fn measureHeld(io: std.Io, gpa: std.mem.Allocator, count: usize, comptime mode: Held) !f64 {
    var pair: Pair = undefined;
    try pair.open(gpa, .counted);
    defer pair.close();
    if (mode == .over_floor) {
        const floor = 16 * 1024;
        try pair.measured.setMemorySessionFloor(floor);
        const answers = 1024;
        for (0..answers) |_| {
            _ = try pair.call();
            try pair.shuttle();
        }
        const state = &pair.session.served.port.peer.session_state;
        if (glowcap.ocapn.session.inspect.inboundAnswerCount(state) < answers) return error.MissingAnswers;
        if (Host.sessionHeldBytes(pair.session) <= floor) return error.SessionUnderFloor;
    }
    const band = Host.memoryBandFor(pair.measured.opts.limits.max_frame_bytes);
    const soft = pair.memory.allocated();
    try pair.measured.setMemoryLimits(.{ .soft = soft, .hard = soft + band, .limit = soft + 2 * band });
    _ = try pair.call();
    var frame = (try pair.served.takeOutbound()) orelse return error.NoCallFrame;
    defer frame.deinit();
    profile.begin();
    const start = nowNs(io);
    for (0..count) |_| {
        if (pair.measured.feed(pair.session, frame.view())) |_| return error.CallNotHeld else |err| if (err != error.OutOfMemory) return err;
    }
    const elapsed = nowNs(io) - start;
    profile.end(@tagName(mode));
    if (!pair.measured.memoryStanding().refusing) return error.HostNotRefusing;
    return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(count));
}

const SessionCase = enum { fit, pressure, read_retried, retried, blocked, mixed };

/// Open handshaken sessions on a Host under `limit` until it refuses one.
/// Each partner is its own uncounted Host, as a remote machine would be.
fn measureSessions(io: std.Io, gpa: std.mem.Allocator, limit: u64, most: usize, mode: SessionCase) !void {
    const heap: *glowcap.foundation.pressure.Heap = try .create(gpa, .one_thread);
    defer heap.destroy();
    var memory: Allocator = .counting(heap.allocator());
    var unbounded = options();
    unbounded.max_sessions = null;
    var measured = try Host.initLimited(&memory, @splat(0x51), @splat(0x52), unbounded);
    defer measured.deinit();
    try measured.ensureAdvertisedLocator("tcp");
    const empty = memory.inUse();
    try measured.setMemoryLimit(limit);
    var partners: std.ArrayList(*Host) = .empty;
    defer {
        for (partners.items) |partner| {
            partner.deinit();
            gpa.destroy(partner);
        }
        partners.deinit(gpa);
    }
    var refused = false;
    while (partners.items.len < most) {
        const index = partners.items.len;
        var seed: [32]u8 = @splat(0x61);
        std.mem.writeInt(u64, seed[0..8], index, .little);
        try partners.ensureUnusedCapacity(gpa, 1);
        const partner = try gpa.create(Host);
        partner.* = Host.init(gpa, seed, seed, options()) catch |err| {
            gpa.destroy(partner);
            return err;
        };
        partners.appendAssumeCapacity(partner);
        var designator: [32]u8 = undefined;
        const locator: model.PeerLocator = .{ .transport = "tcp", .designator = try std.mem.print(&designator, "10.{d}.{d}.{d}:7301", .{ index >> 16, (index >> 8) & 0xff, index & 0xff }), .hints = model.Hints.emptyFalse() };
        try partner.setAdvertisedLocator(locator);
        const served = try partner.openAcceptedAdvertised("tcp");
        const session = measured.openDialedLocator(locator) catch |err| {
            if (err != error.OutOfMemory) return err;
            refused = true;
            break;
        };
        var pair: Pair = .{ .memory = undefined, .heap = null, .measured = undefined, .partner = undefined, .session = session, .served = served, .echo = 0 };
        // A Host at its soft limit holds the frames that finish this open.
        pair.shuttleBetween(&measured, partner) catch |err| {
            if (err != error.OutOfMemory) return err;
            refused = true;
            break;
        };
    }
    if (mode != .fit) {
        if (refused) return error.SessionRefused;
        return measurePressure(io, &measured, memory.inUse(), most, mode);
    }
    const sessions = partners.items.len - @intFromBool(refused);
    const each = if (sessions == 0) 0 else (memory.inUse() - empty) / sessions;
    const band = Host.memoryBandFor(measured.opts.limits.max_frame_bytes);
    std.debug.print("memory_limit sessions limit_mib={d} fit={d} refused={} bytes_each={d} empty_host_bytes={d} limit_for_500000_mib={d}\n", .{ limit >> 20, sessions, refused, each, empty, (empty + 500_000 * each + 2 * band) >> 20 });
}

/// One refusal, no competing actions. Advance logical time without sleeping.
fn measurePressure(io: std.Io, host: *Host, used: u64, sessions: usize, mode: SessionCase) !void {
    while (try host.nextAction()) |_| {}
    const band = Host.memoryBandFor(host.opts.limits.max_frame_bytes);
    try host.setMemoryLimits(.{ .soft = used / 2, .hard = used + band, .limit = used + 2 * band });
    try host.setMemoryPatience(10);
    var iter = host.sessions.valueIterator();
    const first = iter.next().?.*;
    if (mode != .pressure and mode != .read_retried) {
        var last = first;
        while (iter.next()) |session| last = session.*;
        return measureWriter(io, host, last, sessions, mode);
    }
    first.bufferRefused(.read_buffer);
    if (mode == .pressure) profile.begin();
    const start = nowNs(io);
    if (host.progressMemory(0) != 10) return error.NotMeasuring;
    const armed = nowNs(io);
    if (host.progressMemory(10) != 0) return error.NotDue;
    // A transport can get its buffer between the clock and the drain.
    if (mode == .read_retried) {
        first.bufferMade(.read_buffer);
        return measureDecision(io, host, sessions, mode);
    }
    const due = nowNs(io);
    const action = try host.nextAction();
    const decided = nowNs(io);
    profile.end("pressure");
    if (action == null or host.memoryStanding().counts.sessions_ended != 1) return error.NotClosed;
    std.debug.print("memory_limit pressure sessions={d} start_ns={d} expire_ns={d} first_action_ns={d}\n", .{ sessions, armed - start, due - armed, decided - due });
}

/// One writer waits in the last slot, or the whole Host waits with
/// alternating readers and writers. Time the decision after the
/// final turn, excluding the retry interval and delivery of the batch.
fn measureWriter(io: std.Io, host: *Host, last: *glowcap.driver.core.HostSession, sessions: usize, mode: SessionCase) !void {
    const retry = glowcap.driver.core.memory_retry_ms;
    if (mode == .mixed) {
        var iter = host.sessions.valueIterator();
        for (0..sessions) |i| {
            const session = iter.next().?.*;
            session.bufferRefused(if (i % 2 == 0) .write_buffer else .read_buffer);
        }
    } else last.bufferRefused(.write_buffer);
    if (host.progressMemory(0) != 10 or host.progressMemory(10) != 0) return error.NotDue;
    if (mode == .mixed) profile.begin();
    const begin = nowNs(io);
    if ((try host.nextAction() orelse return error.NoFlush) != .flush) return error.NoFlush;
    const offered = nowNs(io);
    if (mode == .mixed) {
        for (1..(sessions + 1) / 2) |_| {
            if ((try host.nextAction() orelse return error.NoFlush) != .flush) return error.NoFlush;
        }
    }
    if ((try host.nextAction() orelse return error.NoWriterTurn) != .resume_work) return error.NoWriterTurn;
    if (mode == .mixed) {
        const delivered = nowNs(io);
        profile.end("mixed_offer");
        std.debug.print("memory_limit mixed_offer sessions={d} offer_ns={d} drain_ns={d}\n", .{ sessions, offered - begin, delivered - offered });
    }
    if (host.progressMemory(10) != retry) return error.NotWriting;
    if (mode == .retried) last.bufferMade(.write_buffer);
    if (host.progressMemory(10 + retry) != 0) return error.NotDue;
    return measureDecision(io, host, sessions, mode);
}

fn measureDecision(io: std.Io, host: *Host, sessions: usize, mode: SessionCase) !void {
    profile.begin();
    const start = nowNs(io);
    const action = try host.nextAction();
    const elapsed = nowNs(io) - start;
    profile.end(@tagName(mode));
    const close = mode == .blocked or mode == .mixed;
    if ((action != null) != close or host.memoryStanding().counts.sessions_ended != @intFromBool(close))
        return error.WrongDecision;
    std.debug.print("memory_limit {s} sessions={d} first_action_ns={d}\n", .{ @tagName(mode), sessions, elapsed });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var smoke = profile.active();
    var gate = false;
    var pressure = false;
    var size: ?usize = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) smoke = true;
        if (std.mem.eql(u8, arg, "--pressure")) pressure = true;
        if (std.mem.cutPrefix(u8, arg, "--pressure=")) |value| {
            // Each session gets a distinct address in 10.0.0.0/8.
            const n = try std.fmt.parseInt(usize, value, 10);
            if (n == 0 or n > 1 << 24) return error.InvalidSessionCount;
            size = n;
            pressure = true;
        }
        if (std.mem.eql(u8, arg, "--gate")) gate = true;
    }
    if (pressure and gate) return error.IncompatibleModes;
    if (pressure) {
        const sizes: []const usize = if (smoke) &.{128} else if (size) |n| &.{n} else &.{ 128, 1024, 4096, 16384 };
        for (sizes) |n| {
            // A successful retry used to touch every Peer. Sharing that
            // Host would warm the very tables the next case measures.
            for ([_]SessionCase{ .pressure, .read_retried, .retried, .blocked, .mixed }) |mode|
                try measureSessions(io, gpa, @max(1 << 30, @as(u64, n) * 8192), n, mode);
        }
        return;
    }
    const count: usize = if (smoke) 64 else 20_000;
    var best: [std.enums.values(Mode).len]f64 = @splat(std.math.floatMax(f64));
    var held = std.math.floatMax(f64);
    var over_floor = std.math.floatMax(f64);
    var store: store_limit.Cost = .{ .room_ns = std.math.floatMax(f64), .refused_ns = std.math.floatMax(f64) };
    for (0..if (gate) gate_batches else 1) |_| {
        const cost = try store_limit.measure(io, gpa, count);
        store = .{ .room_ns = @min(store.room_ns, cost.room_ns), .refused_ns = @min(store.refused_ns, cost.refused_ns) };
        inline for (comptime std.enums.values(Mode), 0..) |mode, index| best[index] = @min(best[index], try measureCall(io, gpa, mode, count));
        held = @min(held, try measureHeld(io, gpa, count, .held_feed));
        over_floor = @min(over_floor, try measureHeld(io, gpa, count, .over_floor));
    }
    inline for (comptime std.enums.values(Mode), 0..) |mode, index| std.debug.print("memory_limit call_{s}_ns={d:.1}\n", .{ @tagName(mode), best[index] });
    std.debug.print("memory_limit held_feed_ns={d:.1}\n", .{held});
    std.debug.print("memory_limit over_floor_ns={d:.1}\n", .{over_floor});
    std.debug.print("store_limit commit_room_ns={d:.1} commit_refused_ns={d:.1}\n", .{ store.room_ns, store.refused_ns });
    if (!gate) {
        const heap: *glowcap.foundation.pressure.Heap = try .create(gpa, .one_thread);
        defer heap.destroy();
        const blocks: usize = if (smoke) 512 else 25_000;
        std.debug.print("heap churn_shared_ns={d:.1} churn_heap_ns={d:.1}\n", .{ try heap_cost.churn(io, gpa, gpa, blocks, "churn_shared"), try heap_cost.churn(io, gpa, heap.allocator(), blocks, "churn_heap") });
        const fill: usize = if (smoke) 1 << 20 else 16 << 20;
        for ([_]?usize{ null, fill + fill / 8 }) |ceiling| {
            const squeezed = try heap_cost.squeeze(gpa, fill, ceiling);
            std.debug.print("heap squeeze ceiling={?d} pinned_asked={d} pinned_held={d} asked={d} held={d}\n", .{ ceiling, squeezed.pinned_asked, squeezed.pinned_held, squeezed.asked, squeezed.held });
        }
        const limits: []const u64 = if (smoke) &.{16 << 20} else &.{ 16 << 20, 64 << 20, 256 << 20 };
        for (limits) |limit| try measureSessions(io, gpa, limit, if (smoke) 64 else 200_000, .fit);
        return;
    }
    const uncounted = best[@backingInt(Mode.uncounted)];
    const limited = best[@backingInt(Mode.limited)] / uncounted;
    const heap_ratio = best[@backingInt(Mode.heap)] / uncounted;
    const store_ratio = store.refused_ns / store.room_ns;
    std.debug.print("perf_gate {s} store_limit refused_ratio={d:.2} ceiling={d:.2} (bench/store_limit.zig)\n", .{ if (store_ratio > gate_store_refused_ratio_ceiling) "FAIL" else "ok", store_ratio, gate_store_refused_ratio_ceiling });
    const failed = @max(limited, heap_ratio) > gate_limited_ratio_ceiling or @max(held, over_floor) > gate_held_ceiling_ns or store_ratio > gate_store_refused_ratio_ceiling;
    std.debug.print("perf_gate {s} memory_limit ratio={d:.2} heap_ratio={d:.2} ceiling={d:.2} held_ns={d:.1} over_floor_ns={d:.1} ceiling_ns={d:.1} (bench/memory_limit_bench.zig)\n", .{ if (failed) "FAIL" else "ok", limited, heap_ratio, gate_limited_ratio_ceiling, held, over_floor, gate_held_ceiling_ns });
    if (failed) std.process.exit(1);

    // Exercise the decision on the gate too. A single cold action is
    // too sensitive to scheduling for a portable time ceiling.
    try measureSessions(io, gpa, 1 << 30, 128, .pressure);
}
