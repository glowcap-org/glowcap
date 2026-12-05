//! Select-or-dial over the Node's exporter cache. A cached exporter serves an
//! enliven only while its session is active and open. One that is finishing
//! still holds the cache entry, so the decision waits for it to leave.

const std = @import("std");
const glowcap = @import("glowcap");
const fixtures = @import("opening_dial_test.zig");
const harness = @import("../harness.zig");

const tcp = glowcap.ocapn.model.transport.tcp;
const address = "127.0.0.1:7124";

test "core host: a finishing cached exporter blocks the enliven decision" {
    const allocator = std.testing.allocator;
    var client = fixtures.newHost(allocator, 0x74);
    defer client.deinit();
    var server = fixtures.newHost(allocator, 0x75);
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const ref = harness.tcpSturdyref(address, "one");
    const accepted = try harness.publishAndOpenAccepted(&server, tcp, address, &.{});
    const first = try fixtures.openDial(&client, tcp, ref);
    const pair = harness.Pair{ .ah = &client, .a = first.session, .bh = &server, .b = accepted };
    try harness.pumpToQuiescence(allocator, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expect(try client.exporterDialed(first.ticket, 0, first.session));
    try std.testing.expect(first.session.sessionOpen());

    try client.beginSessionClose(first.session, .{ .finish = .unbounded }, 0);
    const vows_before = client.vow_ids.next;
    try std.testing.expectError(error.HandshakeIncomplete, client.enlivenCapability(allocator, ref));
    try std.testing.expectEqual(vows_before, client.vow_ids.next);
    try std.testing.expectEqual(@as(usize, 0), client.node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 0), client.pending_enliven_count);
}
