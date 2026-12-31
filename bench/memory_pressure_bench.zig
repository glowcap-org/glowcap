//! Run `zig build bench-memory-pressure` to see what a Host under a memory
//! limit gives up while one partner floods it. A server limits its Host and
//! serves a small actor. A flooding partner sends calls as fast as it can and
//! never lets go of an answer, so the Host holds more for it with each call.
//! A quiet partner makes one small call at a steady pace and times it.
//!
//! The rows say what the settings bought: how late the quiet partner's calls
//! were served, how many sessions the Host ended to get memory back, and how
//! many it refused as they opened. Memory patience is how long input may wait
//! for memory before the Host ends the session that holds the most. The
//! session floor is how much a session may hold and still be read while the
//! Host refuses new work.
//!
//! The Host allocates from a heap of its own (`pressure.Heap`), which uses
//! again what a session frees and returns what the Host no longer needs. So
//! the process stays near the bytes the Host counts.
//!
//! With no role it runs all three in this process over loopback. The roles
//! run apart for a server in a small container, whose partners join its
//! network:
//!
//! ```sh
//! memory-pressure-bench serve --bind=127.0.0.1:9000 --memory-share=25 --seconds=60
//! memory-pressure-bench flood --to=<the locator serve printed> --seconds=50
//! memory-pressure-bench quiet --to=<the locator serve printed> --seconds=50
//! ```
//!
//! `--smoke` (run by `zig build check`) runs a short loopback pass.
const std = @import("std");
const glowcap = @import("glowcap");
const nowNs = @import("support/clock.zig").nowNs;

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const Allocator = glowcap.foundation.pressure.Allocator;
const Heap = glowcap.foundation.pressure.Heap;

const flood_payload_bytes = 1024;
/// A settle budget long enough that a held call is timed and not abandoned.
/// A session that sends small calls needs no larger frame, and the Host
/// keeps room for the largest frame under its limit.
const session_options: driver.SessionOptions = .{
    .frame_cap = 64 * 1024,
    .handshake = .{ .ms = 10_000 },
    .settle = .{ .ms = 120_000 },
};

/// The served actor. It answers each call with how many it has taken.
const Sink = struct {
    taken: i64 = 0,

    pub fn handle(self: *Sink, ht: *driver.HostTurn, selector: ?[]const u8, args: driver.Args) !driver.Value {
        defer ht.releaseArguments(args);
        const verb = selector orelse return error.NoSuchMethod;
        if (!std.mem.eql(u8, verb, "take")) return error.NoSuchMethod;
        self.taken += 1;
        return .{ .integer = self.taken };
    }
};

const Settings = struct {
    bind: []const u8 = "127.0.0.1:0",
    to: ?[]const u8 = null,
    seconds: u32 = 10,
    /// The Host's limit in bytes, or a share of the machine when null.
    memory_bytes: ?u64 = null,
    memory_share: u8 = 25,
    patience_ms: u32 = 2_000,
    floor_bytes: u32 = 16 * 1024,
    interval_ms: u32 = 1_000,
};

fn deadline(io: std.Io, seconds: u32) i128 {
    return nowNs(io) + @as(i128, seconds) * std.time.ns_per_s;
}

/// Serve every session until the time is up, and print what the limit cost.
fn serve(io: std.Io, server: *driver.Server, memory: *Allocator, heap: *const Heap, settings: Settings) anyerror!void {
    var sessions: std.ArrayList(*driver.Session) = .empty;
    defer {
        for (sessions.items) |session| session.deinit();
        sessions.deinit(std.heap.smp_allocator);
    }
    var most: u64 = 0;
    var most_held: u64 = 0;
    var accept_failures: u64 = 0;
    var closed: u64 = 0;
    var opened: u64 = 0;
    const until = deadline(io, settings.seconds);
    while (nowNs(io) < until) {
        // The accept wait steps the whole Host, so it serves every session.
        if (try server.waitAcceptable(10)) {
            if (server.accept()) |session| {
                try sessions.append(std.heap.smp_allocator, session);
                opened += 1;
                // tolerant: a session the Host already ended is counted by the Host.
                session.attend() catch {};
            } else |_| accept_failures += 1;
        }
        most = @max(most, memory.allocated());
        most_held = @max(most_held, heap.held);
        // A session that has ended holds its memory until its owner lets go.
        var index: usize = 0;
        while (index < sessions.items.len) {
            const session = sessions.items[index];
            if (session.closeOutcome() != .closed) {
                index += 1;
                continue;
            }
            session.deinit();
            _ = sessions.swapRemove(index);
            closed += 1;
        }
    }
    const standing = server.runtime.core.memoryStanding();
    const limits = standing.limits orelse return error.MemoryLimitMissing;
    std.debug.print("memory_pressure serve limit_bytes={d} soft_bytes={d} patience_ms={d} floor_bytes={d} most_allocated={d} most_held={d} sessions_opened={d} sessions_closed={d} sessions_refused={d} sessions_ended={d} accepts_failed={d}\n", .{
        limits.limit, limits.soft, settings.patience_ms,             settings.floor_bytes,           most,            most_held,
        opened,       closed,      standing.counts.sessions_refused, standing.counts.sessions_ended, accept_failures,
    });
}

/// Send calls as fast as the session takes them and keep every answer. A
/// session the server ends or refuses is counted and dialed again.
fn flood(io: std.Io, gpa: std.mem.Allocator, to: model.PeerLocator, seconds: u32) anyerror!void {
    const payload: [flood_payload_bytes]u8 = @splat('f');
    var sent: u64 = 0;
    var opened: u64 = 0;
    var lost: u64 = 0;
    var told: u64 = 0;
    var refused: u64 = 0;
    var waits: u64 = 0;
    const until = deadline(io, seconds);
    while (nowNs(io) < until) {
        const session = driver.connect(gpa, io, .{ .symbols = &.{.noise_tcp} }, to, .ephemeral, session_options) catch {
            refused += 1;
            try std.Io.sleep(io, .fromMilliseconds(50), .awake);
            continue;
        };
        defer session.deinit();
        const sink = session.fetch("sink") catch {
            refused += 1;
            try std.Io.sleep(io, .fromMilliseconds(50), .awake);
            continue;
        };
        opened += 1;
        while (nowNs(io) < until) {
            // A server that stops reading fills this session's own queue.
            // The flood waits there, as any sender the Host paces does.
            const paced = if (session.send(sink, "take", &.{.{ .bytes = &payload }})) |_| false else |err| switch (err) {
                error.OutboundBackpressure => true,
                else => break,
            };
            if (paced) waits += 1 else sent += 1;
            if (!paced and sent % 32 != 0) continue;
            // tolerant: a session that cannot step is lost, and the loop below counts it.
            const progress = session.stepReadable(if (paced) 20 else 0) catch break;
            if (progress) |made| if (made == .closed) break;
        } else continue;
        lost += 1;
        // The Host's abort names why it ended the session.
        if (session.abortReason() != null) told += 1;
    }
    std.debug.print("memory_pressure flood calls_sent={d} waits_for_room={d} sessions_opened={d} sessions_lost={d} sessions_told_why={d} opens_refused={d}\n", .{ sent, waits, opened, lost, told, refused });
    // A session the Host ends for memory reads the abort that says so.
    if (lost != 0 and told == 0) return error.EndedSessionNeverToldWhy;
}

/// Make one small call each interval and time it.
fn quiet(io: std.Io, gpa: std.mem.Allocator, to: model.PeerLocator, settings: Settings) anyerror!void {
    var late_ms: std.ArrayList(u64) = .empty;
    defer late_ms.deinit(gpa);
    var failed: u64 = 0;
    var opened: u64 = 0;
    var lost: u64 = 0;
    var refused: u64 = 0;
    const began_ns = nowNs(io);
    const until = deadline(io, settings.seconds);
    while (nowNs(io) < until) {
        const session = driver.connect(gpa, io, .{ .symbols = &.{.noise_tcp} }, to, .ephemeral, session_options) catch {
            refused += 1;
            failed += 1;
            try std.Io.sleep(io, .fromMilliseconds(settings.interval_ms), .awake);
            continue;
        };
        defer session.deinit();
        const sink = session.fetch("sink") catch {
            failed += 1;
            try std.Io.sleep(io, .fromMilliseconds(settings.interval_ms), .awake);
            continue;
        };
        opened += 1;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        while (nowNs(io) < until) {
            _ = arena.reset(.retain_capacity);
            const began = nowNs(io);
            // tolerant: a call that fails ends this session, and the loop below counts it.
            const reply = session.call(sink, "take", &.{.{ .integer = 1 }}, arena.allocator()) catch |err| {
                lost += 1;
                const at_ms = @divTrunc(nowNs(io) - began_ns, std.time.ns_per_ms);
                std.debug.print("memory_pressure quiet_lost at_ms={d} waited_ms={d} error={s} told={s}\n", .{ at_ms, @divTrunc(nowNs(io) - began, std.time.ns_per_ms), @errorName(err), session.abortReason() orelse "nothing" });
                break;
            };
            if (reply != .fulfilled) {
                lost += 1;
                std.debug.print("memory_pressure quiet_lost waited_ms={d} reply={s} told={s}\n", .{ @divTrunc(nowNs(io) - began, std.time.ns_per_ms), @tagName(reply), session.abortReason() orelse "nothing" });
                break;
            }
            const took_ms: u64 = @intCast(@divTrunc(nowNs(io) - began, std.time.ns_per_ms));
            try late_ms.append(gpa, took_ms);
            if (took_ms < settings.interval_ms) try std.Io.sleep(io, .fromMilliseconds(@intCast(settings.interval_ms - took_ms)), .awake);
        } else continue;
        failed += 1;
    }
    std.mem.sort(u64, late_ms.items, {}, std.sort.asc(u64));
    const calls = late_ms.items;
    std.debug.print("memory_pressure quiet calls_answered={d} median_ms={d} p99_ms={d} slowest_ms={d} sessions_opened={d} failures={d} sessions_lost={d} opens_refused={d}\n", .{
        calls.len,
        if (calls.len == 0) 0 else calls[calls.len / 2],
        if (calls.len == 0) 0 else calls[(calls.len * 99) / 100],
        if (calls.len == 0) 0 else calls[calls.len - 1],
        opened,
        failed,
        lost,
        refused,
    });
    if (calls.len == 0) return error.QuietPartnerNeverServed;
}

/// Listen under a counted allocator and set the three numbers on its Host.
fn listen(io: std.Io, memory: *Allocator, settings: Settings) !*driver.Server {
    var options = session_options;
    options.memory = memory;
    const server = try driver.listen(std.heap.smp_allocator, io, .{ .symbols = &.{.noise_tcp} }, model.transport.noise_tcp, .{ .designator = settings.bind }, .{ .keyed = try driver.drawSessionSecret(io) }, options);
    errdefer server.deinit();
    const bytes = settings.memory_bytes orelse driver.machineMemoryShare(settings.memory_share) orelse return error.MachineMemoryUnknown;
    server.runtime.enterDriver();
    defer server.runtime.leaveDriver();
    const host = server.runtime.core;
    try host.setMemoryLimit(bytes);
    host.opts.memory_patience_ms = settings.patience_ms;
    host.opts.memory_session_floor_bytes = settings.floor_bytes;
    try server.publish("sink", Sink, .{});
    return server;
}

fn parse(args: *std.process.Args.Iterator, settings: *Settings) !void {
    while (args.next()) |arg| {
        const split = std.mem.findScalar(u8, arg, '=') orelse return error.UnknownArgument;
        const name = arg[0..split];
        const value = arg[split + 1 ..];
        if (std.mem.eql(u8, name, "--bind")) {
            settings.bind = value;
        } else if (std.mem.eql(u8, name, "--to")) {
            settings.to = value;
        } else if (std.mem.eql(u8, name, "--seconds")) {
            settings.seconds = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, name, "--memory-bytes")) {
            settings.memory_bytes = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, name, "--memory-share")) {
            settings.memory_share = try std.fmt.parseInt(u8, value, 10);
        } else if (std.mem.eql(u8, name, "--patience-ms")) {
            settings.patience_ms = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, name, "--floor-bytes")) {
            settings.floor_bytes = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, name, "--interval-ms")) {
            settings.interval_ms = try std.fmt.parseInt(u32, value, 10);
        } else return error.UnknownArgument;
    }
}

/// All three roles in this process over loopback, once for each patience.
fn together(io: std.Io, gpa: std.mem.Allocator, base: Settings, patiences: []const u32) !void {
    for (patiences) |patience_ms| {
        var settings = base;
        settings.patience_ms = patience_ms;
        const heap: *Heap = try .create(gpa, .one_thread);
        defer heap.destroy();
        var memory = Allocator.counting(heap.allocator());
        const server = try listen(io, &memory, settings);
        defer server.deinit();
        const to = try model.clonePeerLocator(gpa, try server.advertisedLocator());
        defer model.freePeerLocator(gpa, to);
        var partners = settings;
        partners.seconds -|= 1;
        var serving = try io.concurrent(serve, .{ io, server, &memory, heap, settings });
        var flooding = try io.concurrent(flood, .{ io, gpa, to, partners.seconds });
        const timed = quiet(io, gpa, to, partners);
        const flooded = flooding.await(io);
        const served = serving.await(io);
        try timed;
        try flooded;
        try served;
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var settings: Settings = .{};
    const role = args.next() orelse {
        return together(io, gpa, .{ .memory_bytes = 16 << 20, .seconds = 12, .interval_ms = 250 }, &.{ 250, 2_000, 8_000 });
    };
    if (std.mem.eql(u8, role, "--smoke")) {
        return together(io, gpa, .{ .memory_bytes = 2 << 20, .seconds = 3, .interval_ms = 50 }, &.{250});
    }
    try parse(&args, &settings);
    if (std.mem.eql(u8, role, "serve")) {
        const heap: *Heap = try .create(gpa, .one_thread);
        defer heap.destroy();
        var memory = Allocator.counting(heap.allocator());
        const server = try listen(io, &memory, settings);
        defer server.deinit();
        const uri = try model.uri.writePeer(gpa, try server.advertisedLocator());
        defer gpa.free(uri);
        std.debug.print("memory_pressure locator={s}\n", .{uri});
        return serve(io, server, &memory, heap, settings);
    }
    const to = try model.uri.parsePeer(gpa, settings.to orelse return error.MissingLocator);
    defer model.freePeerLocator(gpa, to);
    if (std.mem.eql(u8, role, "flood")) return flood(io, gpa, to, settings.seconds);
    if (std.mem.eql(u8, role, "quiet")) return quiet(io, gpa, to, settings);
    return error.UnknownRole;
}
