//! Child-process halves of the live peer-scaling measurement.
//!
//! The coordinator keeps server and load-side RSS distinct by spawning one
//! process for each half, and neither gives a connection a thread of its own.
//! The server half runs the product path: `driver.HostRuntime` shards serving
//! TCP through a completion resident. Each load shard opens one connection
//! at a time, keeping each independent byte-fed Host and socket until release.
//! The clear and sealed runs use the same fetch and verified call.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const crypto = glowcap.crypto;
const model = glowcap.ocapn.model;
const net = glowcap.net;
const tcp = net.tcp;

const Host = driver.core.Host;
const TcpResident = net.completion_resident.Resident(net.Backend, tcp.CompletionPolicy(net.Backend));

const frame_cap: usize = 4096;
pub const Transport = enum {
    tcp,
    @"noise-tcp",

    pub fn profile(self: Transport) model.transport.Metadata {
        return switch (self) {
            .tcp => model.transport.Known.tcp.metadata(),
            .@"noise-tcp" => model.transport.Known.noise_tcp.metadata(),
        };
    }
};

const greeting = "peer-scaling live";

const Greeter = struct {
    pub fn handle(_: *Greeter, ht: *driver.HostTurn, selector: ?[]const u8, args: driver.Args) !driver.Value {
        defer ht.releaseArguments(args);
        const verb = selector orelse return error.NoSuchMethod;
        if (!std.mem.eql(u8, verb, "greet")) return error.NoSuchMethod;
        return .{ .string = greeting };
    }
};

// Public fixture identity shared by all server shards. Every session
// root and every load-side identity comes from fresh entropy.
const server_identity: [crypto.seed_bytes]u8 = @splat(0x53);

/// A shard's Host admits exactly the sessions the coordinator assigns it, so
/// the run measures the session cap at the bound a service would set.
fn hostOptions(max_sessions: usize) Host.Options {
    return .{
        .thread_policy = driver.checked_threads,
        .limits = .{ .max_frame_bytes = frame_cap },
        .max_sessions = max_sessions,
    };
}

fn shardQuota(total: usize, shards: usize, shard: usize) usize {
    return total / shards + @intFromBool(shard < total % shards);
}

fn waitForRelease(io: std.Io) !void {
    var buf: [32]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &buf);
    _ = try reader.interface.takeDelimiterInclusive('\n');
}

const ServerShared = struct {
    stop: std.atomic.Value(bool) = .init(false),
};

/// One `HostRuntime` over its own Host and TCP completion resident. Every
/// shard shares the Host identity, as one service spread across cores would.
const ServerShard = struct {
    /// The count the Host allocates through when the run measures it. It
    /// refuses nothing, so the run reports what a memory limit would count.
    memory: glowcap.foundation.pressure.Allocator,
    host: Host,
    resident: TcpResident,
    runtime: driver.HostRuntime,
    shared: *ServerShared,
    opened_count: usize,
    port: u16,
    loop_error: ?anyerror = null,

    const listener_tag: u64 = 1;

    fn acceptObserver(self: *ServerShard) driver.HostRuntime.SessionAcceptObserver {
        return .{ .ctx = self, .opened = opened, .failed = failed };
    }

    fn opened(ctx: *anyopaque, _: u64, _: *driver.core.HostSession) anyerror!void {
        const self: *ServerShard = @ptrCast(@alignCast(ctx));
        self.opened_count += 1;
    }

    fn failed(ctx: *anyopaque, _: u64, failure: driver.OperationFailure) void {
        const self: *ServerShard = @ptrCast(@alignCast(ctx));
        if (self.loop_error == null) self.loop_error = failure.chain.cause;
    }

    fn init(
        self: *ServerShard,
        allocator: std.mem.Allocator,
        io: std.Io,
        shared: *ServerShared,
        transport: Transport,
        quota: usize,
        counted: bool,
    ) !void {
        self.memory = .counting(allocator);
        var root: [crypto.seed_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &root);
        try io.randomSecure(&root);
        self.host = if (counted)
            try Host.initLimited(&self.memory, server_identity, root, hostOptions(quota))
        else
            try Host.init(allocator, server_identity, root, hostOptions(quota));
        errdefer self.host.deinit();
        self.shared = shared;
        self.opened_count = 0;
        self.loop_error = null;
        self.resident = try TcpResident.init(allocator, try net.Backend.init(allocator, 256, 256, frame_cap), .{});
        errdefer retireResident(&self.resident);
        self.runtime = try driver.HostRuntime.initWithCore(allocator, io, &self.host, .{}, .{
            .max_pending_opens = 2,
            .handshake = .{ .ms = 30_000 },
            .settle = .{ .ms = 30_000 },
        });
        errdefer self.runtime.deinit();
        _ = try self.runtime.addResident(transport.profile(), self.resident.resident());
        try self.runtime.publish("greeter", Greeter, .{});

        // Until activation takes them, the listener and its prepared locator
        // are this function's to release.
        var listener = try self.runtime.bindListener(transport.profile().symbol, "127.0.0.1:0", .{});
        var owns_listener = true;
        errdefer if (owns_listener) {
            if (self.runtime.closeListener(&listener)) |failure| self.runtime.noteTerminalOperationFailure(failure);
        };
        var prepared = switch (self.runtime.prepareListenerLocatorOutcome(&listener)) {
            .ready => |value| value,
            .failed => |failure| return failure.cause,
        };
        var owns_prepared = true;
        defer if (owns_prepared) prepared.deinit(allocator);
        self.port = (try tcp.DialResolver.resolve(prepared.value)).getPort();
        try self.runtime.activateOwnedListener(&listener, &prepared, listener_tag, self.acceptObserver());
        owns_listener = false;
        owns_prepared = false;
        if (!try self.runtime.selectOwnedListener(listener_tag)) return error.ListenerNotSelected;
    }

    fn run(self: *ServerShard) void {
        while (!self.shared.stop.load(.acquire)) {
            _ = self.runtime.stepAny(20) catch |err| {
                self.loop_error = if (err == error.LoopTerminal) self.runtime.terminalFailure().?.chain.cause else err;
                return;
            };
        }
    }

    // After the last pump and before teardown, every admitted session
    // must still have a transport and an open protocol on that transport.
    fn verifyLive(self: *ServerShard, quota: usize) !void {
        if (self.loop_error) |err| return err;
        if (self.opened_count != quota or self.runtime.resident_wires.count() != quota)
            return error.LiveConnectShortfall;
        var wires = self.runtime.resident_wires.valueIterator();
        while (wires.next()) |wire| if (!wire.*.session.wireLive()) return error.LiveSessionClosed;
    }

    fn deinit(self: *ServerShard) void {
        self.runtime.deinit();
        retireResident(&self.resident);
        self.host.deinit();
    }
};

/// The resident outlives its runtime and retires the operations it still owes.
fn retireResident(resident: *TcpResident) void {
    resident.closeAndDrain(5_000) catch |err| std.debug.panic("TCP completion resident drain failed: {t}", .{err});
    resident.deinit();
}

const ClientGroup = struct {
    stop: std.atomic.Value(bool) = .init(false),
    release: std.Io.Event = .unset,
};

const Client = struct {
    host: Host,
    socket: tcp.RawConnection,

    fn open(self: *Client, io: std.Io, allocator: std.mem.Allocator, address: std.Io.net.IpAddress, locator: model.PeerLocator) !void {
        var seeds: [2][crypto.seed_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&seeds));
        try io.randomSecure(std.mem.asBytes(&seeds));
        self.host = try Host.init(allocator, seeds[0], seeds[1], hostOptions(1));
        errdefer self.host.deinit();
        const session = try self.host.openDialedEnsuringLocator(locator);
        self.socket = try tcp.connectRaw(io, address, &.{}, &.{}, .{});
        errdefer self.socket.close();
        try self.drive(session, null);
        try self.drive(session, try self.host.fetch(session, "greeter"));
    }

    // Only one question is outstanding. Use the fetched capability while
    // its settlement still owns it, before the next action releases it.
    fn drive(self: *Client, session: *driver.core.HostSession, fetch: ?u64) !void {
        var call: ?u64 = null;
        var verified = false;
        var buf: [16384]u8 = undefined;
        while (true) {
            while (try self.host.nextAction()) |action| switch (action) {
                .flush, .resume_work => {},
                .settled => |reply| {
                    if (verified) return error.ExtraSettlement;
                    if (call) |expected| {
                        if (expected != reply.vow_id or reply.value != .string or
                            !std.mem.eql(u8, reply.value.string, greeting)) return error.WrongGreeting;
                        try self.host.vowRelease(expected);
                        verified = true;
                        continue;
                    }
                    if (fetch != reply.vow_id or reply.value != .capability) return error.InvalidGreeter;
                    call = try self.host.sendCapability(session, reply.value.capability, .{ .verb = "greet", .args = &.{} });
                    try self.host.vowRelease(reply.vow_id);
                },
                .failed, .close => return error.LiveCallFailed,
                else => return error.UnexpectedLiveAction,
            };
            while (try session.takeStreamOutbound()) |packet| {
                var frame = packet.payload;
                defer frame.deinit();
                if (packet.prefix_len != 0) try self.socket.writeAll(packet.prefixBytes());
                try self.socket.writeAll(frame.bytes());
            }
            if ((fetch == null or verified) and session.wireLive()) return;
            if (session.owesInput()) {
                try session.resumeFeed();
                continue;
            }
            var fds = [_]std.posix.pollfd{.{ .fd = self.socket.readinessFd(), .events = std.posix.POLL.IN, .revents = 0 }};
            if (try net.poll.wait(&fds, 30_000) == 0) return error.LiveReadTimeout;
            const n = try self.socket.read(&buf);
            if (n == 0) return error.EndOfStream;
            try self.host.feedBytes(session, buf[0..n]);
        }
    }

    fn deinit(self: *Client) void {
        self.socket.close();
        self.host.deinit();
    }
};

const ClientShard = struct {
    ready: std.Io.Event = .unset,
    failure: ?anyerror = null,

    fn run(self: *ClientShard, io: std.Io, allocator: std.mem.Allocator, group: *ClientGroup, port: u16, quota: usize, key: ?[]const u8) void {
        self.serve(io, allocator, group, port, quota, key) catch |err| {
            self.failure = err;
            group.stop.store(true, .release);
            self.ready.set(io);
        };
    }

    fn serve(self: *ClientShard, io: std.Io, allocator: std.mem.Allocator, group: *ClientGroup, port: u16, quota: usize, key: ?[]const u8) !void {
        const address = try tcp.parseHostPort("127.0.0.1", port);
        var buf: [tcp.designator_buf_len]u8 = undefined;
        const locator: model.PeerLocator = if (key) |designator| .{
            .transport = model.transport.noise_tcp,
            .designator = designator,
            .hints = model.Hints.emptyFalse(),
        } else tcp.locatorFromAddress(&buf, address);
        const clients = try allocator.alloc(Client, quota);
        defer allocator.free(clients);
        var held: usize = 0;
        defer for (clients[0..held]) |*client| client.deinit();
        for (clients) |*client| {
            if (group.stop.load(.acquire)) return error.SiblingFailed;
            try client.open(io, allocator, address, locator);
            held += 1;
        }
        self.ready.set(io);
        group.release.waitUncancelable(io);
    }
};

pub fn runServer(io: std.Io, allocator: std.mem.Allocator, total: usize, shard_count: usize, counted: bool, transport: Transport) !void {
    if (total == 0 or shard_count == 0 or shard_count > total) return error.InvalidLiveShape;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const worker_io = threaded.io();

    var shared = ServerShared{};
    const shards = try allocator.alloc(ServerShard, shard_count);
    defer allocator.free(shards);
    const Future = @TypeOf(worker_io.concurrent(ServerShard.run, .{&shards[0]}) catch unreachable);
    const futures = try allocator.alloc(Future, shard_count);
    defer allocator.free(futures);

    var initialized: usize = 0;
    errdefer for (shards[0..initialized]) |*shard| shard.deinit();
    while (initialized < shard_count) : (initialized += 1) {
        try shards[initialized].init(allocator, worker_io, &shared, transport, shardQuota(total, shard_count, initialized), counted);
    }
    // What the Hosts hold before any session, which is not a session's cost.
    var base_bytes: u64 = 0;
    for (shards) |*shard| base_bytes += shard.memory.allocated();
    var started: usize = 0;
    errdefer {
        shared.stop.store(true, .release);
        for (futures[0..started]) |*future| future.await(worker_io);
    }
    while (started < shard_count) : (started += 1) {
        futures[started] = try worker_io.concurrent(ServerShard.run, .{&shards[started]});
    }

    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout.interface.writeAll("PORTS ");
    for (shards, 0..) |*shard, i| {
        if (i != 0) try stdout.interface.writeByte(',');
        try stdout.interface.print("{d}", .{shard.port});
    }
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();

    try waitForRelease(io);
    shared.stop.store(true, .release);
    for (futures) |*future| future.await(worker_io);
    started = 0;
    for (shards, 0..) |*shard, i| try shard.verifyLive(shardQuota(total, shard_count, i));
    if (counted) {
        var bytes: u64 = 0;
        for (shards) |*shard| bytes += shard.memory.allocated();
        try stdout.interface.print("COUNTED {d}\n", .{bytes - base_bytes});
        try stdout.interface.flush();
    }
    for (shards) |*shard| shard.deinit();
    initialized = 0;
}

pub fn runClient(
    io: std.Io,
    allocator: std.mem.Allocator,
    total: usize,
    ports: []const u16,
    transport: Transport,
) !void {
    if (total == 0 or ports.len == 0 or ports.len > total) return error.InvalidLiveShape;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const worker_io = threaded.io();

    const shards = try allocator.alloc(ClientShard, ports.len);
    defer allocator.free(shards);
    var group: ClientGroup = .{};
    const key = if (transport == .@"noise-tcp") try driver.core.sealedDesignatorFromSeed(allocator, server_identity) else null;
    const Future = std.Io.Future(void);
    const futures = try allocator.alloc(Future, ports.len);
    defer allocator.free(futures);

    var stdout_buf: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout.interface.writeAll("CLIENT_BASE\n");
    try stdout.interface.flush();
    try waitForRelease(io);

    var started: usize = 0;
    defer {
        group.stop.store(true, .release);
        group.release.set(worker_io);
        for (futures[0..started]) |*future| future.await(worker_io);
    }
    for (shards, ports, futures, 0..) |*shard, port, *future, index| {
        shard.* = .{};
        const quota = shardQuota(total, ports.len, index);
        future.* = try worker_io.concurrent(ClientShard.run, .{ shard, worker_io, allocator, &group, port, quota, if (key) |*k| k else null });
        started += 1;
    }
    for (shards) |*shard| {
        shard.ready.waitUncancelable(worker_io);
        if (shard.failure) |err| return err;
    }

    try stdout.interface.print("CLIENT_READY {d}\n", .{total});
    try stdout.interface.flush();

    try waitForRelease(io);
}
