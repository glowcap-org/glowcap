//! A served turn that defers its answer and then fails takes the deferral
//! back, so the caller hears a break and no resolver is left to settle.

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
const ParkedDial = harness.ParkedDial;
const pumpToQuiescence = harness.pumpToQuiescence;
const CapturedRef = harness.CapturedRef;
const CapturedString = harness.CapturedString;
const openPair = harness.openPair;

/// Defers its answer, records the resolver, then fails the turn.
const DeferringThenFailing = struct {
    host: *Host,
    session: *HostSession,
    out_resolver: *u64,

    pub fn handle(self: *DeferringThenFailing, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        if (!msg.is("work")) return error.NoSuchMethod;
        self.out_resolver.* = try self.host.deferTurn(self.session, turn);
        return error.WorkFailed;
    }
};

test "a served turn that fails after deferring breaks its answer and retires the resolver" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x4a)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x4b)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try openPair(allocator, &client, &server, "127.0.0.1:7841", &dials);

    var minted_resolver: u64 = 0;
    _ = try pair.b.served.publish(&pair.b.host.vat, "worker", DeferringThenFailing, .{
        .host = &server,
        .session = pair.b,
        .out_resolver = &minted_resolver,
    });
    var worker = CapturedRef{};
    try client.vowOn(try client.fetch(pair.a, "worker"), .{ .ctx = &worker, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    var reply = CapturedString{};
    try client.vowOn(
        try client.send(pair.a, try worker.require(), .{ .verb = "work", .args = &.{} }),
        .{ .ctx = &reply, .func = CapturedString.record },
    );
    try pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);

    try std.testing.expect(minted_resolver != 0);
    try std.testing.expect(reply.broken);
    try std.testing.expect(server.resolver_index.get(minted_resolver) == null);
    try std.testing.expectEqual(@as(usize, 0), pair.b.pendingOperations());
    try std.testing.expectError(error.AlreadySettled, server.resolverFulfill(minted_resolver, .{ .void = {} }));
}
