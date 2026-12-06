//! A local promise projection as a test reads it: its stored settlement by
//! its export, and its listener's fire and release as frames.

const std = @import("std");
const glowcap = @import("glowcap");

const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;

/// The resolution stored for the projection exported at `export_position`,
/// or null while it is pending or once it is collected.
pub fn resolution(state: *session.Session, export_position: model.ExportPosition) ?*const model.Resolution {
    const answer = state.answerForLocalPromiseExport(export_position) orelse return null;
    return state.peekResolutionNamed(answer);
}

/// Take the next frame and expect the release of one listener import.
pub fn expectListenerRelease(peer: *engine.Peer, expected_position: u64) !void {
    var frame = peer.takeOutbound() orelse return error.MissingListenerRelease;
    defer frame.deinit();
    const body = try codec.syrup.decodeBodyForProfile(peer.session_state.captp_version, frame.view());
    try std.testing.expect(body == .gc_export);
    try std.testing.expectEqual(@as(usize, 1), try body.gc_export.positions.len());
    try std.testing.expectEqual(expected_position, try body.gc_export.positions.at(0));
    try std.testing.expectEqual(@as(usize, 1), try body.gc_export.deltas.len());
    try std.testing.expectEqual(@as(u64, 1), try body.gc_export.deltas.at(0));
}

/// Take the next frame and expect a settlement delivered to `expected_listener`.
pub fn expectListenerFire(peer: *engine.Peer, expected_listener: u64, expected_bytes: []const u8) !void {
    var frame = peer.takeOutbound() orelse return error.MissingListenerFire;
    defer frame.deinit();
    // Decoding our own outbound frame applies the receiver-perspective flip:
    // the fire's `far` listener was encoded `<desc:export N>`, which decodes
    // to `.near{export_position=N}` (the partner's view of its own export).
    const view = try codec.syrup.decodeBodyForProfile(peer.session_state.captp_version, frame.view());
    try std.testing.expectEqual(expected_listener, view.deliver.target.near.export_position.int());
    try std.testing.expectEqualStrings(expected_bytes, (try view.deliver.args.at(1)).bytes);
}
