//! A parked withdraw answers the exact question that asked for the gift, even
//! when the partner has released the answer position and reused it for
//! another call. A resolver sent with the withdraw still hears the gift. With
//! no resolver nobody is left to hear it, and the gift stays deposited.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const session = glowcap.ocapn.session;
const crypto = glowcap.crypto;
const syrup = glowcap.ocapn.codec.syrup;
const peer_fixture = @import("../../support/peer_fixture.zig");

const fixtures = @import("fixtures.zig");
const repeated = fixtures.repeated;
const gifter_session = fixtures.gifter_session;
const gifter_side = fixtures.gifter_side;
const receiving_session = fixtures.receiving_session;
const gift_id_a = fixtures.gift_id_a;
const sideOf = fixtures.sideOf;
const GifterSessionFixture = fixtures.GifterSessionFixture;
const signedGive = fixtures.signedGive;
const signedReceive = fixtures.signedReceive;

fn feed(peer: *engine.Peer, message: model.Message) !void {
    try peer.feedOwned(try syrup.encodeMessageForProfile(peer.allocator, peer.session_state.captp_version, message));
    while ((try peer.step()) != .idle) {}
    while (peer.pollEvent()) |value| {
        var event = value;
        event.deinit();
    }
}

test "a parked withdraw whose answer was released settles only its own resolver" {
    const allocator = std.testing.allocator;
    const Case = struct { version: model.CaptpVersion, reuse: bool };
    for ([_]Case{
        .{ .version = .next, .reuse = false },
        .{ .version = .next, .reuse = true },
        .{ .version = .v1_0, .reuse = false },
        .{ .version = .v1_0, .reuse = true },
    }) |case| {
        const reuse = case.reuse;
        const resolver: ?model.Reference = if (case.version == .next) .{ .near = model.NearRef.object(0) } else null;
        const gifter_secret = crypto.SecretKey.fromSeed(repeated(32, 0x61));
        const recipient_secret = crypto.SecretKey.fromSeed(repeated(32, 0x62));
        const recipient_pub = recipient_secret.publicKey();
        const recipient_side = sideOf(recipient_pub);

        var give_signed: []u8 = undefined;
        var give_sig: crypto.Signature = undefined;
        const give = try signedGive(gift_id_a[0..], recipient_pub.asBytes(), &gifter_secret, &give_signed, &give_sig, allocator);
        defer allocator.free(give_signed);
        var receive_signed: []u8 = undefined;
        var receive_sig: crypto.Signature = undefined;
        const receive = try signedReceive(give, receiving_session[0..], &recipient_side, 1, &recipient_secret, &receive_signed, &receive_sig, allocator);
        defer allocator.free(receive_signed);

        var exporter = peer_fixture.openPeerWith(allocator, .{ .captp_version = case.version });
        defer exporter.deinit();
        var resolver_fixture: GifterSessionFixture = .{
            .side = gifter_side,
            .session_name = gifter_session,
            .key = gifter_secret.publicKey().bytes,
            .gifts = exporter.giftRegistry(),
        };
        var node = engine.Node.init(allocator, repeated(32, 0x63));
        defer node.deinit();
        node.setGifterSessionResolver(resolver_fixture.resolver());
        resolver_fixture.peer_handle = try node.registerPeerOver(&exporter);
        try exporter.session_state.transitionToOpen();

        var handoff_arg = model.Handoff{ .receive = receive };
        try feed(&exporter, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(0) },
            .args = &.{ .{ .symbol = "withdraw-gift" }, .{ .handoff = &handoff_arg } },
            .answer = .from(1),
            .resolve_me_desc = resolver,
        } });
        try std.testing.expectEqual(@as(usize, 1), exporter.pendingWithdrawCount());

        // The partner gives up on the withdraw, and may reuse its position
        // for an unrelated call, here one the bootstrap object does not serve.
        try feed(&exporter, .{ .gc_answer = .{ .positions = &.{1} } });
        if (reuse) try feed(&exporter, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(0) },
            .args = &.{.{ .bytes = "unrelated call" }},
            .answer = .from(1),
            .resolve_me_desc = resolver,
        } });
        while (exporter.takeOutbound()) |value| {
            var frame = value;
            frame.deinit();
        }

        try exporter.session_state.registerImport(.from(9));
        try exporter.giftRegistry().depositOwned(
            allocator,
            exporter.session_state.limits,
            null,
            gift_id_a[0..],
            .{ .far = .{ .import_position = .from(9) } },
        );
        exporter.noteHandoffChange(engine.node_services.HandoffDependency.init(
            exporter.node_services.get().?.peer_handle,
            gift_id_a[0..],
        ));
        while ((try exporter.step()) != .idle) {}

        // The resolver sent with the withdraw is still owed the gift. With
        // no resolver nobody is, so the gift stays deposited.
        var callbacks: usize = 0;
        while (exporter.takeOutbound()) |value| {
            var frame = value;
            defer frame.deinit();
            const body = try syrup.decodeBodyForProfile(case.version, frame.view());
            try std.testing.expect(body == .deliver);
            try std.testing.expectEqual(@as(u64, 0), body.deliver.target.near.export_position.int());
            try std.testing.expectEqualStrings("fulfill", (try body.deliver.args.at(0)).symbol);
            callbacks += 1;
        }
        try std.testing.expectEqual(@as(usize, if (resolver != null) 1 else 0), callbacks);
        try std.testing.expectEqual(@as(usize, 0), exporter.pendingWithdrawCount());
        try std.testing.expectEqual(resolver == null, exporter.giftRegistry().giftLive(gift_id_a[0..]));
        if (reuse)
            try std.testing.expectEqual(session.AnswerStatus.pending, exporter.session_state.inboundAnswer(.from(1)).?.status);
        try std.testing.expect(exporter.sessionIsOpen());
    }
}
