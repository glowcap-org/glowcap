//! Physical connects for one identity dial can race. Only the selected
//! carrier sends a CapTP hello. Another ready carrier can take over after
//! the first fails, even if its close completes after the handshake budget.
//! A successful handshake cancels the standby and still serves a fetch.

const std = @import("std");
const glowcap = @import("glowcap");
const fixtures = @import("residents.zig");
const RawPartner = @import("../host_runtime_step/raw_partner.zig").RawPartner;
const Treasure = @import("../host_runtime_step/harness.zig").Treasure;
const test_host = @import("../../support/core_host.zig");
const SteppedClock = @import("../../support/stepped_clock.zig").SteppedClock;

const model = glowcap.ocapn.model;
const driver = glowcap.driver;
const net = glowcap.net;
const Resident = fixtures.AcceptOwnershipResident;
const allocator = std.testing.allocator;
const partner_seed: [32]u8 = @splat(0x62);

const Route = struct {
    resident: Resident,
    written: std.ArrayList(u8) = .empty,

    fn init() !Route {
        return .{ .resident = try Resident.init() };
    }

    fn add(self: *Route, runtime: *driver.HostRuntime, transport: model.transport.Known) !void {
        self.resident.hold_connect = true;
        self.resident.connect_succeeds = true;
        self.resident.dial_transport = transport.metadata().symbol;
        self.resident.written = &self.written;
        _ = try runtime.addResident(transport.metadata(), self.resident.multiplexedResident());
    }

    fn deinit(self: *Route) void {
        self.resident.deinit();
        self.written.deinit(allocator);
    }

    fn signal(self: *Route, subject: usize, events: u32) !void {
        self.resident.held_record = .{ .subject = subject, .events = events };
        _ = try self.resident.wake.nudge();
    }

    fn connected(self: *Route) !void {
        try self.signal(self.resident.pending_connect orelse return error.DialNotStarted, net.multiplexed_resident.ev_connect);
    }

    fn closed(self: *Route) !void {
        try self.signal(Resident.conn_id, net.multiplexed_resident.ev_closed);
    }

    fn receive(self: *Route, bytes: []const u8) !void {
        self.resident.read_once = bytes;
        try self.signal(Resident.conn_id, net.multiplexed_resident.ev_readable);
    }

    fn sentHello(self: *const Route) bool {
        return self.written.items.len != 0;
    }
};

fn identityUri() ![]u8 {
    const partner = glowcap.crypto.SecretKey.fromSeed(partner_seed).publicKey();
    const key = partner.toDesignator();
    // The relay route never seals in these tests, so its name's fingerprint
    // is a stand-in.
    const sealed_name = @import("../../support/sealed_ends.zig").nameOnlyDesignator(partner);
    return allocator.print(
        "ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh%7Cocapn%3A%2F%2F{s}.noise-relay",
        .{ &key, &key, &sealed_name },
    );
}

fn start(io: std.Io, iroh: *Route, relay: *Route) !driver.HostRuntime {
    var config = fixtures.opts;
    config.captp_version = .next;
    config.features = model.FeatureSet.full().forCaptpVersion(.next);
    config.dial_retry = .{ .max_attempts = 2, .retry_interval_ms = 0 };
    var runtime = try driver.HostRuntime.init(allocator, io, .{}, .ephemeral, config);
    errdefer runtime.deinit();
    try iroh.add(&runtime, .iroh);
    try relay.add(&runtime, .noise_relay);
    try runtime.core.ensureAdvertisedLocator(model.transport.iroh);

    const locator = try identityUri();
    defer allocator.free(locator);
    _ = try runtime.core.node.stageDial(locator);
    return runtime;
}

fn step(runtime: *driver.HostRuntime) !void {
    for (0..8) |_| _ = try runtime.stepAny(0);
}

test "identity routes race transport connects with one CapTP handshake at a time" {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var iroh = try Route.init();
    defer iroh.deinit();
    var relay = try Route.init();
    defer relay.deinit();
    var runtime = try start(threaded.io(), &iroh, &relay);
    defer runtime.deinit();
    try step(&runtime);
    try std.testing.expectEqual(@as(usize, 1), iroh.resident.dial_starts);
    try std.testing.expectEqual(@as(usize, 1), relay.resident.dial_starts);
    try iroh.connected();
    try relay.connected();
    try step(&runtime);
    const hello_count = @as(usize, @intFromBool(iroh.sentHello())) + @intFromBool(relay.sentHello());
    try std.testing.expectEqual(@as(usize, 1), hello_count);

    const first = if (iroh.sentHello()) &iroh else &relay;
    try first.closed();
    try step(&runtime);
    // The ready standby sends its hello without another connect notification.
    try std.testing.expect(iroh.sentHello() and relay.sentHello());
    try std.testing.expectEqual(@as(usize, 1), iroh.resident.dial_starts);
    try std.testing.expectEqual(@as(usize, 1), relay.resident.dial_starts);
}

test "an identity route reports a synchronously closed standby in the takeover step" {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var iroh = try Route.init();
    defer iroh.deinit();
    var relay = try Route.init();
    defer relay.deinit();
    var runtime = try start(threaded.io(), &iroh, &relay);
    defer runtime.deinit();
    try step(&runtime);
    try iroh.connected();
    try step(&runtime);
    try relay.connected();
    try step(&runtime);
    try std.testing.expect(iroh.sentHello() and !relay.sentHello());

    relay.resident.read_result = 0;
    try iroh.closed();
    _ = try runtime.stepAny(0);
    try std.testing.expect(relay.sentHello());
    try std.testing.expectEqual(@as(usize, 0), runtime.core.node.pendingDialCount());
}

test "a ready identity route wakes after the action drain commits the lead failure" {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const clock = SteppedClock.init(threaded.io(), 0, 0);
    var iroh = try Route.init();
    defer iroh.deinit();
    var relay = try Route.init();
    defer relay.deinit();
    var runtime = try start(clock.io(), &iroh, &relay);
    defer runtime.deinit();
    try step(&runtime);
    try iroh.connected();
    try step(&runtime);
    try relay.connected();
    try step(&runtime);

    runtime.core.memory_retry_due_ms = runtime.nowMs() + 100;
    try iroh.closed();
    try step(&runtime);
    try std.testing.expect(!relay.sentHello());
    clock.advanceMs(100);
    try runtime.drainActions();
    try std.testing.expect(!relay.sentHello());
    try std.testing.expectEqual(@as(i32, 0), runtime.stepWaitMs());
    _ = try runtime.stepAny(0);
    try std.testing.expect(relay.sentHello());
}

test "a ready identity route waits for the timed-out handshake's bounded carrier close" {
    try expectTimeoutFallback(.completed);
    try expectTimeoutFallback(.deadline);
    try expectTimeoutFallback(.blocked_hello);
}

fn expectTimeoutFallback(close: enum { completed, deadline, blocked_hello }) !void {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const clock = SteppedClock.init(threaded.io(), 0, 0);
    var iroh = try Route.init();
    defer iroh.deinit();
    var relay = try Route.init();
    defer relay.deinit();
    iroh.resident.parking = close == .deadline;
    relay.resident.parking = close == .deadline;
    var runtime = try start(clock.io(), &iroh, &relay);
    defer runtime.deinit();
    try step(&runtime);
    try iroh.connected();
    try step(&runtime);
    try relay.connected();
    try step(&runtime);
    try std.testing.expect(iroh.sentHello() and !relay.sentHello());

    iroh.resident.close_pending = true;
    clock.advanceMs(10_000);
    try step(&runtime);
    try std.testing.expect(iroh.resident.close_calls != 0);
    try std.testing.expect(!relay.sentHello());

    relay.resident.write_blocked = close == .blocked_hello;
    switch (close) {
        .completed, .blocked_hello => {
            iroh.resident.close_pending = false;
            try iroh.closed();
        },
        .deadline => {
            clock.advanceMs(5_000);
            iroh.resident.park_timeout_ms = null;
            _ = try runtime.stepAny(-1);
            try std.testing.expectEqual(@as(?i32, 0), iroh.resident.park_timeout_ms);
            try std.testing.expect(relay.sentHello());
        },
    }
    try step(&runtime);
    try std.testing.expect(relay.resident.pending_connect == null);
    try std.testing.expectEqual(close != .blocked_hello, relay.sentHello());
    try std.testing.expectEqual(@as(usize, 1), relay.resident.dial_starts);

    if (close == .deadline) {
        // A provider without abort still owns the detached close.
        try std.testing.expect(runtime.retiring_wires != null);
        iroh.resident.close_pending = false;
        try iroh.closed();
        try step(&runtime);
        try std.testing.expect(runtime.retiring_wires == null);
        try std.testing.expect(runtime.terminalFailure() == null);
    }

    // The last route has no sibling to protect, so its timeout reports at once.
    relay.resident.close_pending = true;
    relay.resident.write_blocked = false;
    clock.advanceMs(10_000);
    try step(&runtime);
    try std.testing.expectEqual(@as(usize, 0), runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(close != .blocked_hello, relay.sentHello());
    try std.testing.expect(runtime.retiring_wires != null);
    relay.resident.close_pending = false;
    try relay.closed();
    try step(&runtime);
    try std.testing.expect(runtime.retiring_wires == null);
    try std.testing.expect(runtime.release_failure == null);
}

test "a writable wake at the identity route deadline cannot flush a blocked hello" {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const clock = SteppedClock.init(threaded.io(), 0, 0);
    var iroh = try Route.init();
    defer iroh.deinit();
    var relay = try Route.init();
    defer relay.deinit();
    var runtime = try start(clock.io(), &iroh, &relay);
    defer runtime.deinit();
    try step(&runtime);
    iroh.resident.write_blocked = true;
    try iroh.connected();
    try step(&runtime);
    try relay.connected();
    try step(&runtime);

    const Wake = struct {
        route: *Route,
        clock: *const SteppedClock,

        fn atDeadline(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.route.resident.before_wait_hook = null;
            self.clock.advanceMs(10_000);
            self.route.resident.write_blocked = false;
            self.route.signal(Resident.conn_id, net.multiplexed_resident.ev_writable) catch unreachable;
        }
    };
    var wake: Wake = .{ .route = &iroh, .clock = &clock };
    iroh.resident.before_wait_ctx = &wake;
    iroh.resident.before_wait_hook = Wake.atDeadline;
    _ = try runtime.stepAny(50);
    try std.testing.expect(iroh.resident.before_wait_hook == null);
    try std.testing.expect(!iroh.sentHello());
    try step(&runtime);
    try std.testing.expect(relay.sentHello());
}

test "an authenticated identity route cancels its ready standby and stays usable" {
    try exerciseAuthenticatedRoute(false);
}

test "an authenticated identity route that closes before adoption releases its standby" {
    try exerciseAuthenticatedRoute(true);
}

fn exerciseAuthenticatedRoute(close_before_adoption: bool) !void {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const clock = SteppedClock.init(threaded.io(), 0, 0);
    var iroh = try Route.init();
    defer iroh.deinit();
    var relay = try Route.init();
    defer relay.deinit();
    var runtime = try start(clock.io(), &iroh, &relay);
    defer runtime.deinit();

    var host = test_host.init(allocator, partner_seed, .{
        .thread_policy = .unchecked,
        .captp_version = .next,
    });
    defer host.deinit();
    try host.ensureAdvertisedLocator(model.transport.iroh);
    _ = try host.publish("treasure", driver.core.Hosting(Treasure), .{ .inner = .{} });
    const partner = try host.openAcceptedAdvertised(model.transport.iroh);
    iroh.resident.remote_key = host.node.publicKey();
    try step(&runtime);
    try iroh.connected();
    try step(&runtime);
    const standby_request = relay.resident.pending_connect orelse return error.DialNotStarted;
    try relay.connected();
    try step(&runtime);
    try std.testing.expect(iroh.sentHello() and !relay.sentHello());

    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(allocator);
    try host.feedBytes(partner, iroh.written.items);
    iroh.written.clearRetainingCapacity();
    try RawPartner.takeSessionWire(allocator, partner, &reply);
    if (close_before_adoption) runtime.core.memory_retry_due_ms = runtime.nowMs() + 100;
    try iroh.receive(reply.items);
    try step(&runtime);
    if (close_before_adoption) {
        iroh.resident.close_pending = true;
        try iroh.closed();
        try step(&runtime);
        try std.testing.expect(!relay.sentHello());
        clock.advanceMs(100);
        try step(&runtime);
        try std.testing.expect(!relay.sentHello());
        clock.advanceMs(5_000);
        try step(&runtime);
        try std.testing.expect(relay.sentHello());
        try std.testing.expect(runtime.retiring_wires != null);
        iroh.resident.close_pending = false;
        try iroh.closed();
        try step(&runtime);
        try std.testing.expect(runtime.retiring_wires == null);
        return;
    }
    try std.testing.expectEqual(@as(usize, 0), runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 1), relay.resident.cancel_connect_calls);
    try std.testing.expect(relay.resident.pending_connect == null);

    try relay.signal(standby_request, net.multiplexed_resident.ev_connect);
    try step(&runtime);
    try std.testing.expect(!relay.sentHello());

    const uri = try identityUri();
    defer allocator.free(uri);
    const cached = try runtime.core.node.stageDial(uri);
    try std.testing.expect(cached == .open);
    const winner = runtime.core.sessionForPeer(cached.open) orelse return error.WinnerMissing;
    try std.testing.expectEqualStrings(model.transport.iroh, winner.transportName());
    const locator = try model.uri.parsePeer(allocator, uri);
    defer model.freePeerLocator(allocator, locator);
    const access = try runtime.core.enlivenCapability(allocator, .{
        .peer = locator,
        .swissnum = "treasure",
    });
    defer access.deinit();
    try step(&runtime);
    try host.feedBytes(partner, iroh.written.items);
    reply.clearRetainingCapacity();
    try RawPartner.takeSessionWire(allocator, partner, &reply);
    try iroh.receive(reply.items);
    try step(&runtime);
    try std.testing.expect(access.result() == .ready);
    try std.testing.expectEqual(@as(usize, 1), iroh.resident.dial_starts);
}

test "an identity route transport retry waits for the other route's handshake" {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var iroh = try Route.init();
    defer iroh.deinit();
    var relay = try Route.init();
    defer relay.deinit();
    var runtime = try start(threaded.io(), &iroh, &relay);
    defer runtime.deinit();
    try step(&runtime);
    iroh.resident.connect_succeeds = false;
    try iroh.connected();
    try step(&runtime);
    try std.testing.expectEqual(@as(usize, 2), iroh.resident.dial_starts);

    try relay.connected();
    try step(&runtime);
    try std.testing.expect(relay.sentHello());
    iroh.resident.connect_succeeds = true;
    try iroh.connected();
    try step(&runtime);
    try std.testing.expect(!iroh.sentHello());

    try relay.closed();
    try step(&runtime);
    try std.testing.expect(iroh.sentHello());
    try std.testing.expectEqual(@as(usize, 2), iroh.resident.dial_starts);
}
