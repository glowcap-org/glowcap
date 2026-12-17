//! Blocking enlivenment follows the core's select-or-dial decision. A
//! decision blocked by another plan's dial or by a finishing exporter waits
//! until a new decision differs and takes it, and `settle` bounds the whole
//! call, including the dial it starts.

const std = @import("std");
const glowcap = @import("glowcap");
const wait = @import("../../support/wait.zig");
const harness = @import("harness.zig");
const fx = @import("open_fixture.zig");
const Echo = @import("../host_runtime_multiplexed/echo.zig").EchoServer("decided exporter");

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const crypto = glowcap.crypto;
const net = glowcap.net;
const Fixture = fx.Fixture;
const residents = @import("../host_runtime_multiplexed/residents.zig");

/// `peer` with one alternative route, written into `entries`.
fn withAlternative(peer: model.PeerLocator, entries: *[1]model.HintEntry, alternative: []const u8) model.PeerLocator {
    entries.* = .{.{ .name = model.transport.hint_alt_locators, .value = .{ .string = alternative } }};
    var hinted = peer;
    hinted.hints = .{ .entries = entries };
    return hinted;
}

const max_served = 2;

/// Accept up to `sessions` sessions and serve them together on the server's
/// shared runtime until the test stops it, so a finishing session can overlap
/// the next one.
fn serveAll(server: *driver.Server, done: *std.atomic.Value(bool), sessions: usize) anyerror!void {
    var served: [max_served]*driver.Session = undefined;
    var count: usize = 0;
    defer for (served[0..count]) |session| session.deinit();
    while (!done.load(.acquire)) {
        if (!try server.waitAcceptable(20) or count == sessions) continue;
        const session = try server.accept();
        served[count] = session;
        count += 1;
        _ = try session.publish("echo", Echo.Echo, .{});
        try session.attend();
    }
}

const Served = struct {
    threaded: std.Io.Threaded,
    server: *driver.Server,
    runtime: driver.HostRuntime,
    done: std.atomic.Value(bool) = .init(false),
    serving: ?std.Io.Future(anyerror!void) = null,

    fn start(self: *Served, comptime symbol: anytype, transport: []const u8, identity: driver.Identity, opts: driver.SessionOptions) !void {
        const allocator = std.testing.allocator;
        self.* = .{ .threaded = std.Io.Threaded.init(allocator, .{}), .server = undefined, .runtime = undefined };
        const io = self.threaded.io();
        self.server = try driver.listen(allocator, io, .{ .symbols = &.{symbol} }, transport, .{ .designator = "127.0.0.1:0" }, identity, opts);
        self.runtime = try driver.HostRuntime.init(allocator, io, .{ .symbols = &.{symbol} }, .ephemeral, opts);
    }

    fn serve(self: *Served, sessions: usize) !void {
        std.debug.assert(sessions <= max_served);
        self.serving = try self.threaded.io().concurrent(serveAll, .{ self.server, &self.done, sessions });
    }

    fn stop(self: *Served) void {
        self.done.store(true, .release);
        if (self.serving) |*serving| wait.joinedUnwinding("decided exporter", serving.await(self.threaded.io()));
        self.runtime.deinit();
        self.server.deinit();
        self.threaded.deinit();
    }

    /// Call `ping` on `capability` over the session that serves `peer`.
    fn ping(self: *Served, peer: model.PeerLocator, capability: driver.core.Capability) !void {
        const selected = self.runtime.core.dialedSessionFor(peer.transport, peer.designator) orelse return error.MissingSelectedSession;
        var view = try driver.Session.adopt(&self.runtime, selected);
        defer view.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const reply = try view.call(capability, "ping", &.{}, arena.allocator());
        try std.testing.expect(reply == .fulfilled and reply.fulfilled == .string);
        try std.testing.expectEqualStrings("decided exporter", reply.fulfilled.string);
    }
};

test "blocking enliven waits out a conflicting plan until the first dial succeeds" {
    const allocator = std.testing.allocator;
    var s: Served = undefined;
    try s.start(.tcp, model.transport.tcp, .ephemeral, harness.opts);
    defer s.stop();
    try s.runtime.core.ensureAdvertisedLocator(model.transport.tcp);
    const peer = try s.server.advertisedLocator();
    var first_entries: [1]model.HintEntry = undefined;
    var second_entries: [1]model.HintEntry = undefined;
    const first_alternative = try model.uri.writePeer(allocator, .{ .transport = model.transport.tcp, .designator = "127.0.0.1:1", .hints = model.Hints.emptyFalse() });
    defer allocator.free(first_alternative);
    const second_alternative = try model.uri.writePeer(allocator, .{ .transport = model.transport.tcp, .designator = "127.0.0.1:2", .hints = model.Hints.emptyFalse() });
    defer allocator.free(second_alternative);
    const first_plan = withAlternative(peer, &first_entries, first_alternative);
    const second_plan = withAlternative(peer, &second_entries, second_alternative);

    const first = try s.runtime.core.enlivenCapability(allocator, .{ .peer = first_plan, .swissnum = "echo" });
    defer first.deinit();
    // Issue the first plan's dial before the server can answer it.
    _ = try s.runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 1), s.runtime.pending_opens.items.len);
    try s.serve(1);

    const capability = try s.runtime.enliven(.{ .peer = second_plan, .swissnum = "echo" });
    defer s.runtime.core.releaseCapability(capability, 1) catch unreachable;
    try std.testing.expect(first.result() == .ready);
    try std.testing.expectEqual(@as(usize, 1), s.runtime.wires.count());
    try std.testing.expectEqual(@as(usize, 0), s.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), s.runtime.core.pending_enliven_count);
    try s.ping(peer, capability);
}

test "blocking enliven waits out a conflicting plan until the first dial fails" {
    var f: Fixture = undefined;
    try f.startUsing(std.testing.allocator, .{ .blocking = true }, .{ .ms = 10_000 }, .{ .max_attempts = 1 });
    defer f.stop();
    const alternative = try model.uri.writePeer(std.testing.allocator, .{
        .transport = fx.transport,
        .designator = "alt.test:1",
        .hints = model.Hints.emptyFalse(),
    });
    defer std.testing.allocator.free(alternative);
    var entries: [1]model.HintEntry = undefined;
    const first = try f.runtime.core.enlivenCapability(std.testing.allocator, .{
        .peer = withAlternative(Fixture.locator(), &entries, alternative),
        .swissnum = "first-publication",
    });
    defer first.deinit();
    fx.refuseDial(&f.resident);

    // Both routes of the first plan are refused, then this plan dials its
    // one route and reports its own refusal.
    try std.testing.expectError(error.ConnectionRefused, f.runtime.enliven(.{
        .peer = Fixture.locator(),
        .swissnum = "second-publication",
    }));
    try std.testing.expectEqual(@as(usize, 3), f.resident.dial_starts);
    try std.testing.expect(first.result() == .failed);
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.pending_enliven_count);
}

test "blocking enliven leaves a conflicting dial live when its wait times out" {
    var f: Fixture = undefined;
    try f.startUsing(std.testing.allocator, .{ .blocking = true }, .{ .ms = 10_000 }, .{ .max_attempts = 1 });
    defer f.stop();
    f.resident.hold_connect = true;
    const alternative = try model.uri.writePeer(std.testing.allocator, .{
        .transport = fx.transport,
        .designator = "alt.test:1",
        .hints = model.Hints.emptyFalse(),
    });
    defer std.testing.allocator.free(alternative);
    var entries: [1]model.HintEntry = undefined;
    const first = try f.runtime.core.enlivenCapability(std.testing.allocator, .{
        .peer = withAlternative(Fixture.locator(), &entries, alternative),
        .swissnum = "first-publication",
    });
    defer first.deinit();
    const next_vow = f.runtime.core.vow_ids.next;

    f.runtime.opts.settle = .{ .ms = 0 };
    try std.testing.expectError(driver.Error.WaitTimedOut, f.runtime.enliven(.{
        .peer = Fixture.locator(),
        .swissnum = "second-publication",
    }));
    try std.testing.expectEqual(next_vow, f.runtime.core.vow_ids.next);
    try std.testing.expectEqual(@as(usize, 1), f.runtime.core.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 1), f.runtime.core.node.pendingDialCount());
    try std.testing.expect(first.result() == .pending);
}

test "blocking enliven dials an id sturdyref" {
    const allocator = std.testing.allocator;
    var opts = harness.opts;
    opts.captp_version = .next;
    opts.features = model.FeatureSet.full().forCaptpVersion(.next);
    var s: Served = undefined;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const secret = try driver.drawSessionSecret(threaded.io());
    try s.start(.noise_tcp, model.transport.noise_tcp, driver.Identity{ .keyed = secret }, opts);
    defer s.stop();
    const advertised = try s.server.advertisedLocator();
    // The identity is the Ed25519 key. Its sealed route carries the
    // server's whole sealed name, which starts with that key.
    const key = secret.publicKey().toDesignator();
    try std.testing.expectStringStartsWith(advertised.designator, &key);
    var direct: [1]model.HintEntry = undefined;
    const route = try model.uri.writePeer(allocator, .{
        .transport = model.transport.noise_tcp,
        .designator = advertised.designator,
        .hints = model.Hints.forDirectAddresses(net.netlayer.directAddrHint(advertised.hints).?, &direct),
    });
    defer allocator.free(route);
    const via = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = route } }};
    const sturdy: model.SturdyRef = .{
        .peer = .{ .transport = model.transport.id, .designator = &key, .hints = .{ .entries = &via } },
        .swissnum = "echo",
    };
    try s.serve(1);

    const capability = try s.runtime.enliven(sturdy);
    defer s.runtime.core.releaseCapability(capability, 1) catch unreachable;
    try std.testing.expectEqual(@as(usize, 1), s.runtime.wires.count());
    try std.testing.expectEqual(@as(usize, 0), s.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), s.runtime.core.pending_enliven_count);
    try s.ping(.hintless(model.transport.noise_tcp, advertised.designator), capability);
}

test "blocking enliven resolves an id sturdyref naming this Host locally" {
    const allocator = std.testing.allocator;
    var opts = harness.opts;
    opts.captp_version = .next;
    opts.features = model.FeatureSet.full().forCaptpVersion(.next);
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{ .symbols = &.{.noise_tcp} }, .ephemeral, opts);
    defer runtime.deinit();
    try runtime.publish("echo", Echo.Echo, .{});
    const key = runtime.core.node.publicKey().toDesignator();
    var sealed_buf: [crypto.DurableName.max_designator_len]u8 = undefined;
    const sealed_name = (try runtime.core.ownDurableName(model.transport.Known.noise_tcp.metadata())).writeDesignator(&sealed_buf);
    var direct: [1]model.HintEntry = undefined;
    const route = try model.uri.writePeer(allocator, .{
        .transport = model.transport.noise_tcp,
        .designator = sealed_name,
        .hints = model.Hints.forDirectAddresses("127.0.0.1:1", &direct),
    });
    defer allocator.free(route);
    const via = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = route } }};
    const own: model.PeerLocator = .{ .transport = model.transport.id, .designator = &key, .hints = .{ .entries = &via } };

    const capability = try runtime.enliven(.{ .peer = own, .swissnum = "echo" });
    defer runtime.core.releaseCapability(capability, 1) catch unreachable;
    try std.testing.expect(runtime.core.capabilities.resolve(capability).? == .local);
    try std.testing.expectEqual(@as(usize, 0), runtime.wires.count());
    try std.testing.expectEqual(@as(usize, 0), runtime.pending_opens.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.core.node.pendingDialCount());
}

test "blocking enliven refuses an id sturdyref without route vocabulary" {
    var f: Fixture = undefined;
    try f.startUsing(std.testing.allocator, .{ .blocking = true }, .{ .ms = 10_000 }, .{ .max_attempts = 1 });
    defer f.stop();
    const key = crypto.SecretKey.fromSeed(@as([crypto.seed_bytes]u8, @splat(0x5e))).publicKey().toDesignator();
    const route = try std.testing.allocator.print("ocapn://{s}.iroh", .{key[0..]});
    defer std.testing.allocator.free(route);
    const via = [_]model.HintEntry{.{ .name = model.transport.hint_via, .value = .{ .string = route } }};
    const next_vow = f.runtime.core.vow_ids.next;

    try std.testing.expectError(error.PeerIdentityMismatch, f.runtime.enliven(.{
        .peer = .{ .transport = model.transport.id, .designator = &key, .hints = .{ .entries = &via } },
        .swissnum = "echo",
    }));
    try std.testing.expectEqual(next_vow, f.runtime.core.vow_ids.next);
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), f.resident.dial_starts);
}

test "blocking enliven reports a known transport no provider serves, and retries nothing" {
    var f: Fixture = undefined;
    try f.startUsing(std.testing.allocator, .{ .blocking = true }, .{ .ms = 10_000 }, .{});
    defer f.stop();
    // tcp is a known transport, but this runtime serves only the fixture's.
    try std.testing.expectError(error.UnknownTransport, f.runtime.enliven(.{
        .peer = .hintless(model.transport.tcp, "127.0.0.1:1"),
        .swissnum = "echo",
    }));
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 0), f.runtime.pending_opens.items.len);
    try std.testing.expectEqual(@as(usize, 0), f.runtime.open_admissions);
}

test "blocking enliven reports a custom route-bundle transport from its dial, and leaves nothing pending" {
    var f: Fixture = undefined;
    try f.startUsing(std.testing.allocator, .{ .blocking = true }, .{ .ms = 10_000 }, .{});
    defer f.stop();
    var bundle = try residents.AcceptOwnershipResident.init();
    defer bundle.deinit();
    _ = try f.runtime.addResident(
        .{ .symbol = "x-route-bundle", .designator_scheme = .key, .dial_shape = .route_bundle },
        bundle.multiplexedResident(),
    );
    const key = crypto.SecretKey.fromSeed(@as([crypto.seed_bytes]u8, @splat(0x5f))).publicKey().toDesignator();
    const next_vow = f.runtime.core.vow_ids.next;
    // The decision commits a dial, and the session open refuses a route
    // bundle that reached it unexpanded.
    try std.testing.expectError(error.UnknownTransport, f.runtime.enliven(.{
        .peer = .hintless("x-route-bundle", &key),
        .swissnum = "echo",
    }));
    try std.testing.expectEqual(next_vow + 1, f.runtime.core.vow_ids.next);
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 0), f.runtime.pending_opens.items.len);
    try std.testing.expectEqual(@as(usize, 0), f.runtime.open_admissions);
    try std.testing.expectEqual(@as(usize, 0), bundle.dial_starts);
}

test "blocking enliven reports a full pending-open table, and retries nothing" {
    var f: Fixture = undefined;
    try f.startUsing(std.testing.allocator, .{ .blocking = true }, .{ .ms = 10_000 }, .{});
    defer f.stop();
    f.resident.hold_connect = true;
    f.runtime.opts.max_pending_opens = 1;
    try f.startDial();
    try std.testing.expectEqual(@as(usize, 1), f.resident.dial_starts);
    var peer = Fixture.locator();
    peer.designator = "other.test:1";
    try std.testing.expectError(error.PendingOpenLimitReached, f.runtime.enliven(.{ .peer = peer, .swissnum = "echo" }));
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), f.runtime.core.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 1), f.runtime.pending_opens.items.len);
    try std.testing.expectEqual(@as(usize, 1), f.resident.dial_starts);
}

test "blocking enliven waits for a finishing cached exporter, then dials fresh" {
    var s: Served = undefined;
    try s.start(.tcp, model.transport.tcp, .ephemeral, harness.opts);
    defer s.stop();
    try s.runtime.core.ensureAdvertisedLocator(model.transport.tcp);
    const peer = try s.server.advertisedLocator();
    const sturdy: model.SturdyRef = .{ .peer = peer, .swissnum = "echo" };
    try s.serve(2);

    const first = try s.runtime.enliven(sturdy);
    try s.runtime.core.releaseCapability(first, 1);
    const exporter = s.runtime.core.dialedSessionFor(peer.transport, peer.designator) orelse return error.MissingSelectedSession;
    const finished = exporter.peer_handle;
    try s.runtime.beginSessionClose(exporter, .{ .finish = .unbounded });
    const capability = try s.runtime.enliven(sturdy);
    defer s.runtime.core.releaseCapability(capability, 1) catch unreachable;
    const fresh = s.runtime.core.dialedSessionFor(peer.transport, peer.designator) orelse return error.MissingSelectedSession;
    try std.testing.expect(!std.meta.eql(finished, fresh.peer_handle));
    try std.testing.expectEqual(@as(usize, 0), s.runtime.core.node.pendingDialCount());
    try s.ping(peer, capability);
}

test "blocking enliven bounds the whole dial by settle" {
    // A settle shorter than the handshake ends this wait. The dial it started
    // keeps its own later deadline.
    {
        var f: Fixture = undefined;
        try f.startUsing(std.testing.allocator, .{ .blocking = true }, .{ .ms = 10_000 }, .{ .max_attempts = 1 });
        defer f.stop();
        f.resident.hold_connect = true;
        f.runtime.opts.settle = .{ .ms = 0 };
        try std.testing.expectError(driver.Error.WaitTimedOut, f.runtime.enliven(.{
            .peer = Fixture.locator(),
            .swissnum = "first-publication",
        }));
        try std.testing.expectEqual(@as(usize, 1), f.runtime.pending_opens.items.len);
        const deadline = f.runtime.pending_opens.items[0].stage.deadlineMs() orelse return error.MissingDeadline;
        try std.testing.expect(deadline > f.runtime.nowMs());
        try std.testing.expectEqual(@as(usize, 1), f.runtime.core.node.pendingDialCount());
        try std.testing.expectEqual(@as(usize, 0), f.runtime.core.pending_enliven_count);
    }
    // With no settle bound, a stalled handshake reaches its own deadline.
    {
        var f: Fixture = undefined;
        try f.startUsing(std.testing.allocator, .{ .blocking = true, .parking = true }, .{ .ms = fx.handshake_ms }, .{ .max_attempts = 1 });
        defer f.stop();
        f.resident.hold_connect = true;
        f.resident.before_wait_hook = passHandshake;
        f.resident.before_wait_ctx = &f;
        f.runtime.opts.settle = .unbounded;
        try std.testing.expectError(driver.Error.HandshakeTimedOut, f.runtime.enliven(.{
            .peer = Fixture.locator(),
            .swissnum = "first-publication",
        }));
        try std.testing.expectEqual(@as(usize, 0), f.runtime.pending_opens.items.len);
        try std.testing.expectEqual(@as(usize, 0), f.runtime.core.node.pendingDialCount());
    }
}

fn passHandshake(ctx: *anyopaque) void {
    const f: *Fixture = @ptrCast(@alignCast(ctx));
    f.clock.advanceMs(fx.handshake_ms + 1);
}
