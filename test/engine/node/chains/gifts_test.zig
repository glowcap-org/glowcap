//! Inline batches chained per recipient session, and their gifts and promises
//! chained per home session: a close retires or fails only the batches that
//! name it, each single removal closes its gaps, and a failed batch cancels
//! exactly its tickets. The first occurrence published is a chain's tail and
//! the last is its head.

const std = @import("std");
const handoff_fixtures = @import("../../../support/handoff_fixtures.zig");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.crypto;
const Node = engine.Node;

const harness = @import("../harness.zig");
const support = @import("support.zig");
const expectChainIsFilter = support.expectChainIsFilter;

fn namesRecipient(_: anytype, row: anytype, peer: engine.PeerHandle) bool {
    return row.recipient_peer == peer;
}

fn batchChain(node: *Node, recipient: engine.PeerHandle) !usize {
    return expectChainIsFilter(node, recipient, "recipient_batches", &node.inline_passable_batches.rows, support.wholeKey, namesRecipient);
}

/// Fulfill a fresh served answer on `recipient` with `count` occurrences of
/// `gift`, which stages one batch, and return its gift tickets in order.
fn stageGifts(node: *Node, recipient: engine.PeerHandle, answer: u64, gift: model.Reference, out: []u64) ![]u64 {
    var references: [4]model.Reference = undefined;
    for (references[0..out.len]) |*reference| reference.* = gift;
    return stageReferences(node, recipient, answer, references[0..out.len], out);
}

/// Fulfill a fresh served answer on `recipient` with `references`, which
/// stages one batch, and return the tickets of its `out.len` gifts in order.
fn stageReferences(node: *Node, recipient: engine.PeerHandle, answer: u64, references: []const model.Reference, out: []u64) ![]u64 {
    const peer = node.peer(recipient).?;
    try peer.session_state.installInboundAnswer(.from(answer));
    const target = peer.session_state.answerTargetNamed(.fromWire(.from(answer))).?;
    var arguments: [4]model.Argument = undefined;
    for (arguments[0..references.len], references) |*argument, reference| argument.* = .{ .reference = reference };
    try peer.sendAnswerTargetResolutionCopying(target, .{ .fulfill = .{ .list = arguments[0..references.len] } });
    for (out) |*ticket| ticket.* = node.nextAction().?.need_gift_id.ticket;
    return out;
}

const Batch = @FieldType(@FieldType(@FieldType(Node, "inline_passable_batches"), "rows").KV, "value");
const Gift = @typeInfo(@FieldType(Batch, "gifts")).pointer.child;

/// Walk `home`'s chain of batch occurrences and require it to hold exactly
/// the gifts and promises homed on `home`, across every batch.
fn homeChain(node: *Node, home: engine.PeerHandle) !usize {
    const Context = struct {
        node: *Node,
        home: engine.PeerHandle,

        pub fn links(self: @This(), key: anytype) ?*const @FieldType(Gift, "home_chain") {
            const batch = self.node.inline_passable_batches.rows.getPtr(key.batch) orelse return null;
            if (key.index < batch.gifts.len) {
                const gift = &batch.gifts[key.index];
                return if (gift.home == self.home) &gift.home_chain else null;
            }
            const index = key.index - batch.gifts.len;
            if (index >= batch.promises.len) return null;
            const promise = &batch.promises[index];
            return if (promise.home == self.home) &promise.home_chain else null;
        }
    };
    const length = try support.walk(node, home, "batch_homes", Context{ .node = node, .home = home });
    var named: usize = 0;
    var batches = node.inline_passable_batches.rows.valueIterator();
    while (batches.next()) |batch| {
        for (batch.gifts) |gift| named += @intFromBool(gift.home == home);
        for (batch.promises) |promise| named += @intFromBool(promise.home == home);
    }
    try std.testing.expectEqual(named, length);
    return length;
}

fn exporterGift(node: *Node, exporter: engine.PeerHandle) !model.Reference {
    try node.peer(exporter).?.session_state.registerImport(.from(4));
    return node.enrollForeign(exporter, model.FarRef.object(4));
}

test "a recipient's close retires only its batches and keeps another recipient's chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xe1)));
    defer node.deinit();

    const closing = try node.registerPeer(.{});
    const staying = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    const gift = try exporterGift(&node, exporter);
    var tickets: [2]u64 = undefined;
    for (0..3) |i| {
        _ = try stageGifts(&node, closing, 60 + i, gift, tickets[0..2]);
        _ = try stageGifts(&node, staying, 70 + i, gift, tickets[0..1]);
    }
    try std.testing.expectEqual(@as(usize, 9), node.pendingGiftEffects());
    try std.testing.expectEqual(@as(usize, 3), try batchChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 3), try batchChain(&node, staying));

    // Logical close retires the recipient's batches while it is a member.
    node.peer(closing).?.closeSession();
    try std.testing.expectEqual(@as(usize, 0), try batchChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 3), node.inline_passable_batches.rows.count());
    node.removePeer(closing);
    try std.testing.expectEqual(@as(usize, 3), node.pendingGiftEffects());
    try std.testing.expectEqual(@as(usize, 3), try batchChain(&node, staying));
    // A second removal finds nothing left to drain.
    node.removePeer(closing);
    try std.testing.expectEqual(@as(usize, 3), try batchChain(&node, staying));
}

test "a failed batch cancels exactly its own tickets" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xe2)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    const gift = try exporterGift(&node, exporter);
    var before: [2]u64 = undefined;
    var failing: [3]u64 = undefined;
    var after: [2]u64 = undefined;
    var elsewhere: [2]u64 = undefined;
    _ = try stageGifts(&node, recipient, 61, gift, &before);
    _ = try stageGifts(&node, recipient, 62, gift, &failing);
    _ = try stageGifts(&node, other, 63, gift, &elsewhere);
    _ = try stageGifts(&node, recipient, 64, gift, &after);

    // Failing the middle ticket takes it, then the batch cancels the rest.
    _ = node.giftIdFailed(failing[1]);
    for (failing) |ticket| try std.testing.expect(!node.hasPendingGift(ticket));
    for (before ++ after ++ elsewhere) |ticket| try std.testing.expect(node.hasPendingGift(ticket));
    try std.testing.expectEqual(@as(usize, 6), node.pendingGiftEffects());
    try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, other));
}

test "each batch removal unlinks the head, a middle row, and the tail" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xe3)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    const gift = try exporterGift(&node, exporter);
    var tickets: [3]u64 = undefined;
    for (&tickets, 0..) |*ticket, i| _ = try stageGifts(&node, recipient, 65 + i, gift, @as(*[1]u64, ticket));

    try std.testing.expectEqual(@as(usize, 3), try batchChain(&node, recipient));
    _ = node.giftIdFailed(tickets[1]);
    try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, recipient));
    _ = node.giftIdFailed(tickets[0]);
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, recipient));
    _ = node.giftIdFailed(tickets[2]);
    try std.testing.expectEqual(@as(usize, 0), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 0), node.pendingGiftEffects());
}

test "removing a recipient without a close retires only its batches" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xe4)));
    defer node.deinit();

    const removed = try node.registerPeer(.{});
    const staying = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    const gift = try exporterGift(&node, exporter);
    var ticket: [1]u64 = undefined;
    for (0..2) |i| {
        _ = try stageGifts(&node, removed, 60 + i, gift, &ticket);
        _ = try stageGifts(&node, staying, 70 + i, gift, &ticket);
    }

    node.removePeer(removed);
    try std.testing.expectEqual(@as(usize, 2), node.inline_passable_batches.rows.count());
    try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, staying));
    try std.testing.expectEqual(@as(usize, 2), node.pendingGiftEffects());
}

test "closing a gift's home unlinks its batches from a recipient that stays" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xe5)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const closing_home = try node.registerPeer(.{});
    const staying_home = try node.registerPeer(.{});
    const closing_gift = try exporterGift(&node, closing_home);
    const staying_gift = try exporterGift(&node, staying_home);
    var ticket: [1]u64 = undefined;
    // The closing home's batches are the chain's tail and head.
    _ = try stageGifts(&node, recipient, 60, closing_gift, &ticket);
    _ = try stageGifts(&node, recipient, 61, staying_gift, &ticket);
    _ = try stageGifts(&node, recipient, 62, closing_gift, &ticket);
    try std.testing.expectEqual(@as(usize, 3), try batchChain(&node, recipient));

    node.peer(closing_home).?.closeSession();
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, recipient));
    node.removePeer(closing_home);
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 1), node.inline_passable_batches.rows.count());

    node.peer(recipient).?.closeSession();
    try std.testing.expectEqual(@as(usize, 0), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 0), node.inline_passable_batches.rows.count());
}

test "a batch that finishes leaves its recipient's chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xe6)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    var counterparts: [3]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ recipient, other, exporter }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xe7 + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();
    const gift = try exporterGift(&node, exporter);
    var tickets: [3]u64 = undefined;
    _ = try stageGifts(&node, recipient, 60, gift, tickets[0..1]);
    _ = try stageGifts(&node, other, 61, gift, tickets[1..2]);
    _ = try stageGifts(&node, recipient, 62, gift, tickets[2..3]);
    try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, recipient));

    // The gift id finishes the tail batch.
    try handoff_fixtures.heard(try node.provideGiftId(tickets[0], &@as([glowcap.ocapn.model.handoff_gift_id_bytes]u8, @splat(0x6f))));
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, other));

    // A promise projection needs no gift id, so its batch finishes as it stages.
    try node.peer(exporter).?.session_state.registerImport(.from(5));
    const promise = try node.enrollForeign(exporter, model.FarRef.promise(5));
    const target = node.peer(recipient).?;
    try target.session_state.registerImport(.from(2));
    try target.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = &.{.{ .reference = promise }} } });
    try std.testing.expectEqual(@as(usize, 1), node.promise_proxies.count());
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 2), node.inline_passable_batches.rows.count());
}

test "cancelling every pending gift resets each recipient's batch chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xea)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    const gift = try exporterGift(&node, exporter);
    var tickets: [2]u64 = undefined;
    _ = try stageGifts(&node, recipient, 60, gift, tickets[0..2]);
    _ = try stageGifts(&node, other, 61, gift, tickets[0..1]);
    _ = try stageGifts(&node, recipient, 62, gift, tickets[0..1]);
    try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, recipient));

    node.cancelPendingGifts();
    try std.testing.expectEqual(@as(usize, 0), node.inline_passable_batches.rows.count());
    try std.testing.expectEqual(support.emptyHead("recipient_batches"), support.headOf(&node, recipient, "recipient_batches"));
    try std.testing.expectEqual(support.emptyHead("recipient_batches"), support.headOf(&node, other, "recipient_batches"));

    // A later batch links onto the reset head, and the recipient's close
    // retires exactly it.
    _ = try stageGifts(&node, recipient, 63, gift, tickets[0..2]);
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 2), node.pendingGiftEffects());
    node.peer(recipient).?.closeSession();
    try std.testing.expectEqual(@as(usize, 0), try batchChain(&node, recipient));
    try std.testing.expectEqual(@as(usize, 0), node.inline_passable_batches.rows.count());
    try std.testing.expectEqual(@as(usize, 0), node.pendingGiftEffects());
}

test "a promise-only batch refused as it finishes leaves its recipient's chain whole" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var node = Node.init(failing.allocator(), @as([crypto.seed_bytes]u8, @splat(0xeb)));
    defer node.deinit();
    defer failing.fail_index = std.math.maxInt(usize);

    const recipient = try node.registerPeer(.{});
    const exporter = try node.registerPeer(.{});
    var counterparts: [2]engine.Peer = undefined;
    for (&counterparts, [_]engine.PeerHandle{ recipient, exporter }, 0..) |*counterpart, peer, i| {
        counterpart.* = try harness.openKeyedSessionWithCounterpart(std.testing.allocator, &node, node.peer(peer).?, @as([crypto.seed_bytes]u8, @splat(@intCast(0xec + i))));
    }
    defer for (&counterparts) |*counterpart| counterpart.deinit();
    const gift = try exporterGift(&node, exporter);
    var tickets: [2]u64 = undefined;
    _ = try stageGifts(&node, recipient, 60, gift, tickets[0..1]);
    _ = try stageGifts(&node, recipient, 61, gift, tickets[1..2]);
    try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, recipient));

    try node.peer(exporter).?.session_state.registerImport(.from(5));
    const promise = try node.enrollForeign(exporter, model.FarRef.promise(5));
    const target = node.peer(recipient).?;
    try target.session_state.registerImport(.from(2));
    // Refuse each allocation the send reaches in turn. A refusal after the
    // batch row was published removes it through the chain.
    var refused_after_publish: usize = 0;
    for (0..512) |attempt| {
        const next_id = node.inline_passable_batches.next_id;
        failing.fail_index = failing.alloc_index + attempt;
        const sent = target.sendBorrowed(.{ .deliver = .{ .target = .{ .far = model.FarRef.object(2) }, .args = &.{.{ .reference = promise }} } });
        failing.fail_index = std.math.maxInt(usize);
        if (sent) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        if (node.inline_passable_batches.next_id != next_id) refused_after_publish += 1;
        try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, recipient));
        try std.testing.expectEqual(@as(usize, 2), node.inline_passable_batches.rows.count());
    } else return error.TestUnexpectedResult;
    try std.testing.expect(refused_after_publish != 0);
    try std.testing.expectEqual(@as(usize, 2), try batchChain(&node, recipient));
}

test "a home's close retires each batch homed on it and leaves the rest" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xb1)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const other = try node.registerPeer(.{});
    const closing = try node.registerPeer(.{});
    const staying = try node.registerPeer(.{});
    const closing_gift = try exporterGift(&node, closing);
    const staying_gift = try exporterGift(&node, staying);
    try node.peer(closing).?.session_state.registerImport(.from(5));
    const closing_promise = try node.enrollForeign(closing, model.FarRef.promise(5));

    // Two gifts and a promise homed on the closing session, one gift between.
    var tickets: [3]u64 = undefined;
    var unrelated: [1]u64 = undefined;
    var elsewhere: [1]u64 = undefined;
    _ = try stageReferences(&node, recipient, 60, &.{ closing_gift, staying_gift, closing_promise, closing_gift }, &tickets);
    _ = try stageGifts(&node, recipient, 61, staying_gift, &unrelated);
    _ = try stageGifts(&node, other, 62, staying_gift, &elsewhere);
    try std.testing.expectEqual(@as(usize, 3), try homeChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 3), try homeChain(&node, staying));

    node.peer(closing).?.closeSession();
    try std.testing.expectEqual(@as(usize, 2), node.inline_passable_batches.rows.count());
    for (tickets) |ticket| try std.testing.expect(!node.hasPendingGift(ticket));
    try std.testing.expect(node.hasPendingGift(unrelated[0]));
    try std.testing.expect(node.hasPendingGift(elsewhere[0]));
    try std.testing.expectEqual(@as(usize, 0), try homeChain(&node, closing));
    try std.testing.expectEqual(@as(usize, 2), try homeChain(&node, staying));
    try std.testing.expectEqual(@as(usize, 1), try batchChain(&node, recipient));
    node.removePeer(closing);
    try std.testing.expectEqual(@as(usize, 2), node.inline_passable_batches.rows.count());
    try std.testing.expectEqual(@as(usize, 2), try homeChain(&node, staying));
}

test "a batch failed for another reason leaves no occurrence on any chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xb2)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const first = try node.registerPeer(.{});
    const second = try node.registerPeer(.{});
    var tickets: [2]u64 = undefined;
    _ = try stageReferences(&node, recipient, 60, &.{ try exporterGift(&node, first), try exporterGift(&node, second) }, &tickets);
    try std.testing.expectEqual(@as(usize, 1), try homeChain(&node, first));
    try std.testing.expectEqual(@as(usize, 1), try homeChain(&node, second));

    _ = node.giftIdFailed(tickets[1]);
    try std.testing.expectEqual(@as(usize, 0), node.inline_passable_batches.rows.count());
    try std.testing.expectEqual(@as(usize, 0), try homeChain(&node, first));
    try std.testing.expectEqual(@as(usize, 0), try homeChain(&node, second));
}

test "each batch removal unlinks a home chain's head, middle, and tail past another home's" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0xb3)));
    defer node.deinit();

    const recipient = try node.registerPeer(.{});
    const first = try node.registerPeer(.{});
    const second = try node.registerPeer(.{});
    const first_gift = try exporterGift(&node, first);
    const second_gift = try exporterGift(&node, second);
    var tickets: [4][2]u64 = undefined;
    for (&tickets, 0..) |*batch, i| _ = try stageReferences(&node, recipient, 65 + i, &.{ first_gift, second_gift }, batch);
    try std.testing.expectEqual(@as(usize, 4), try homeChain(&node, first));
    try std.testing.expectEqual(@as(usize, 4), try homeChain(&node, second));

    // The newest batch heads each chain, so the oldest is a tail with a row before it.
    for ([_]usize{ 1, 3, 0 }, [_]usize{ 3, 2, 1 }) |failed, left| { // middle, head, tail
        _ = node.giftIdFailed(tickets[failed][0]);
        try std.testing.expectEqual(left, try homeChain(&node, first));
        try std.testing.expectEqual(left, try homeChain(&node, second));
    }
}
