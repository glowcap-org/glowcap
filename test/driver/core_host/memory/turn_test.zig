//! Sessions that wait for memory are offered room in turn.
//!
//! A Host offers every waiting session its input again in one pass, and the
//! pass starts after the session that was offered first the time before.
//! The flush actions a drain returns give the order of one pass.

const std = @import("std");
const glowcap = @import("glowcap");
const fixture = @import("fixture.zig");
const harness = @import("../harness.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const engine = glowcap.ocapn.engine;

const addresses = [_][]const u8{ "127.0.0.1:7401", "127.0.0.1:7402", "127.0.0.1:7403", "127.0.0.1:7404" };
const count = addresses.len;

const options = harness.nextRouteOptions;

/// Refuse a write buffer for each waiter, drain, and return the
/// sessions in the order the Host offered them.
fn offer(server: *Host, waiting: []const *HostSession, order: *[count]engine.PeerHandle) ![]const engine.PeerHandle {
    try server.setMemoryLimits(fixture.refusingFrom(server.memory.?.allocated()));
    for (waiting) |session| session.bufferRefused(.write_buffer);
    try std.testing.expectEqual(waiting.len, server.memoryStanding().sessions_held);
    try server.setMemoryLimits(fixture.roomy);
    _ = server.progressMemory(0);
    try std.testing.expectEqual(waiting.len, server.memoryStanding().sessions_held);
    var offered: usize = 0;
    while (try server.nextAction()) |action| switch (action) {
        .flush => |handle| {
            order[offered] = handle;
            offered += 1;
        },
        else => {},
    };
    for (waiting) |session| {
        try std.testing.expect(!session.room.held());
        session.bufferMade(.write_buffer);
    }
    try std.testing.expectEqual(0, server.memoryStanding().sessions_held);
    try std.testing.expectEqual(0, server.memory_state.observed().count());
    return order[0..offered];
}

test "releasing the waiter retires a refused allocation before the next clock reading" {
    for ([_]bool{ false, true }) |measured| {
        var limit = try glowcap.foundation.pressure.Allocator.init(std.testing.allocator, fixture.roomy);
        var host = try Host.initLimited(&limit, @splat(0x71), @splat(0x72), options());
        defer host.deinit();
        const waiter = try harness.publishAndOpenAccepted(&host, "tcp", addresses[0], &.{});
        const other = try harness.publishAndOpenAccepted(&host, "tcp", addresses[1], &.{});
        const marks = fixture.refusingFrom(limit.allocated() + 1);
        try host.setMemoryLimits(marks);
        try std.testing.expectError(error.OutOfMemory, limit.allocator().alloc(u8, @intCast(marks.hard)));
        waiter.bufferRefused(.read_buffer);
        if (measured) _ = host.progressMemory(0);
        try host.releaseSession(other);
        try std.testing.expect(limit.refusesNew());
        try host.releaseSession(waiter);
        try std.testing.expect(!limit.refusesNew());
        try std.testing.expectEqual(0, host.memory_state.observed().count());
        _ = try harness.publishAndOpenAccepted(&host, "tcp", addresses[0], &.{});
    }
}

test "sessions that wait for memory are offered room in turn" {
    const allocator = std.testing.allocator;
    var limit = try glowcap.foundation.pressure.Allocator.init(allocator, fixture.roomy);
    var server = try Host.initLimited(&limit, @splat(0x71), @splat(0x72), options());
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
    try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
    in_order[0].bufferRefused(.write_buffer);
    in_order[0].bufferRefused(.write_buffer);
    try std.testing.expectEqual(1, server.memory_state.held);
    const removed = in_order[0].peer_handle;
    try server.releaseSession(in_order[0]);
    try std.testing.expectEqual(0, server.memory_state.held);
    try std.testing.expectEqual(0, server.memory_state.retries().count());
    try std.testing.expect(!server.memory_state.observed().isSet(glowcap.foundation.handle_table.index(removed)));
    try server.setMemoryLimits(fixture.roomy);
    const replacement = try harness.publishAndOpenAccepted(&server, "tcp", addresses[0], &.{});
    const index = glowcap.foundation.handle_table.index;
    try std.testing.expectEqual(index(removed), index(replacement.peer_handle));
    try std.testing.expect(removed != replacement.peer_handle);
    while (try server.nextAction()) |_| {}
    try std.testing.expectEqualSlices(engine.PeerHandle, first[1..], try offer(&server, in_order[1..], &order));
}

test "relief keeps effect order across every interleaving with dials and dead actions" {
    const allocator = std.testing.allocator;
    var host = try Host.init(allocator, @splat(0x97), @splat(0x98), options());
    defer host.deinit();
    const dial: driver.core.HostAction = .{ .dial = .{ .ticket = 1, .route_index = 0 } };
    for (0..8) |_| try host.actions.push(allocator, dial);
    for (0..256) |mask| {
        const rows = host.actions.unpoppedMut();
        var effects: usize = 0;
        for (rows, 0..) |*row, index| {
            if ((mask >> @intCast(index)) & 1 == 0) {
                row.* = if (index % 2 == 0)
                    .{ .dial = .{ .ticket = 1, .route_index = index } }
                else
                    .{ .flush = .from(1) };
            } else {
                row.* = .{ .failed = .{ .peer_handle = null, .vow_id = effects + 1, .failure = .closed, .message = .fallback, .cause = .{} } };
                effects += 1;
            }
        }
        try std.testing.expectEqual(effects != 0, driver.core.testing.preferRelief(&host));
        for (1..effects + 1) |ticket| {
            try std.testing.expect(driver.core.testing.preferRelief(&host));
            try std.testing.expectEqual(ticket, host.actions.pop(allocator).?.failed.vow_id);
        }
        try std.testing.expect(!driver.core.testing.preferRelief(&host));
        var remaining = host.actions.unpopped();
        for (0..8) |index| {
            if ((mask >> @intCast(index)) & 1 != 0) continue;
            if (index % 2 == 0) try std.testing.expectEqual(index, remaining[0].dial.route_index);
            remaining = remaining[1..];
        }
        try std.testing.expectEqual(0, remaining.len);
        for (0..effects) |_| try host.actions.push(allocator, dial);
    }
}

test "a refused borrowed dial yields to the final writer then returns first among dials" {
    const allocator = std.testing.allocator;
    var limit = try glowcap.foundation.pressure.Allocator.init(allocator, fixture.roomy);
    var host = try Host.initLimited(&limit, @splat(0x71), @splat(0x72), options());
    defer host.deinit();
    const session = try harness.publishAndOpenAccepted(&host, "tcp", addresses[0], &.{});
    while (try host.nextAction()) |_| {}
    for (addresses[1..]) |address| {
        _ = try host.enlivenSelectOrDial(.{ .peer = harness.tcpLocator(address), .swissnum = "widget" });
    }
    const first = (try host.nextAction()).?.dial;
    // A pump hook can reserve more space before refusing. The original
    // front slot may no longer exist when the hook returns.
    try host.reserveActions(host.actions.list.capacity);
    try std.testing.expect(host.retryBorrowedAction());
    try std.testing.expectEqual(first, (try host.peekAction()).?.dial);

    try host.setMemoryPatience(10);
    try host.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
    session.bufferRefused(.write_buffer);
    try std.testing.expectEqual(10, host.progressMemory(0));
    try std.testing.expectEqual(0, host.progressMemory(10));
    try std.testing.expectEqual(session.peer_handle, (try host.peekAction()).?.flush);
    try std.testing.expectEqual(session.peer_handle, (try host.nextAction()).?.flush);
    try std.testing.expect((try host.takeAction()).? == .resume_work);
    session.bufferMade(.write_buffer);
    try host.setMemoryLimits(fixture.roomy);
    _ = host.progressMemory(11);
    try std.testing.expectEqual(first, (try host.nextAction()).?.dial);
}
