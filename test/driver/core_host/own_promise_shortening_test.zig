//! An imported promise that settles to a promise of the listening Host. The
//! partner answers the shortening listener with that promise and discards
//! the settling one, so a listen already waiting hears the Host's own
//! promise and the session keeps serving.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");

const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;
const driver = glowcap.driver;

const harness = @import("harness.zig");

test "core host: a listen on a promise that shortens onto the Host's own promise is fulfilled" {
    const allocator = std.testing.allocator;
    const options = harness.nextRouteOptions();
    var partner = test_host.init(allocator, @as([32]u8, @splat(0x71)), options);
    defer partner.deinit();
    var host = test_host.init(allocator, @as([32]u8, @splat(0x72)), options);
    defer host.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);
    const pair = try harness.openPair(allocator, &partner, &host, "127.0.0.1:7181", &dials);
    const session = pair.b;
    const peer = session.served.port.peer;

    // The Host imported a promise of the partner's, with the shortening
    // listener an imported promise carries, and listens for its settlement.
    const source = try pair.a.served.port.peer.session_state.allocatePromiseExport();
    try peer.session_state.registerImport(.from(source.int()));
    const resolver = peer.session_state.exports.nextPosition();
    try engine.listen.ensureShorteningListener(peer, .from(source.int()));
    const promise = try host.liftCapability(session, .{ .far = model.FarRef.promise(source.int()) });
    defer host.releaseCapability(promise, 1) catch unreachable;
    const vow = try host.queueListenToCapability(session, promise);
    var heard: harness.CapturedRef = .{};
    try host.vowOn(vow, .{ .ctx = &heard, .func = harness.CapturedRef.record });

    // The partner holds a promise of the Host's from an argument it was sent.
    const own = try peer.session_state.allocateLocalPromiseProjection();
    try peer.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = model.FarRef.promise(source.int()) },
        .args = &.{.{ .reference = .{ .near = model.NearRef.promise(own.export_position.int()) } }},
    } });
    try peer.stepToIdle();
    // The test plays the partner from here, so its frames go nowhere.
    while (try session.takeOutbound()) |frame_in| {
        var frame = frame_in;
        frame.deinit();
    }

    const args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .far = model.FarRef.promise(own.export_position.int()) } },
    };
    var callback = try codec.syrup.encodeMessageForProfile(allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(resolver.int()) },
        .args = &args,
    } });
    defer callback.deinit();
    try peer.feedOwned(try engine.ownedFrameFromView(allocator, callback.view()));
    driver.core.testing.markDirty(&host, session.peer_handle);
    _ = try harness.drainActions(allocator, &.{&host}, &dials);

    try std.testing.expect(session.sessionOpen());
    try std.testing.expect(!heard.broken);
    _ = try heard.require();
}
