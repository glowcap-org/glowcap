//! A send that already queued on its session reports success, whatever the
//! rest of the Host met while it pumped. An error would invite a retry, and
//! the retry would deliver the message twice.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const pressure_support = @import("../../support/pressure.zig");

const model = glowcap.ocapn.model;
const driver = glowcap.driver;

const Host = driver.core.Host;

const harness = @import("harness.zig");
const lift_fixture = @import("borrowed_lift_fixture.zig");
const frame_cap = harness.frame_cap;
const ParkedDial = harness.ParkedDial;
const openPair = harness.openPair;

/// Leave `session` owing its partner a settlement that waits for the partner
/// to read, so every pump of `host` meets that pressure.
fn oweUnderPressure(host: *Host, session: *driver.core.HostSession) !pressure_support.Hold {
    const waiting = session.served.port.peer;
    const projection = try pressure_support.allocateHeldProjection(waiting);
    try pressure_support.installListener(waiting, projection.answer_name, 42, .settling_only);
    const held = try pressure_support.hold(waiting);
    try pressure_support.settle(waiting, projection.answer_target, .{
        .@"break" = .{ .message = try waiting.allocator.dupe(u8, "settled under pressure") },
    });
    driver.core.testing.markDirty(host, session.peer_handle);
    return held;
}

test "core host: a tell that queued succeeds while a sibling session waits on its partner" {
    const allocator = std.testing.allocator;
    var first = test_host.init(allocator, @as([32]u8, @splat(0x71)), Host.Options.init(.unchecked, frame_cap));
    defer first.deinit();
    var second = test_host.init(allocator, @as([32]u8, @splat(0x72)), Host.Options.init(.unchecked, frame_cap));
    defer second.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x73)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const pressured = try openPair(allocator, &first, &server, "127.0.0.1:7171", &dials);
    const sibling = try openPair(allocator, &second, &server, "127.0.0.1:7172", &dials);

    // The fixture grants the sibling's target out of band on both peers.
    const target = try sibling.a.served.port.peer.exportNextObject();
    try sibling.a.served.port.peer.exportObject(target);
    try sibling.b.served.port.peer.importObject(target);

    const held = try oweUnderPressure(&server, pressured.b);

    try server.tell(sibling.b, .{ .far = model.FarRef.object(target) }, .{ .verb = "ping", .args = &.{} });
    try std.testing.expect(!sibling.b.isTerminating());
    // The pump stopped at the waiting session. The sibling's turn comes on
    // the next one, which reports the same pressure.
    server.flushSession(sibling.b) catch |err| switch (err) {
        error.OutboundBackpressure => {},
        else => return err,
    };
    var sent: usize = 0;
    while (try sibling.b.takeOutbound()) |frame_value| : (sent += 1) {
        var frame = frame_value;
        frame.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), sent);
    held.release();
}

test "core host: a session opens while a sibling session waits on its partner" {
    const allocator = std.testing.allocator;
    var first = test_host.init(allocator, @as([32]u8, @splat(0x74)), Host.Options.init(.unchecked, frame_cap));
    defer first.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x76)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const pressured = try openPair(allocator, &first, &server, "127.0.0.1:7173", &dials);
    const held = try oweUnderPressure(&server, pressured.b);

    const opened = try server.openAcceptedAdvertised("tcp");
    try std.testing.expect(!opened.isTerminating());
    held.release();
}

test "core host: releasing a capability under pressure sends the release and keeps the session" {
    var f: lift_fixture.Fixture = undefined;
    try f.init(0xA7, "127.0.0.1:7175");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    try f.peer().importObject(7);
    const lifted = try f.lift(arena_state.allocator(), &.{lift_fixture.far7}, .borrowed);
    const held = try oweUnderPressure(&f.host, f.session);

    // A release frees what the partner holds for this side, so a full queue
    // is no reason to keep the reference.
    try f.host.releaseCapability(lifted[0].capability, 1);
    try std.testing.expect(!f.state().holdsImport(.from(7)));
    try std.testing.expect(!f.session.isTerminating());
    held.release();
}
