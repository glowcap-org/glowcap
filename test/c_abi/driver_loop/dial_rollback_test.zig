//! A refused `glowcap_driver_dial` leaves the Host's advertised locators and
//! their selection as they were before the call, as the byte-fed opens do.

const std = @import("std");
const c = @import("c_abi");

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
