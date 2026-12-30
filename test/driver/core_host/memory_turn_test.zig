//! Sessions that wait for memory are offered room in turn.
//!
//! A Host offers every waiting session its input again in one pass, and the
//! pass starts after the session that was offered first the time before.
//! The flush actions a drain returns give the order of one pass.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;

const addresses = [_][]const u8{ "127.0.0.1:7401", "127.0.0.1:7402", "127.0.0.1:7403", "127.0.0.1:7404" };
const count = addresses.len;

fn options() Host.Options {
    var set = Host.Options.init(.unchecked, harness.frame_cap);
    set.captp_version = .next;
    set.features = model.FeatureSet.full().forCaptpVersion(.next);
    return set;
}

/// Mark `waiting` as holding input for memory, drain, and return the
/// sessions in the order the Host offered them.
fn offer(server: *Host, waiting: []const *HostSession, order: *[count]engine.PeerHandle) ![]const engine.PeerHandle {
    for (waiting) |session| session.room.input = true;
    server.memory_state.held = true;
    var offered: usize = 0;
    while (try server.nextAction()) |action| switch (action) {
        .flush => |handle| {
            order[offered] = handle;
            offered += 1;
        },
        else => {},
    };
    for (waiting) |session| try std.testing.expect(!session.room.input);
    return order[0..offered];
}

test "sessions that wait for memory are offered room in turn" {
    const allocator = std.testing.allocator;
    var server = test_host.init(allocator, @as([32]u8, @splat(0x71)), options());
    defer server.deinit();
    var sessions: [count]*HostSession = undefined;
    for (&sessions, 0..) |*session, index| {
        session.* = try harness.publishAndOpenAccepted(&server, "tcp", addresses[index], &.{});
    }
    while (try server.nextAction()) |_| {}

    // The first pass starts at the first session and gives the Host's order.
    var first: [count]engine.PeerHandle = undefined;
    try std.testing.expectEqual(@as(usize, count), (try offer(&server, &sessions, &first)).len);
    var in_order: [count]*HostSession = undefined;
    for (first, &in_order) |handle, *session| session.* = server.sessions.get(handle).?;

    // Each pass over every session starts one later, and the last wraps.
    var order: [count]engine.PeerHandle = undefined;
    for (1..count + 1) |round| {
        const offered = try offer(&server, &sessions, &order);
        for (offered, 0..) |handle, place| try std.testing.expectEqual(first[(round + place) % count], handle);
    }

    // The turn is now past the first session. With only the first and the
    // last waiting, the last is offered first, and the next pass starts
    // after it, at the first session again.
    const two = try offer(&server, &.{ in_order[0], in_order[count - 1] }, &order);
    try std.testing.expectEqualSlices(engine.PeerHandle, &.{ first[count - 1], first[0] }, two);
    try std.testing.expectEqualSlices(engine.PeerHandle, &first, try offer(&server, &sessions, &order));

    // The turn follows a table row. Removing the first session must not
    // move the second one behind the rest, even when that row is empty.
    try server.releaseSession(in_order[0]);
    try std.testing.expectEqualSlices(engine.PeerHandle, first[1..], try offer(&server, in_order[1..], &order));
}
