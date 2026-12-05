//! A Node dial ticket is charged to the open pool by its owner. A dial a
//! partner's give induced holds the redeem share. A dial an application
//! originated or joined is charged to the general pool alone, so a full
//! redeem share never holds back the application's own enlivens.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const fx = @import("open_fixture.zig");
const Fixture = fx.Fixture;
const node_harness = @import("../../engine/node/harness.zig");

test "an application-owned dial charges the general open pool" {
    var f: Fixture = undefined;
    try f.start(.{ .ms = 10_000 });
    defer f.stop();
    f.resident.hold_connect = true;
    f.runtime.max_pending_redeem_dials = 1;

    // A partner's give naming another exporter fills the redeem share.
    var other = Fixture.locator();
    other.designator = "other.test:1";
    const uri = try model.uri.writePeer(std.testing.allocator, other);
    defer std.testing.allocator.free(uri);
    const node = &f.runtime.core.node;
    const recipient = try node.registerPeer(.{});
    try node.acceptGive(recipient, try node_harness.holdAnswer(node, recipient, 1), "give-1", uri);
    _ = try f.runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 1), f.runtime.redeem_dial_admissions);
    try std.testing.expectEqual(@as(usize, 1), f.runtime.open_admissions);
    try std.testing.expectEqual(@as(usize, 1), f.resident.dial_starts);

    // The application's enliven stages its own dial, and its DIAL opens
    // beside the full share without joining it.
    try f.enliven();
    _ = try f.runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 2), f.resident.dial_starts);
    try std.testing.expectEqual(@as(usize, 2), f.runtime.open_admissions);
    try std.testing.expectEqual(@as(usize, 1), f.runtime.redeem_dial_admissions);
    try std.testing.expectEqual(@as(usize, 2), node.pendingDialCount());
    try std.testing.expectEqual(@as(usize, 1), f.runtime.core.pending_enliven_count);
}
