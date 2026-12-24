//! Calls a partner pipelined onto an answer are accepted work. When that
//! answer settles with the outbound queue at its limit, each one still
//! reaches its outcome and the session stays open.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const codec = glowcap.ocapn.codec;
const session = glowcap.ocapn.session;
const peer_fixture = @import("../../support/peer_fixture.zig");
const pressure = @import("../../support/pressure.zig");

fn receive(peer: *engine.Peer, message: model.Message) !void {
    var frame = try codec.dispatch.encodeMessageForProfile(peer.session_state.codec, peer.allocator, peer.session_state.captp_version, message);
    defer frame.deinit();
    try peer.recvBorrowed(frame.view());
}

/// Queue one call on answer 42 that asks for answer 43, settle 42 while a
/// held reservation keeps the Peer at its waterline, and step until only
/// pressure is left. Then release the hold and step the Peer to rest.
fn settlePressed(peer: *engine.Peer, resolution: model.Resolution) !void {
    try peer.session_state.installInboundAnswer(.from(42));
    try receive(peer, .{ .deliver = .{
        .target = .{ .promise = .{ .answer_position = .from(42) } },
        .args = &.{.{ .string = "ping" }},
        .answer = .from(43),
        .resolve_me_desc = .{ .near = model.NearRef.object(99) },
    } });
    const hold = try pressure.hold(peer);
    try peer.sendServedAnswerResolutionCopying(peer.session_state.answerTargetNamed(.fromWire(.from(42))).?, resolution);
    for (0..24) |_| {
        const outcome = peer.step() catch |err| switch (err) {
            error.OutboundBackpressure => break,
            else => return err,
        };
        if (outcome == .idle) break;
    }
    try std.testing.expect(peer.sessionIsOpen());
    hold.release();
    for (0..24) |_| {
        if (try peer.step() == .idle) return;
    }
    return error.PeerDidNotRest;
}

test "a call queued on an answer that settles to data under pressure breaks its own answer" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    try settlePressed(&peer, .{ .fulfill = .{ .string = "data" } });
    try std.testing.expect(peer.sessionIsOpen());
    try std.testing.expectEqual(session.AnswerStatus.broken, peer.session_state.inboundAnswer(.from(43)).?.status);
}

test "a call queued on an answer that settles to the partner's object under pressure is forwarded" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    try peer.session_state.registerImport(.from(9));
    try settlePressed(&peer, .{ .fulfill = .{ .reference = .{ .far = model.FarRef.object(9) } } });
    try std.testing.expect(peer.sessionIsOpen());
    var forwarded = false;
    while (peer.takeOutbound()) |out| {
        var frame = out;
        defer frame.deinit();
        const body = try codec.dispatch.decodeBodyForProfile(peer.session_state.codec, peer.session_state.captp_version, frame.view());
        if (body == .deliver and body.deliver.target == .near and body.deliver.target.near.export_position.int() == 9) forwarded = true;
    }
    try std.testing.expect(forwarded);
}
