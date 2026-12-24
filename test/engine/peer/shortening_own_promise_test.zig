//! A remote promise that settles to a promise of the listening side. The
//! partner fires the shortening listener with that promise and discards the
//! settling one, so the session stays open, a waiting answer hears a
//! fulfillment with the promise, and a later listen is refused because no
//! listen sent for it would be answered.

const std = @import("std");
const glowcap = @import("glowcap");

const codec = glowcap.ocapn.codec;
const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const peer_fixture = @import("../../support/peer_fixture.zig");

const Peer = engine.Peer;

fn drainOutbound(peer: *Peer) !void {
    while ((try peer.step()) != .idle) {}
    while (peer.takeOutbound()) |frame_in| {
        var frame = frame_in;
        frame.deinit();
    }
}

/// Import promise 5 with its shortening listener, and hand the partner a
/// promise of this side. Returns that promise's export and the resolver.
fn importAndExportPromise(peer: *Peer) !struct { own: model.ExportPosition, resolver: model.ExportPosition } {
    try peer.session_state.registerImport(.from(5));
    const own = try peer.session_state.allocateLocalPromiseProjection();
    const resolver = peer.session_state.exports.nextPosition();
    try engine.listen.ensureShorteningListener(peer, .from(5));
    try peer.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = model.FarRef.promise(5) },
        .args = &.{.{ .reference = .{ .near = model.NearRef.promise(own.export_position.int()) } }},
    } });
    try drainOutbound(peer);
    return .{ .own = own.export_position, .resolver = resolver };
}

/// The partner fulfills `listener` with this side's promise `own`, which it
/// names as an export of the receiver.
fn fulfillWithOwnPromise(peer: *Peer, listener: model.ExportPosition, own: model.ExportPosition) !void {
    const args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .far = model.FarRef.promise(own.int()) } },
    };
    var callback = try codec.syrup.encodeMessageForProfile(std.testing.allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(listener.int()) },
        .args = &args,
    } });
    defer callback.deinit();
    try peer.recvBorrowed(callback.view());
}

fn expectFulfilledWithOwnPromise(peer: *Peer, answer: model.AnswerPosition, own: model.ExportPosition) !void {
    var event = peer.pollEvent().?;
    defer event.deinit();
    const resolved = event.view().resolve;
    try std.testing.expectEqual(answer, resolved.answer);
    try std.testing.expectEqual(own, resolved.resolution.fulfill.reference.near.export_position);
}

test "a promise shortened onto this side's own promise keeps the session" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const held = try importAndExportPromise(&peer);

    try fulfillWithOwnPromise(&peer, held.resolver, held.own);

    try std.testing.expect(peer.sessionIsOpen());
    try std.testing.expect(peer.pollEvent() == null);
    // The partner fires a shortening listener once.
    try std.testing.expectError(error.UnexpectedMessage, fulfillWithOwnPromise(&peer, held.resolver, held.own));
}

test "a shortening onto an export that is no own promise is refused" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const held = try importAndExportPromise(&peer);
    const object = try peer.exportNextObject();

    try std.testing.expectError(error.UnexpectedMessage, fulfillWithOwnPromise(&peer, held.resolver, .from(object)));
}

test "a listen waiting on a promise hears the own promise it shortened onto" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const held = try importAndExportPromise(&peer);
    const answer = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
    try drainOutbound(&peer);

    try fulfillWithOwnPromise(&peer, held.resolver, held.own);

    try expectFulfilledWithOwnPromise(&peer, answer, held.own);
    try std.testing.expect(peer.sessionIsOpen());
}

test "a listen after a promise shortened onto an own promise is refused and sends nothing" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const held = try importAndExportPromise(&peer);
    try fulfillWithOwnPromise(&peer, held.resolver, held.own);

    try std.testing.expectError(
        error.InvalidReference,
        engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) }),
    );
    while ((try peer.step()) != .idle) {}
    try std.testing.expect(peer.takeOutbound() == null);
    try std.testing.expect(peer.sessionIsOpen());
}

test "a waited promise shortened onto one already shortened to an own promise is refused" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const held = try importAndExportPromise(&peer);
    try peer.session_state.registerImport(.from(6));
    const second_resolver = peer.session_state.exports.nextPosition();
    try engine.listen.ensureShorteningListener(&peer, .from(6));
    _ = try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(6) });
    try drainOutbound(&peer);
    try fulfillWithOwnPromise(&peer, held.resolver, held.own);

    // The partner discarded promise 5's settling listener, so a listen moved
    // onto it would wait forever.
    const args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .near = model.NearRef.promise(5) } },
    };
    var callback = try codec.syrup.encodeMessageForProfile(std.testing.allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(second_resolver.int()) },
        .args = &args,
    } });
    defer callback.deinit();
    try std.testing.expectError(error.InvalidReference, peer.recvBorrowed(callback.view()));
}
