//! Round-trip latency and throughput of a full OCapN call over each transport
//! glowcap ships for loopback: cleartext TCP as the baseline, Noise TCP
//! (`noise-tcp`, the same socket sealed by a Noise_XK session), the encrypted
//! iroh transport, and the in-process `inproc` exchange, which pays no socket
//! and no kernel: the protocol and the runtime alone.
//!
//! The call rows fetch once and time one call at a time on the open
//! connection. The session rows pay for a fresh client on every sample.
//!
//! The iroh path carries the bytes over real keyed QUIC endpoints. Only the
//! address is resolved in-process (the `local_discovery` posture), so the data
//! path is the encrypted channel. Opening costs include the transport's
//! identity and handshake work. Loopback removes the
//! propagation delay and packet loss a relayed or hole-punched path would add, so
//! read this as the floor of the transport's own overhead, not field latency.
//!
//! Both runtimes offer the codec `--codec=` names, `syrup` by default or
//! `capnp`, so one `greet` round trip measures under either encoding with the
//! same validation and the same parse-once path. The `capnp` row is the one
//! to set beside a Cap'n Proto RPC library carrying the same message.
//!
//! Like the other benches, it reports numbers and gates none of them. Under
//! `zig build check` it would run in Debug. It is not on `check` because it links
//! the Rust sidecar. Read the printed `mode=` field and run with
//! `-Doptimize=fast` for absolute figures: `zig build bench-transports`.

const std = @import("std");
const nowNs = @import("support/clock.zig").nowNs;
const timing = @import("transport/timing.zig");
const builtin = @import("builtin");
const glowcap = @import("glowcap");
const iroh = @import("iroh");

const affinity = @import("support/affinity.zig");
const profile = @import("support/profile.zig");
const call_shapes = @import("transport/call_shapes.zig");

const model = glowcap.ocapn.model;
const crypto = glowcap.crypto;
const driver = glowcap.driver;
const net = glowcap.net;

const frame_cap: usize = 4096;

/// Finite waits for every dial and settle: a partner that wedges fails the
/// bench loudly instead of parking it, which is the cli rule's posture for
/// anything that dials. Sixty seconds dwarfs any healthy call here.
/// `main` sets the busy-poll window from `--busy-poll-us=` before any row
/// starts, and every runtime a row builds reads it. A window needs a core
/// per runtime: `--pin=A,B` keeps the client on A and the server on B.
var opts: driver.SessionOptions = .{
    .frame_cap = frame_cap,
    .handshake = .{ .ms = 60_000 },
    .settle = .{ .ms = 60_000 },
};

/// The cores `--pin=` named, or null to let the scheduler place the threads.
var pin: ?affinity.Pair = null;

/// `--row=<row>` runs one row of a transport alone, so a profiler sees only
/// that row's syscalls and samples. The default runs every row.
const Row = enum { all, greet, report, blob, @"session-open", @"session-stages" };
var row: Row = .all;

/// `--idle=<n>` opens `n` more sessions to the server before a call row and
/// leaves them silent while the row runs, so the row shows what a server
/// pays per round trip for sessions it serves that send nothing.
var idle: usize = 0;
const max_idle: usize = 1023;

/// `--idle-held` makes each idle partner ask for `held_burst` blobs and never
/// read the replies, so on `inproc`, whose window is 16 KiB, the server holds
/// that session's later requests at its outbound waterline with a write
/// pending. The row then shows what a round trip pays for sessions the server
/// holds input for and cannot move. The blob needs `--frame-cap` above it.
var idle_held = false;
const held_burst: usize = 16;

/// The most sessions `serve` holds at once: the throughput run's clients, or
/// the measured session beside every idle one.
const serve_cap: usize = @max(loop_conns, 1 + max_idle);

/// How many partners `serve` accepts before it only steps. It is
/// `loop_conns` at `--idle=0`, so a call row's server waits in the accept
/// branch for its whole run and the throughput row moves to `stepAny` after
/// its last client, as they did before `--idle`.
fn acceptBound() usize {
    return @max(loop_conns, 1 + idle);
}

/// The server thread's share of a profiled call row. Callgrind collects per
/// thread, so under a profile `clientMeasure` asks the server to collect once
/// its phase begins and to stop before it ends, and `serve` turns its own
/// thread to match. A turn made before `profile.begin` starts instrumentation
/// does not survive it. The part holds the server's work between its turns,
/// plus the client's short waits for them. `withServer` starts each row with
/// a fresh one.
const ServerCollect = struct {
    want: std.atomic.Value(bool) = .init(false),
    have: std.atomic.Value(bool) = .init(false),
    /// `serve` returned, so no turn will come.
    ended: std.atomic.Value(bool) = .init(false),

    /// Server thread: turn this thread's collection to what the client asked.
    fn follow(self: *ServerCollect) void {
        const want = self.want.load(.acquire);
        if (want == self.have.load(.monotonic)) return;
        profile.toggleThread();
        self.have.store(want, .release);
    }

    /// Client thread, under a profile only: ask for `on` and wait until the
    /// server has turned, at most the settle bound. A server that has ended
    /// refuses with `error.ServerEnded`, and `withServer` reports the
    /// server's own error.
    fn request(self: *ServerCollect, io: std.Io, on: bool) !void {
        if (!profile.active()) return;
        self.want.store(on, .release);
        const deadline = nowNs(io) + @as(i128, opts.settle.ms) * std.time.ns_per_ms;
        while (self.have.load(.acquire) != on) {
            if (self.ended.load(.acquire)) return error.ServerEnded;
            if (nowNs(io) >= deadline) return error.ServerCollectionTurnTimedOut;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
    }
};
var server_collect: ServerCollect = .{};

fn rowWanted(call: call_shapes.Call) bool {
    if (call == .blob) return row == .blob;
    return row == .all or std.mem.eql(u8, @tagName(row), @tagName(call));
}

/// Server half: accept every partner, attend it, and serve until `done`.
fn serve(server: *driver.Server, done: *std.atomic.Value(bool)) anyerror!void {
    if (pin) |cores| try affinity.pinThread(cores[1]);
    var sessions: [serve_cap]*driver.Session = undefined;
    var accepted: usize = 0;
    defer for (sessions[0..accepted]) |session| session.deinit();
    defer server_collect.ended.store(true, .release);
    while (!done.load(.acquire)) {
        server_collect.follow();
        // The accept wait is a host-wide step: every attended session is
        // served inside it, so one wait a turn covers admission and traffic.
        if (accepted < acceptBound()) {
            if (try server.waitAcceptable(10)) {
                sessions[accepted] = try server.accept();
                accepted += 1;
                // An accepted session dispatches nothing until its owner attends.
                try sessions[accepted - 1].attend();
            }
            continue;
        }
        _ = try server.runtime.stepAny(10);
    }
}

/// Server half of the session-open rows: accept every partner for as long as
/// `done` is clear, attend it, and keep the newest `loop_conns` sessions. The
/// partner that is retired closed long ago, because the client opens one
/// session at a time.
fn serveChurn(server: *driver.Server, done: *std.atomic.Value(bool)) anyerror!void {
    if (pin) |cores| try affinity.pinThread(cores[1]);
    var sessions: [loop_conns]?*driver.Session = @splat(null);
    var accepted: usize = 0;
    defer for (sessions) |held| if (held) |session| session.deinit();
    while (!done.load(.acquire)) {
        if (try server.waitAcceptable(10)) {
            const slot = &sessions[accepted % sessions.len];
            if (slot.*) |old| old.deinit();
            slot.* = null;
            slot.* = try server.accept();
            accepted += 1;
            try slot.*.?.attend();
            continue;
        }
        _ = try server.runtime.stepAny(10);
    }
}

/// Client half: open the `idle` silent sessions, connect, fetch the greeter
/// once, warm the path, then time `samples.len` sequential `call`s into
/// `samples` (nanoseconds each).
fn clientMeasure(
    io: std.Io,
    allocator: std.mem.Allocator,
    transports: driver.Transports,
    locator: model.PeerLocator,
    name: []const u8,
    call: call_shapes.Call,
    warmup: usize,
    samples: []u64,
) !void {
    const silent = try allocator.alloc(*driver.Session, idle);
    defer allocator.free(silent);
    var opened: usize = 0;
    defer for (silent[0..opened]) |held| held.deinit();
    while (opened < idle) {
        silent[opened] = try driver.connect(allocator, io, transports, locator, .ephemeral, opts);
        opened += 1;
        if (idle_held) try holdAtWaterline(silent[opened - 1]);
    }
    const session = try driver.connect(allocator, io, transports, locator, .ephemeral, opts);
    defer session.deinit();
    const greeter = try session.fetch("greeter");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (0..warmup) |_| {
        _ = arena_state.reset(.retain_capacity);
        if (!call_shapes.expected(call, call_shapes.readReply(call, try call_shapes.callOnce(session, greeter, call, arena)))) return error.WrongReply;
    }

    // The reply's fields are read inside the window and compared after it,
    // the same shape as the Cap'n Proto harnesses under `bench/capnp/`. The
    // profile phase is the timed loop, named like the report row.
    var phase_buf: [32]u8 = undefined;
    const phase = try std.mem.printSentinel(&phase_buf, "{s}-{s}", .{ name, @tagName(call) }, 0);
    profile.begin();
    try server_collect.request(io, true);
    for (samples) |*sample| {
        _ = arena_state.reset(.retain_capacity);
        const t0 = nowNs(io);
        const read = call_shapes.readReply(call, try call_shapes.callOnce(session, greeter, call, arena));
        const t1 = nowNs(io);
        if (!call_shapes.expected(call, read)) return error.WrongReply;
        sample.* = @intCast(t1 - t0);
    }
    try server_collect.request(io, false);
    profile.end(phase);
}

/// Ask for `held_burst` blobs and leave the replies unread. One step writes
/// the requests, and the burst outlasts any replies that step reads.
fn holdAtWaterline(session: *driver.Session) !void {
    const greeter = try session.fetch("greeter");
    for (0..held_burst) |_| _ = try session.send(greeter, "blob", &.{});
    _ = try session.stepReadable(0);
}

fn openMeasure(
    comptime detailed: bool,
    io: std.Io,
    allocator: std.mem.Allocator,
    transports: driver.Transports,
    locator: model.PeerLocator,
    warmup: usize,
    samples: []u64,
    stages: []timing.Stages,
) !void {
    var phase_buf: [32]u8 = undefined;
    const phase = try std.mem.printSentinel(&phase_buf, "{s}-{s}", .{ locator.transport, if (detailed) "session-stages" else "session-open" }, 0);
    for (0..warmup + samples.len) |i| {
        if (i == warmup) profile.begin();
        const t0 = nowNs(io);
        const session = try driver.connect(allocator, io, transports, locator, .ephemeral, opts);
        const connected = if (detailed) nowNs(io) else {};
        _ = session.fetch("greeter") catch |err| {
            session.deinit();
            return err;
        };
        const fetched = if (detailed) nowNs(io) else {};
        session.deinit();
        const t1 = nowNs(io);
        if (i < warmup) continue;
        samples[i - warmup] = @intCast(t1 - t0);
        if (detailed) stages[i - warmup] = .{
            .connect = @intCast(connected - t0),
            .fetch = @intCast(fetched - connected),
            .close = @intCast(t1 - fetched),
            .ready = @intCast(fetched - t0),
        };
    }
    profile.end(phase);
}

/// Sort `samples` in place and print one structured `roundtrip` line: the median
/// and 99th-percentile latency, the mean, and the reciprocal-of-mean throughput.
fn report(transport: []const u8, call: []const u8, warmup: usize, samples: []u64) void {
    const n = samples.len;
    const p50, const p99, const mean_ns = timing.statistics(samples);
    const rps: f64 = if (mean_ns > 0) 1_000_000_000.0 / mean_ns else 0;
    std.debug.print(
        "roundtrip transport={s} codec={s} call={s} calls={d} warmup={d} p50_ns={d} p99_ns={d} mean_ns={d:.0} rps={d:.0} mode={s} busy_poll_us={d} pin={s} readings={d} frame_cap={d} idle={d} idle_held={s}\n",
        .{ transport, @tagName(opts.codec), call, n, warmup, p50, p99, mean_ns, rps, @tagName(builtin.optimize), opts.busy_poll_ns / std.time.ns_per_us, if (pin != null) "yes" else "no", if (std.mem.eql(u8, call, "report")) call_shapes.readings() else 0, opts.frame_cap, if (std.mem.eql(u8, call, "session-open")) 0 else idle, if (idle_held) "yes" else "no" },
    );
}

/// The call rows `--row=` admits for one transport, `greet`, `report`, then
/// `blob`, each served and timed on its own.
fn callRows(io: std.Io, allocator: std.mem.Allocator, server: *driver.Server, transports: driver.Transports, locator: model.PeerLocator, name: []const u8, warmup: usize, samples: []u64) !void {
    inline for (.{ call_shapes.Call.greet, call_shapes.Call.report, call_shapes.Call.blob }) |call| {
        if (rowWanted(call)) {
            try withServer(io, server, clientMeasure, .{ io, allocator, transports, locator, name, call, warmup, samples });
            report(name, @tagName(call), warmup, samples);
        }
    }
}

/// Serve one Server on its own thread while `measure` runs, then join it.
fn withServer(io: std.Io, server: *driver.Server, measure: anytype, measure_args: anytype) !void {
    var done = std.atomic.Value(bool).init(false);
    server_collect = .{};
    var serving = try io.concurrent(serve, .{ server, &done });
    const measured = @call(.auto, measure, measure_args);
    done.store(true, .release);
    const served = serving.await(io);
    // `serve` returns before `done` only with its own error, which caused
    // whatever the client saw.
    try served;
    try measured;
}

fn openRow(io: std.Io, allocator: std.mem.Allocator, server: *driver.Server, transports: driver.Transports, locator: model.PeerLocator, warmup: usize, samples: []u64) !void {
    // Keep the control free of the two intermediate clock reads.
    const stages: []timing.Stages = switch (row) {
        .all, .@"session-open" => &.{},
        .@"session-stages" => try allocator.alloc(timing.Stages, samples.len),
        else => return,
    };
    defer allocator.free(stages);
    var done = std.atomic.Value(bool).init(false);
    var serving = try io.concurrent(serveChurn, .{ server, &done });
    const measured = switch (stages.len != 0) {
        inline else => |detailed| openMeasure(detailed, io, allocator, transports, locator, warmup, samples, stages),
    };
    done.store(true, .release);
    const served = serving.await(io);
    try measured;
    try served;

    if (stages.len == 0) return report(locator.transport, "session-open", warmup, samples);
    try timing.reportOpening(locator.transport, warmup, samples, stages);
}

/// Run the TCP baseline: a loopback listener on an ephemeral port, dialed by the
/// bound `host:port` the listener reports.
fn benchTcp(io: std.Io, allocator: std.mem.Allocator, warmup: usize, samples: []u64) !void {
    const transports: driver.Transports = .{ .symbols = &.{.tcp} };
    var server = try driver.listen(allocator, io, transports, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
    defer server.deinit();
    try server.publish("greeter", call_shapes.Greeter, .{});
    const locator = try model.clonePeerLocator(allocator, try server.advertisedLocator());
    defer model.freePeerLocator(allocator, locator);
    try callRows(io, allocator, server, transports, locator, "tcp", warmup, samples);
    try openRow(io, allocator, server, transports, locator, warmup, samples);
}

/// Run the sealed row: `noise-tcp` over loopback, dialed by the listener's key
/// designator and bound address. The channel is the Noise XK handshake and
/// sealed records, so the gap to `tcp` is what the proof of the durable key
/// and the record sealing cost.
fn benchNoiseTcp(io: std.Io, allocator: std.mem.Allocator, warmup: usize, samples: []u64) !void {
    const transports: driver.Transports = .{ .symbols = &.{.noise_tcp} };
    const server_secret = try driver.drawSessionSecret(io);
    var server = try driver.listen(allocator, io, transports, model.transport.noise_tcp, .{ .designator = "127.0.0.1:0" }, .{ .keyed = server_secret }, opts);
    defer server.deinit();
    try server.publish("greeter", call_shapes.Greeter, .{});
    const advertised = try server.advertisedLocator();
    const hint = net.netlayer.directAddrHint(advertised.hints) orelse return error.MissingBoundAddress;
    var entries: [1]model.HintEntry = undefined;
    const locator: model.PeerLocator = .{
        .transport = model.transport.noise_tcp,
        .designator = advertised.designator,
        .hints = model.Hints.forDirectAddresses(hint, &entries),
    };
    try callRows(io, allocator, server, transports, locator, "noise-tcp", warmup, samples);
    try openRow(io, allocator, server, transports, locator, warmup, samples);
}

/// Run the in-process row: both runtimes share one `inproc` exchange, so a
/// call crosses two threads through memory. The kernel sees one wake per
/// direction and no socket. The gap between this row and `tcp` is the
/// socket's cost.
fn benchInproc(io: std.Io, allocator: std.mem.Allocator, warmup: usize, samples: []u64) !void {
    var exchange = net.inproc_completion.Exchange.init(allocator);
    defer exchange.deinit();
    const transports: driver.Transports = .{ .symbols = &.{.inproc}, .inproc = &exchange };
    var server = try driver.listen(allocator, io, transports, model.transport.inproc, .{ .designator = "greeter" }, .ephemeral, opts);
    defer server.deinit();
    try server.publish("greeter", call_shapes.Greeter, .{});
    const locator = try model.clonePeerLocator(allocator, try server.advertisedLocator());
    defer model.freePeerLocator(allocator, locator);
    try callRows(io, allocator, server, transports, locator, "inproc", warmup, samples);
}

/// One iroh endpoint and the resident its runtime polls.
const Endpoint = struct {
    endpoint: iroh.Resident,
    adapter: iroh.MultiplexedAdapter,
    providers: [1]driver.HostRuntime.ProviderRegistration = undefined,

    fn init(self: *Endpoint, io: std.Io, allocator: std.mem.Allocator, seed: ?*const [32]u8) !void {
        self.endpoint = try iroh.Resident.init(io, seed, .{ .reachability = .local_discovery });
        // best-effort: this unwind returns the adapter's init error, and a failed endpoint close would only mask it.
        errdefer self.endpoint.deinit() catch {};
        self.adapter = try iroh.MultiplexedAdapter.init(allocator, &self.endpoint);
        self.providers = .{.{ .profile = iroh.transport_profile, .resident = self.adapter.multiplexed() }};
    }

    fn deinit(self: *Endpoint) void {
        if (self.adapter.deinit()) |failure| std.log.err("iroh adapter: {s}", .{failure.primaryName()});
        self.endpoint.deinit() catch |err| std.log.err("iroh endpoint teardown failed: {s}", .{@errorName(err)});
    }

    fn transports(self: *Endpoint) driver.Transports {
        return .{ .residents = &self.providers };
    }

    /// A Server signing with the endpoint's own key: a key-designator dial
    /// pins the session to the dialed node id.
    fn listen(self: *Endpoint, io: std.Io, allocator: std.mem.Allocator, seed: [32]u8) !*driver.Server {
        const server = try driver.listen(allocator, io, self.transports(), iroh.transport_name, .{ .designator = "" }, .{
            .keyed = crypto.SecretKey.fromSeed(seed),
        }, opts);
        errdefer server.deinit();
        try server.publish("greeter", call_shapes.Greeter, .{});
        return server;
    }

    fn locator(self: *Endpoint, id_buf: *[iroh.node_id_len]u8) model.PeerLocator {
        return .{ .transport = iroh.transport_name, .designator = self.endpoint.nodeId(id_buf), .hints = model.Hints.emptyFalse() };
    }
};

/// Run the iroh path: two real iroh endpoints, the client dialing the server by
/// its node id alone through the deterministic in-process address book.
fn benchIroh(io: std.Io, allocator: std.mem.Allocator, warmup: usize, samples: []u64) !void {
    const server_seed: [32]u8 = @splat(0x61);
    var server_endpoint: Endpoint = undefined;
    try server_endpoint.init(io, allocator, &server_seed);
    defer server_endpoint.deinit();
    var client_endpoint: Endpoint = undefined;
    try client_endpoint.init(io, allocator, null);
    defer client_endpoint.deinit();

    var server = try server_endpoint.listen(io, allocator, server_seed);
    defer server.deinit();
    var id_buf: [iroh.node_id_len]u8 = undefined;
    try callRows(io, allocator, server, client_endpoint.transports(), server_endpoint.locator(&id_buf), "iroh", warmup, samples);
}

// ── iroh at its design point: many connections on one serving thread ─────────
// The serial bench above is one connection, one call in flight, the worst case
// for the async sidecar bridge, where every read pays a cross-thread wakeup
// with nothing to amortize it against. One Server thread multiplexing many
// connections through the endpoint's single readiness descriptor is the path
// iroh is built to be served on (ADR-0019). This measures the
// aggregate round-trip throughput there, so the page can show that the serial
// single-stream number is a floor, not the transport's capacity.

/// Connections multiplexed on the one serving thread for the throughput run.
/// Fixed (comptime) so the futures array is sized at compile time.
const loop_conns: usize = 16;

/// Cross-thread start barrier: each client signals `ready` once it is connected
/// and warm, then parks on `go` so every connection's timed calls overlap. The
/// throughput window thus excludes the per-endpoint bind and connect, which would
/// otherwise dominate it.
const LoopSync = struct {
    warm: std.atomic.Value(usize) = .init(0),
    ready: std.Io.Event = .unset,
    go: std.Io.Event = .unset,
};

/// One throughput client: bind its own iroh endpoint, dial the server by id
/// alone, fetch the greeter, warm the path, then, once every client is at the
/// barrier, make `calls` sequential calls. Its own connection is serial. The
/// concurrency across the `loop_conns` clients is what the one thread
/// multiplexes.
fn loopClient(
    io: std.Io,
    allocator: std.mem.Allocator,
    server_locator: model.PeerLocator,
    warmup: usize,
    calls: usize,
    sync: *LoopSync,
) anyerror!i128 {
    // Release the coordinator even if a client never reaches the barrier.
    // Its future carries the error, so this run cannot publish a rate.
    errdefer sync.ready.set(io);
    var endpoint: Endpoint = undefined;
    try endpoint.init(io, allocator, null);
    defer endpoint.deinit();
    const session = try driver.connect(allocator, io, endpoint.transports(), server_locator, .ephemeral, opts);
    defer session.deinit();
    const greeter = try session.fetch("greeter");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (0..warmup) |_| {
        _ = arena_state.reset(.retain_capacity);
        if (!call_shapes.expected(.greet, call_shapes.readReply(.greet, try call_shapes.callOnce(session, greeter, .greet, arena)))) return error.WrongReply;
    }

    if (sync.warm.fetchAdd(1, .acq_rel) + 1 == loop_conns) sync.ready.set(io);
    sync.go.waitUncancelable(io);

    for (0..calls) |_| {
        _ = arena_state.reset(.retain_capacity);
        if (!call_shapes.expected(.greet, call_shapes.readReply(.greet, try call_shapes.callOnce(session, greeter, .greet, arena)))) return error.WrongReply;
    }
    // Take the reading before the deferred session and endpoint teardown.
    return nowNs(io);
}

/// Aggregate round-trip throughput when one Server thread serves `loop_conns`
/// connections at once. Prints one `loop` line. The serial bench's per-stream
/// reciprocal is the contrast the page draws.
fn benchIrohLoop(io: std.Io, allocator: std.mem.Allocator, warmup: usize, calls: usize) !void {
    const server_seed: [32]u8 = @splat(0x62);
    var server_endpoint: Endpoint = undefined;
    try server_endpoint.init(io, allocator, &server_seed);
    defer server_endpoint.deinit();
    var server = try server_endpoint.listen(io, allocator, server_seed);
    defer server.deinit();
    var id_buf: [iroh.node_id_len]u8 = undefined;
    const server_locator = server_endpoint.locator(&id_buf);

    var done = std.atomic.Value(bool).init(false);
    var serving = try io.concurrent(serve, .{ server, &done });

    var sync = LoopSync{};
    var futures: [loop_conns]@TypeOf(io.concurrent(loopClient, .{ io, allocator, server_locator, warmup, calls, &sync }) catch unreachable) = undefined;
    var started: usize = 0;
    var first_err: ?anyerror = null;
    while (started < loop_conns) : (started += 1) {
        futures[started] = io.concurrent(loopClient, .{ io, allocator, server_locator, warmup, calls, &sync }) catch |err| {
            first_err = err;
            break;
        };
    }

    // Every client connected and warm: open the gate and time the overlapped
    // calls. A client that fails before the barrier ends the wait early.
    if (first_err == null) sync.ready.waitUncancelable(io);
    const t0 = nowNs(io);
    sync.go.set(io);
    var t1 = t0;

    for (futures[0..started]) |*f| {
        if (f.await(io)) |finished| {
            t1 = @max(t1, finished);
        } else |err| {
            if (first_err == null) first_err = err;
        }
    }

    done.store(true, .release);
    const served = serving.await(io);
    if (first_err) |err| return err;
    try served;

    const total: u64 = @intCast(loop_conns * calls);
    const secs: f64 = @as(f64, @floatFromInt(t1 - t0)) / 1_000_000_000.0;
    const rps: f64 = if (secs > 0) @as(f64, @floatFromInt(total)) / secs else 0;
    std.debug.print(
        "loop transport=iroh conns={d} calls_each={d} aggregate_rps={d:.0} mode={s}\n",
        .{ loop_conns, calls, rps, @tagName(builtin.optimize) },
    );
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next(); // program name
    var smoke = false;
    var readings: usize = 64;
    var transport: Transport = .all;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) {
            smoke = true;
        } else if (std.mem.startsWith(u8, arg, "--transport=")) {
            transport = std.meta.stringToEnum(Transport, arg["--transport=".len..]) orelse return error.UnknownTransport;
        } else if (std.mem.startsWith(u8, arg, "--row=")) {
            row = std.meta.stringToEnum(Row, arg["--row=".len..]) orelse return error.UnknownRow;
        } else if (std.mem.startsWith(u8, arg, "--frame-cap=")) {
            opts.frame_cap = try std.fmt.parseInt(usize, arg["--frame-cap=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--readings=")) {
            readings = try std.fmt.parseInt(usize, arg["--readings=".len..], 10);
            if (readings > call_shapes.max_readings) return error.TooManyReadings;
        } else if (std.mem.startsWith(u8, arg, "--codec=")) {
            opts.codec = std.meta.stringToEnum(model.CodecId, arg["--codec=".len..]) orelse return error.UnknownCodec;
        } else if (std.mem.startsWith(u8, arg, "--busy-poll-us=")) {
            const us = try std.fmt.parseInt(u64, arg["--busy-poll-us=".len..], 10);
            opts.busy_poll_ns = us * std.time.ns_per_us;
        } else if (std.mem.startsWith(u8, arg, "--idle=")) {
            idle = try std.fmt.parseInt(usize, arg["--idle=".len..], 10);
            if (idle > max_idle) return error.TooManyIdleSessions;
        } else if (std.mem.eql(u8, arg, "--idle-held")) {
            idle_held = true;
        } else if (std.mem.startsWith(u8, arg, "--pin=")) {
            pin = try affinity.parsePair(arg["--pin=".len..]);
        } else {
            return error.UnknownArgument;
        }
    }
    if (idle_held and opts.frame_cap <= call_shapes.blob_bytes) return error.FrameCapBelowBlob;
    const values = try allocator.alloc(i64, readings);
    defer allocator.free(values);
    call_shapes.prepare(values);
    if (pin) |cores| try affinity.pinThread(cores[0]);

    const calls: usize = if (smoke) 200 else 3000;
    const warmup: usize = if (smoke) 50 else 300;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const samples = try allocator.alloc(u64, calls);
    defer allocator.free(samples);

    const opening = row == .@"session-open" or row == .@"session-stages";
    if (opening and transport != .all and transport != .tcp and transport != .@"noise-tcp") return error.UnsupportedSessionTransport;
    if (transport == .all or transport == .tcp) try benchTcp(io, allocator, warmup, samples);
    if (transport == .all or transport == .@"noise-tcp") try benchNoiseTcp(io, allocator, warmup, samples);
    if (opening) return;
    if (transport == .all or transport == .inproc) try benchInproc(io, allocator, warmup, samples);
    if (transport == .all or transport == .iroh) try benchIroh(io, allocator, warmup, samples);

    // iroh's design point: aggregate throughput with many connections on one
    // serving thread, the contrast to the serial single-stream number above.
    const loop_calls: usize = if (smoke) 50 else 300;
    const loop_warmup: usize = if (smoke) 5 else 20;
    if (transport == .all or transport == .@"iroh-loop") try benchIrohLoop(io, allocator, loop_warmup, loop_calls);
}

/// `--transport=<transport>` runs one transport alone. The default runs every
/// transport.
const Transport = enum { all, tcp, @"noise-tcp", inproc, iroh, @"iroh-loop" };
