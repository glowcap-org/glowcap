//! The same two queues can look equally full after a drain and refill.
//! Only bytes still present from the start of the wait earn any weight.
const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("../core_host/harness.zig");
const fixture = @import("../core_host/memory/fixture.zig");
const options = harness.nextRouteOptions;
const Host = glowcap.driver.core.Host;
const pressure = glowcap.foundation.pressure;
const patience_ms = glowcap.driver.core.transport_close_ms;

const Drain = enum { stalled, partial, blocked_before, blocked_during, shortfall };

pub fn run(_: void, smith: *std.testing.Smith) anyerror!void {
    var data: [3]u8 = undefined;
    const input = data[0..smith.slice(&data)];
    if (input.len == 0) return;
    @memset(data[input.len..], 0);
    const modes = std.enums.values(Drain);
    const drain = modes[data[0] % modes.len];
    const padding = @as(u32, data[1]) * 16;
    const delta = @as(usize, data[2]);
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    var first = test_host.init(allocator, @as([32]u8, @splat(0xa1)), options());
    defer first.deinit();
    var second = test_host.init(allocator, @as([32]u8, @splat(0xa2)), options());
    defer second.deinit();
    var server = try Host.initLimited(&limit, @splat(0xa3), @splat(0xa4), options());
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const stalled = (try harness.openPair(allocator, &first, &server, "127.0.0.1:7411", &dials)).b;
    const moving = (try harness.openPair(allocator, &second, &server, "127.0.0.1:7412", &dials)).b;
    const name: [2560]u8 = @splat('s');
    _ = try server.fetch(stalled, name[0..1024]);
    _ = try server.fetch(stalled, name[0..1024]);
    _ = try server.fetch(moving, &name);
    while (try server.nextAction()) |_| {}

    try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
    const waiter = if (data[0] / modes.len % 2 == 0) moving else stalled;
    waiter.bufferRefused(.read_buffer);
    if (drain == .blocked_before) stalled.bufferRefused(.write_buffer);
    try std.testing.expect(server.progressMemory(0) > 0);
    if (drain == .blocked_during) stalled.bufferRefused(.write_buffer);
    const blocked = drain == .blocked_before or drain == .blocked_during;
    if (blocked) stalled.bufferMade(.write_buffer);

    // Queue a replacement before taking the first frame, so even the
    // queue that makes progress is never empty during the wait.
    _ = try server.fetch(moving, &name);
    while (try server.nextAction()) |_| {}
    var taken = (try moving.takeOutbound()).?;
    taken.deinit();
    if (drain == .partial) {
        var part = (try stalled.takeOutbound()).?;
        part.deinit();
    }
    // The replacement is new output. Only an independent wait can
    // keep the moving session under observation after its prefix left.
    const observed = server.memory_state.observed();
    const index = glowcap.foundation.handle_table.index;
    try std.testing.expectEqual(waiter == moving, observed.isSet(index(moving.peer_handle)));
    try std.testing.expectEqual(waiter == stalled or !blocked, observed.isSet(index(stalled.peer_handle)));
    moving.transport_input_bytes = padding;
    const old = stalled.served.port.peer.encodedOutboundBytes();
    const smaller = Host.sessionHeldBytes(stalled);
    const larger = Host.sessionHeldBytes(moving);
    try std.testing.expect(larger > smaller);
    if (padding == 0) try std.testing.expectEqual(drain == .partial, larger - smaller >= old);
    try std.testing.expect(moving.served.port.peer.encodedOutboundBytes() > old);
    // Start at exact coverage or one byte short and move outwards.
    const need = if (drain == .shortfall) old + 1 + delta else old - delta;
    try server.setMemoryLimits(fixture.refusingFrom(limit.allocated() - (need - 1)));
    try std.testing.expectEqual(need, limit.refusal().bytes);
    try std.testing.expectEqual(0, server.progressMemory(patience_ms));
    while (try server.nextAction()) |_| {}
    const favor_stall = drain == .stalled and larger - smaller < old;
    try std.testing.expect(if (favor_stall) stalled.sessionClosed() else moving.sessionClosed());
    try std.testing.expect(if (favor_stall) moving.sessionOpen() else stalled.sessionOpen());
}
