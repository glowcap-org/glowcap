//! What each session of a failed driver loop says of its own end. The loop's
//! close does not answer for them: work a session dropped is that session's
//! failure too.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const cdrv = @import("c_abi_driver");
const glowcap = @import("glowcap");

const harness = @import("harness.zig");
const residents = @import("residents.zig");
const expectOk = harness.expectOk;

const Close = enum { loop, session };

test "a session of a failed loop closes with the loop's failure" {
    for (std.enums.values(Close), 0..) |how, index| {
        errdefer std.debug.print("close={t}\n", .{how});
        const seed: u8 = @intCast(0xa0 + 2 * index);
        const server = try harness.newLoop(seed);
        defer server.deinit();
        const listener = try harness.listenReady(server.raw, "tcp", "127.0.0.1:0");
        try expectOk(cdrv.glowcap_driver_listener_select(server.raw, listener));
        const locator = try harness.readListenerLocator(server.raw, listener);
        defer glowcap.ocapn.model.freePeerLocator(std.testing.allocator, locator);

        var broken = residents.InvalidMultiplexedResident{ .wake = try glowcap.net.wake_channel.WakeChannel.open() };
        defer broken.wake.deinit();
        const client = try harness.newLoop(seed + 1);
        defer client.deinit();
        var table = broken.table();
        try expectOk(harness.addMultiplexedProvider(client.raw, &table, "breaks"));
        var operation: u64 = 0;
        try expectOk(try harness.dialParts(client.raw, "tcp", locator.designator, "", &operation));
        var seen = harness.Drained{};
        var accepted = harness.Drained{};
        for (0..2_000) |_| {
            try harness.expectStep(cdrv.glowcap_driver_step(client.raw, 5));
            try harness.drainEvents(client.raw, &seen);
            try harness.expectStep(cdrv.glowcap_driver_step(server.raw, 5));
            try harness.drainEvents(server.raw, &accepted);
            if (seen.dialed_session != null and accepted.accepted_session != null) break;
        }
        const session = seen.dialed_session orelse return error.NoDial;

        broken.drain_failure = true;
        _ = try broken.wake.nudge();
        try std.testing.expectEqual(c.GLOWCAP_ERR_IO, cdrv.glowcap_driver_step(client.raw, 0));
        // The loop's failure closes no session by itself.
        try harness.drainEvents(client.raw, &seen);
        try std.testing.expectEqual(@as(usize, 0), seen.closed_count);
        try expectOk(switch (how) {
            .loop => cdrv.glowcap_driver_close(client.raw, &harness.close_cancel),
            .session => cdrv.glowcap_driver_session_close(client.raw, session, &harness.close_cancel),
        });
        var state: u32 = 0;
        for (0..200) |_| {
            try std.testing.expectEqual(c.GLOWCAP_ERR_IO, cdrv.glowcap_driver_step(client.raw, 0));
            try harness.drainEvents(client.raw, &seen);
            try expectOk(cdrv.glowcap_driver_session_lifecycle_state(client.raw, session, &state));
            if (state == cd.GLOWCAP_LIFECYCLE_CLOSED and seen.closed_count != 0) break;
        }
        try std.testing.expectEqual(cd.GLOWCAP_LIFECYCLE_CLOSED, state);
        try std.testing.expectEqual(@as(usize, 1), seen.closed_count);
        try std.testing.expectEqual(c.GLOWCAP_ERR_IO, seen.closed_result);
        try std.testing.expectEqualStrings("InjectedReadinessFailure", seen.closed_message[0..seen.closed_message_len]);
        try expectOk(cdrv.glowcap_driver_session_release(client.raw, session));
        try expectOk(cdrv.glowcap_driver_session_release(server.raw, accepted.accepted_session));
    }
}
