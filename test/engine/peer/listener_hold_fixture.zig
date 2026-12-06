//! Fixtures for tests of a settling listener's hold on its promise's import
//! row, driven through one open `Peer` that imported promise 5.

const std = @import("std");
const glowcap = @import("glowcap");
const foundation = glowcap.foundation;

const codec = glowcap.ocapn.codec;
const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const session = glowcap.ocapn.session;

pub fn drainOutbound(peer: *engine.Peer) !void {
    while ((try peer.step()) != .idle) {}
    while (peer.takeOutbound()) |frame_in| {
        var frame = frame_in;
        frame.deinit();
    }
}

/// Promise 5 with its shortening listener and an application listen on it.
pub const Armed = struct { answer: model.AnswerPosition, listener: model.ExportPosition, row_id: u64 };

pub fn arm(peer: *engine.Peer) !Armed {
    try peer.session_state.registerImport(.from(5));
    try engine.listen.ensureShorteningListener(peer, .from(5));
    const answer = (try engine.listen.listenOnFar(peer, .{ .far = model.FarRef.promise(5) })).position;
    try drainOutbound(peer);
    return .{
        .answer = answer,
        .listener = peer.session_state.resolverExportForAnswer(answer).?,
        .row_id = peer.session_state.shorteningIncarnationForImport(.from(5)).?.row_id,
    };
}

/// The application releases one retain on promise 5. The listener's hold
/// keeps it off the wire.
pub fn releaseFive(peer: *engine.Peer) !void {
    try peer.sendBorrowed(.{ .gc_export = .{ .positions = &.{5}, .deltas = &.{1} } });
    try std.testing.expect((try peer.step()) == .idle);
    try std.testing.expect(peer.takeOutbound() == null);
}

/// The one frame left on the wire releases `delta` retains on promise 5, and
/// the row and its promise entry are gone.
pub fn expectFiveReleased(peer: *engine.Peer, delta: u64) !void {
    while ((try peer.step()) != .idle) {}
    var frame = peer.takeOutbound().?;
    defer frame.deinit();
    const body = try codec.syrup.decodeBodyForProfile(.next, frame.view());
    try std.testing.expectEqual(@as(usize, 1), try body.gc_export.positions.len());
    try std.testing.expectEqual(@as(u64, 5), try body.gc_export.positions.at(0));
    try std.testing.expectEqual(delta, try body.gc_export.deltas.at(0));
    try std.testing.expect(peer.takeOutbound() == null);
    try std.testing.expect(!peer.session_state.holdsImport(.from(5)));
    try std.testing.expect(peer.session_state.findImportedPromise(.from(5)) == null);
}

/// The application releases one retain on promise 5 that no hold keeps.
pub fn sendReleaseFive(peer: *engine.Peer) !void {
    try peer.sendBorrowed(.{ .gc_export = .{ .positions = &.{5}, .deltas = &.{1} } });
}

/// The partner calls `listener` back with `value`.
pub fn callBack(peer: *engine.Peer, listener: model.ExportPosition, value: model.Argument) !void {
    try callBackAs(peer, listener, "fulfill", value);
}

/// The partner calls `listener` back with `outcome`, `fulfill` or `break`.
pub fn callBackAs(peer: *engine.Peer, listener: model.ExportPosition, outcome: []const u8, value: model.Argument) !void {
    var callback = try codec.syrup.encodeMessageForProfile(std.testing.allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(listener.int()) },
        .args = &.{ .{ .symbol = outcome }, value },
    } });
    defer callback.deinit();
    try peer.recvBorrowed(callback.view());
}

/// The next outbound frame, which must be the only one.
pub fn takeOnlyFrame(peer: *engine.Peer) !foundation.Frame {
    while ((try peer.step()) != .idle) {}
    const frame = peer.takeOutbound().?;
    try std.testing.expect(peer.takeOutbound() == null);
    return frame;
}

/// Settling `op:listen` frames and releases of promise 5 the peer sends.
pub const Sent = struct { settling_listens: usize = 0, five_released: u64 = 0 };

pub fn drainCounting(peer: *engine.Peer) !Sent {
    var sent: Sent = .{};
    while ((try peer.step()) != .idle) {}
    while (peer.takeOutbound()) |frame_in| {
        var frame = frame_in;
        defer frame.deinit();
        switch (try codec.syrup.decodeBodyForProfile(.next, frame.view())) {
            .listen => |listen| if (listen.mode == .settling_only) {
                sent.settling_listens += 1;
            },
            .gc_export => |gc_export| for (0..try gc_export.positions.len()) |i| {
                if (try gc_export.positions.at(i) == 5) sent.five_released += try gc_export.deltas.at(i);
            },
            else => {},
        }
    }
    return sent;
}

/// Promise `position` with its shortening listener, whose resolver it returns.
pub fn importPromise(peer: *engine.Peer, position: u64) !model.ExportPosition {
    try peer.session_state.registerImport(.from(position));
    const shortening = peer.session_state.exports.nextPosition();
    try engine.listen.ensureShorteningListener(peer, .from(position));
    try drainOutbound(peer);
    return shortening;
}

/// The partner shortens a promise through its `shortening` resolver to its
/// promise 6.
pub fn shortenToSix(peer: *engine.Peer, shortening: model.ExportPosition) !void {
    try callBack(peer, shortening, .{ .reference = .{ .near = model.NearRef.promise(6) } });
}

/// A Node consumer on promise 5: its listener claimed and its `op:listen` sent.
pub fn nodeListen(peer: *engine.Peer) !model.ExportPosition {
    const listener = try peer.session_state.allocateExport();
    try std.testing.expect(try peer.session_state.claimPromiseSettlingListener(.from(5), listener, null));
    try peer.send(.{ .listen = .{
        .target = .{ .far = model.FarRef.promise(5) },
        .listener = peer.session_state.exportReference(listener).?,
        .mode = .settling_only,
    } });
    try drainOutbound(peer);
    return listener;
}
