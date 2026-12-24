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
