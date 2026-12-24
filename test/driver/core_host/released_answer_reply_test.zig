//! A deferred answer the caller released before it settled. The reply has
//! nobody to hear it, so the capability it would have carried gains no name
//! on that session.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;

const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

const harness = @import("harness.zig");
const frame_cap = harness.frame_cap;
const Widget = harness.Widget;
const ParkedDial = harness.ParkedDial;
const CapturedRef = harness.CapturedRef;
const openPair = harness.openPair;
const pumpToQuiescence = harness.pumpToQuiescence;

const Deferring = struct {
    host: *Host,
    session: *HostSession,
    out_resolver: *u64,

    pub fn handle(self: *Deferring, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        if (!msg.is("work")) return error.NoSuchMethod;
        self.out_resolver.* = try self.host.deferTurn(self.session, turn);
        return .{ .void = {} };
    }
};

test "a reply to a released answer leaves no export behind" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0xa1)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0xa2)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try openPair(allocator, &client, &server, "127.0.0.1:7871", &dials);
    const hosts = [_]*Host{ &client, &server };

    var resolver: u64 = 0;
    _ = try pair.b.served.publish(&server.vat, "worker", Deferring, .{ .host = &server, .session = pair.b, .out_resolver = &resolver });
    var worker = CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &worker, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &.{pair}, &dials);

    const asked = try client.send(pair.a, try worker.require(), .{ .verb = "work", .args = &.{} });
    try pumpToQuiescence(allocator, &hosts, &.{pair}, &dials);
    try std.testing.expect(resolver != 0);

    // The caller gives up on the answer, and the release reaches the server.
    const answers = &pair.b.served.port.peer.session_state.inbound_answers;
    const held = answers.len();
    try client.vowRelease(asked);
    _ = try client.flushHeldReleases();
    try pumpToQuiescence(allocator, &hosts, &.{pair}, &dials);

    try std.testing.expectEqual(held - 1, answers.len());

    const actor = try server.vat.spawn(Widget, .{});
    const capability = try server.liftLocalActor(actor);
    defer server.releaseCapabilityTerminal(capability);
    const exports = pair.b.served.port.exports.count();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // The settle still succeeds: the work ran, and only its reply is unwanted.
    try server.resolverFulfillValue(resolver, .{ .capability = capability }, arena.allocator());
    try pumpToQuiescence(allocator, &hosts, &.{pair}, &dials);
    try std.testing.expectEqual(exports, pair.b.served.port.exports.count());
    try std.testing.expect(pair.b.sessionOpen());
}

const Made = struct {
    pub fn handle(_: *Made, _: *driver.core.HostTurn, _: ?[]const u8, _: driver.core.Args) !driver.core.Value {
        return .{ .void = {} };
    }
};

/// Returns a fresh actor from every call and keeps the handle it owns.
const Factory = struct {
    var made: [3]?driver.core.Capability = @splat(null);
    var count: usize = 0;

    pub fn handle(_: *Factory, turn: *driver.core.HostTurn, _: ?[]const u8, _: driver.core.Args) !driver.core.Value {
        const ref = try turn.spawn(Made, .{});
        made[count] = ref;
        count += 1;
        return .{ .capability = ref };
    }
};

test "a capability returned to a call that asked for no answer leaves no export behind" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0xa3)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0xa4)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try openPair(allocator, &client, &server, "127.0.0.1:7872", &dials);
    const hosts = [_]*Host{ &client, &server };

    _ = try pair.b.served.publish(&server.vat, "factory", driver.core.Hosting(Factory), .{ .inner = .{} });
    var made = CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "factory"), .{ .ctx = &made, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &.{pair}, &dials);

    const exports = pair.b.served.port.exports.count();
    const actors_before = server.vat.actors.count();
    for (0..3) |_| try client.tell(pair.a, try made.require(), .{ .verb = "make", .args = &.{} });
    try pumpToQuiescence(allocator, &hosts, &.{pair}, &dials);

    try std.testing.expectEqual(@as(usize, 3), Factory.count);
    try std.testing.expectEqual(exports, pair.b.served.port.exports.count());
    // The application's own handles are all that keeps the actors.
    for (Factory.made) |ref| server.releaseCapabilityTerminal(ref.?);
    try std.testing.expectEqual(actors_before, server.vat.actors.count());
}

test "a deferred reply to an answer with no holder left leaves no export behind" {
    const allocator = std.testing.allocator;
    var options = Host.Options.init(.unchecked, frame_cap);
    options.captp_version = .v1_0;
    options.features = model.FeatureSet.full().forCaptpVersion(.v1_0);
    var client = test_host.init(allocator, @as([32]u8, @splat(0xa5)), options);
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0xa6)), options);
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try openPair(allocator, &client, &server, "127.0.0.1:7873", &dials);
    const hosts = [_]*Host{ &client, &server };

    var resolver: u64 = 0;
    const worker = try pair.b.served.publish(&server.vat, "worker", Deferring, .{ .host = &server, .session = pair.b, .out_resolver = &resolver });
    var fetched = CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &fetched, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &.{pair}, &dials);

    // A call that names an answer and no resolver, then the release of that
    // answer: nothing of the caller's is left to hear the reply.
    const codec = glowcap.ocapn.codec;
    var call = try codec.syrup.encodeMessageForProfile(allocator, .v1_0, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(worker.position) },
        .args = &.{.{ .symbol = "work" }},
        .answer = .from(900),
    } });
    defer call.deinit();
    try server.feed(pair.b, call.view());
    while (try harness.drainActions(allocator, &.{&server}, &dials)) {}
    try std.testing.expect(resolver != 0);
    var release = try codec.syrup.encodeMessageForProfile(allocator, .v1_0, .{ .gc_answer = .{ .positions = &.{900} } });
    defer release.deinit();
    try server.feed(pair.b, release.view());
    while (try harness.drainActions(allocator, &.{&server}, &dials)) {}

    const actor = try server.vat.spawn(Widget, .{});
    const capability = try server.liftLocalActor(actor);
    defer server.releaseCapabilityTerminal(capability);
    const exports = pair.b.served.port.exports.count();
    const queued = pair.b.served.queuedOutboundBytes();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try server.resolverFulfillValue(resolver, .{ .capability = capability }, arena.allocator());
    try std.testing.expectEqual(queued, pair.b.served.queuedOutboundBytes());
    try std.testing.expectEqual(exports, pair.b.served.port.exports.count());
    try std.testing.expect(pair.b.sessionOpen());
}

/// Forwards every call to the capability it holds.
const Forwarder = struct {
    target: driver.core.Capability,

    pub fn handle(self: *Forwarder, turn: *driver.core.HostTurn, _: ?[]const u8, _: driver.core.Args) !driver.core.Value {
        return turn.forward(self.target, "make", &.{});
    }
};

test "a forwarded reply to an answer with no holder left returns its capability to its home" {
    const allocator = std.testing.allocator;
    var options = Host.Options.init(.unchecked, frame_cap);
    options.captp_version = .v1_0;
    options.features = model.FeatureSet.full().forCaptpVersion(.v1_0);
    var client = test_host.init(allocator, @as([32]u8, @splat(0xa7)), options);
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0xa8)), options);
    defer server.deinit();
    var exporter = test_host.init(allocator, @as([32]u8, @splat(0xa9)), options);
    defer exporter.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try openPair(allocator, &client, &server, "127.0.0.1:7874", &dials);
    const other = try openPair(allocator, &server, &exporter, "127.0.0.1:7875", &dials);
    const hosts = [_]*Host{ &client, &server, &exporter };
    const pairs = [_]harness.Pair{ pair, other };

    Factory.count = 0;
    _ = try exporter.sessionPublish(other.b, "factory", driver.Hosting(Factory), .{ .inner = .{} });
    var imported = CapturedRef{};
    try server.vowOn(try server.fetch(other.a, "factory"), .{ .ctx = &imported, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &pairs, &dials);
    const factory = try server.liftCapability(other.a, try imported.require());
    defer server.releaseCapabilityTerminal(factory);
    const forwarder = try pair.b.served.publish(&server.vat, "forwarder", driver.Hosting(Forwarder), .{ .inner = .{ .target = factory } });
    var fetched = CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "forwarder"), .{ .ctx = &fetched, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &pairs, &dials);
    _ = try fetched.require();

    // The caller names an answer and no resolver, then releases the answer
    // while the forwarded call is still with the exporter.
    const codec = glowcap.ocapn.codec;
    const imports = other.a.served.port.peer.session_state.imports.len();
    const exports = pair.b.served.port.exports.count();
    var call = try codec.syrup.encodeMessageForProfile(allocator, .v1_0, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(forwarder.position) },
        .args = &.{.{ .symbol = "work" }},
        .answer = .from(901),
    } });
    defer call.deinit();
    try server.feed(pair.b, call.view());
    while (try harness.drainActions(allocator, &.{&server}, &dials)) {}
    var release = try codec.syrup.encodeMessageForProfile(allocator, .v1_0, .{ .gc_answer = .{ .positions = &.{901} } });
    defer release.deinit();
    try server.feed(pair.b, release.view());
    try pumpToQuiescence(allocator, &.{ &server, &exporter }, &.{other}, &dials);

    try std.testing.expectEqual(@as(usize, 1), Factory.count);
    defer exporter.releaseCapabilityTerminal(Factory.made[0].?);
    try std.testing.expectEqual(exports, pair.b.served.port.exports.count());
    try std.testing.expectEqual(imports, other.a.served.port.peer.session_state.imports.len());
    try std.testing.expect(pair.b.sessionOpen() and other.a.sessionOpen());
}
