//! A refusal leaves the Host's advertised locators and the loop's next
//! operation ID untouched. An admitted open owes the caller one event.

const std = @import("std");
const c = @import("c_abi");
const driver = @import("c_abi_driver");
const Resident = @import("residents.zig").InvalidMultiplexedResident;

const harness = @import("harness.zig");
const Advertised = @import("../host/harness.zig").Advertised;

test "a driver dial with no tcp provider leaves the advertised catalog as it was" {
    var owned = try harness.newEmptyLoop(0x93);
    defer owned.deinit();
    const before = try Advertised.read(owned.host);
    try std.testing.expect(before.tcp.slice() == null);
    for (0..2) |_| {
        var operation_id: u64 = 0;
        const code = try harness.dialParts(owned.raw, "tcp", "127.0.0.1:7001", "", &operation_id);
        try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, code);
        try before.expectEqual(&try Advertised.read(owned.host));
    }
}

test "dials and external claims spend one sequence of IDs only after admission" {
    var resident = Resident{ .wake = try @import("glowcap").net.wake_channel.WakeChannel.open() };
    defer resident.wake.deinit();
    var table = resident.table();
    table.claim_external = struct {
        fn claim(_: ?*anyopaque, subject: u64, out: ?*u64, _: ?*driver.GlowcapProviderFailure) callconv(.c) i32 {
            out.?.* = subject;
            return c.GLOWCAP_OK;
        }
    }.claim;
    const owned = try harness.newEmptyLoop(0x94);
    defer owned.deinit();
    const loop = owned.raw;
    const name = "mixed";
    const role = driver.GLOWCAP_DRIVER_ADOPT_DIALED;

    // Neither operation has a provider yet.
    var ticket: u64 = 42;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, try harness.dialParts(loop, name, "peer", "", &ticket));
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, driver.glowcap_driver_adopt_external(loop, name, name.len, 7, role, &ticket));
    try std.testing.expectEqual(42, ticket);

    // The provider refuses the dial and hands over a connection with no
    // remote key. Both outcomes must be distinguishable in the same queue.
    try harness.expectOk(harness.addMultiplexedProvider(loop, &table, name));
    try harness.expectOk(try harness.dialParts(loop, name, "peer", "", &ticket));
    try std.testing.expectEqual(1, ticket);
    try harness.expectOk(driver.glowcap_driver_adopt_external(loop, name, name.len, 7, role, &ticket));
    try std.testing.expectEqual(2, ticket);
    try std.testing.expectEqual(1, resident.conn_close_calls);

    var event: driver.GlowcapDriverEvent = undefined;
    for ([_][]const u8{ "InvalidTestDial", "InvalidAddress" }, 1..) |cause, id| {
        try harness.expectOk(driver.glowcap_driver_next_event(loop, &event));
        try std.testing.expectEqual(driver.GLOWCAP_DRIVER_EVENT_OPEN_FAILED, event.kind);
        try std.testing.expectEqual(id, event.operation_id);
        try std.testing.expectEqualStrings(cause, event.primary_name.?[0..event.primary_name_len]);
    }
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, driver.glowcap_driver_next_event(loop, &event));
}
