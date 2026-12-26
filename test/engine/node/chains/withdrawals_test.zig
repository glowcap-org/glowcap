//! Pending withdrawals chained per exporter session: an exporter's close
//! fails only its own withdrawals, and a claimed resolve closes its gap.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const crypto = glowcap.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const support = @import("support.zig");
const expectChainIsFilter = support.expectChainIsFilter;

const Rows = @FieldType(@FieldType(@FieldType(Node, "redeems"), "withdrawals"), "rows");
const Key = @FieldType(Rows.KV, "key");

fn exporterKey(exporter: engine.PeerHandle, answer: u64) Key {
    return .{ .peer_handle = exporter, .answer = answer };
}

fn namesExporter(key: Key, _: anytype, peer: engine.PeerHandle) bool {
    return key.peer_handle == peer;
}

fn withdrawChain(node: *Node, exporter: engine.PeerHandle) !usize {
    return expectChainIsFilter(node, exporter, "withdrawals", &node.redeems.withdrawals.rows, exporterKey, namesExporter);
}

/// The chain's keys from head to tail.
fn chainKeys(node: *Node, exporter: engine.PeerHandle, out: []Key) []Key {
    var cursor = support.headOf(node, exporter, "withdrawals");
    var len: usize = 0;
    while (cursor != support.emptyHead("withdrawals")) : (len += 1) {
        out[len] = exporterKey(exporter, cursor);
        cursor = node.redeems.withdrawals.rows.getPtr(out[len]).?.chain.next;
    }
    return out[0..len];
}

/// Accept `count` gives for `locator` on `recipient`, then complete their
/// one dial on `exporter`, which begins every withdrawal.
fn beginWithdrawals(node: *Node, recipient: engine.PeerHandle, exporter: engine.PeerHandle, locator: []const u8, first_answer: u64, count: usize) !void {
    const give = try harness.testGiveBytes(node.allocator);
    defer node.allocator.free(give);
    for (0..count) |i| try node.acceptGive(recipient, try harness.holdAnswer(node, recipient, first_answer + i), give, locator);
    const dial = node.nextAction().?;
    _ = try node.exporterDialed(dial.dial.pending, 0, exporter);
    for (0..count) |_| _ = node.nextAction().?; // each withdraw's flush
}

test "an exporter's close fails only its withdrawals and keeps another exporter's chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xd1)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const closing = try node.registerPeer(.{});
    const staying = try node.registerPeer(.{});
    var closing_counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(closing).?, @as([crypto.seed_bytes]u8, @splat(0xd2)));
    defer closing_counterpart.deinit();
    var staying_counterpart = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(staying).?, @as([crypto.seed_bytes]u8, @splat(0xd3)));
    defer staying_counterpart.deinit();

    try beginWithdrawals(&node, recipient, closing, "ocapn://127.0.0.1%3A9171.tcp", 80, 3);
    try beginWithdrawals(&node, recipient, staying, "ocapn://127.0.0.1%3A9172.tcp", 90, 3);
    try std.testing.expectEqual(@as(usize, 3), try withdrawChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 3), try withdrawChain(&node, staying));

    // A claimed resolve unlinks the middle row.
    var keys: [3]Key = undefined;
    const middle = chainKeys(&node, closing, &keys)[1];
    try std.testing.expect(try node.claimResolve(closing, harness.withdrawTarget(&node, closing, middle.answer), .{ .far = .object(5) }));
    _ = node.nextAction().?; // the settle
    try std.testing.expectEqual(@as(usize, 2), try withdrawChain(&node, closing));

    node.removePeer(closing);
    for (0..2) |_| try std.testing.expectEqualStrings("exporter connection closed", node.nextAction().?.fail.reason.text);
    try std.testing.expect(node.nextAction() == null);
    try std.testing.expectEqual(@as(usize, 3), node.redeems.withdrawals.rows.count());
    try std.testing.expectEqual(@as(usize, 3), try withdrawChain(&node, staying));
    // A second removal finds nothing left to drain.
    node.removePeer(closing);
    try std.testing.expect(node.nextAction() == null);

    // Claims unlink the head and then the tail.
    const order = chainKeys(&node, staying, &keys);
    const head = order[0];
    const tail = order[2];
    try std.testing.expect(try node.claimResolve(staying, harness.withdrawTarget(&node, staying, head.answer), .{ .far = .object(6) }));
    try std.testing.expectEqual(@as(usize, 2), try withdrawChain(&node, staying));
    try std.testing.expect(try node.claimResolve(staying, harness.withdrawTarget(&node, staying, tail.answer), .{ .far = .object(7) }));
    try std.testing.expectEqual(@as(usize, 1), try withdrawChain(&node, staying));
}

test "a claim refused for memory leaves its withdrawal on the chain" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var node = Node.init(failing.allocator(), @as([crypto.seed_bytes]u8, @splat(0xd6)));
    defer node.deinit();
    defer failing.fail_index = std.math.maxInt(usize);

    const recipient = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    var counterpart = try harness.openKeyedSessionWithCounterpart(std.testing.allocator, &node, node.peer(exporter).?, @as([crypto.seed_bytes]u8, @splat(0xd7)));
    defer counterpart.deinit();
    try beginWithdrawals(&node, recipient, exporter, "ocapn://127.0.0.1%3A9174.tcp", 100, 2);

    var keys: [2]Key = undefined;
    const head = chainKeys(&node, exporter, &keys)[0];
    const target = harness.withdrawTarget(&node, exporter, head.answer);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, node.claimResolve(exporter, target, .{ .far = .object(8) }));
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 2), try withdrawChain(&node, exporter));
    try std.testing.expectEqual(@as(u32, 2), node.peers.getPtr(exporter).?.pending_withdraw_count);
    try std.testing.expect(node.nextAction() == null);

    // The retried claim takes the row once.
    try std.testing.expect(try node.claimResolve(exporter, target, .{ .far = .object(8) }));
    _ = node.nextAction().?.settle;
    try std.testing.expectEqual(@as(usize, 1), try withdrawChain(&node, exporter));
    try std.testing.expect(!try node.claimResolve(exporter, target, .{ .far = .object(8) }));

    // The exporter's close fails the one left.
    node.removePeer(exporter);
    try std.testing.expectEqualStrings("exporter connection closed", node.nextAction().?.fail.reason.text);
    try std.testing.expect(node.nextAction() == null);
}
