//! Owner cancellation seals the Node's dials: nothing opens after it, and
//! every dial it found leaves once its running routes are accounted for.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const crypto = glowcap.crypto;
const BreakCause = glowcap.foundation.break_cause.BreakCause;

const Node = engine.Node;
const harness = @import("../harness.zig");

test "a give accepted after owner cancellation opens no dial and fails its answer" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0x45)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    var cancellations = node.requestDialCancellations();
    try std.testing.expect(cancellations.next() == null);

    // Nothing would cancel a dial opened now, and the owner waits for every
    // pending dial before it closes.
    try node.acceptGive(recipient, try harness.holdAnswer(&node, recipient, 41), "give-late", "ocapn://127.0.0.1%3A9050.tcp");
    try std.testing.expectEqual(@as(usize, 0), node.pendingDialCount());
    const failed = node.nextAction().?;
    try std.testing.expectEqual(@as(u64, 41), failed.fail.dest.answer.answer.position.int());
    try std.testing.expectEqualStrings("host closing", failed.fail.reason.text);
    try std.testing.expectEqual((BreakCause{}).withWithdrawal(), failed.fail.reason.cause);
    try std.testing.expect(node.nextAction() == null);
}

test "dial effect admission and rollback act only on the scheduled route" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0x47)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    try node.acceptInlineGive(recipient, 1, "give", "ocapn://127.0.0.1%3A9050.tcp");
    const ticket = node.nextAction().?.dial.pending;
    node.rollbackDialEffect(ticket, 0);
    node.rollbackDialEffect(ticket, 0);
    for ([_]usize{ 1, std.math.maxInt(usize) }) |index| {
        try std.testing.expect(!node.dialEffectBeginnable(ticket, index));
        try std.testing.expect(!node.beginDialEffect(ticket, index));
    }
    try std.testing.expect(node.dialEffectBeginnable(ticket, 0));
    try std.testing.expect(node.beginDialEffect(ticket, 0));
    node.rollbackDialEffect(ticket, std.math.maxInt(usize));
    try std.testing.expect(!node.beginDialEffect(ticket, 0));
    try std.testing.expect(node.pendingDialForCompletion(ticket, 0) != null);
}

test "a cancelled dial whose executor refused it leaves without a cancellation report" {
    var node = Node.init(std.testing.allocator, @as([crypto.seed_bytes]u8, @splat(0x46)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    try node.acceptGive(recipient, try harness.holdAnswer(&node, recipient, 51), "give-one", "ocapn://127.0.0.1%3A9050.tcp");
    const ticket = node.nextAction().?.dial.pending;
    var cancellations = node.requestDialCancellations();
    try std.testing.expect(cancellations.next() != null);
    try std.testing.expect(cancellations.next() == null);

    // The executor never started the route, so no physical cancellation
    // will ever be reported for it.
    node.rollbackDialEffect(ticket, 0);
    try std.testing.expectEqual(@as(usize, 0), node.pendingDialCount());
    node.dialCancelled(ticket, 0);
}
