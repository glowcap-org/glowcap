//! Whole-frame C ingress preserves the Host's size refusal and typed abort.
const std = @import("std");
const c = @import("c_abi");
const host = @import("c_abi_host");
const harness = @import("harness.zig");

test "libglowcap_host: whole-frame feed refuses an over-cap hello and retains the abort" {
    var tiny: ?*host.GlowcapHost = null;
    const seed = harness.hostSeed(0x91);
    try harness.expectOk(host.glowcap_host_new(&seed, seed.len, 64, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &tiny));
    defer _ = host.glowcap_host_release(tiny);
    const dialer = try harness.newHost(0x92);
    defer _ = host.glowcap_host_release(dialer);
    const designator = "127.0.0.1:7005";
    try harness.ensureAdvertisedLocator(dialer, "tcp");
    try harness.setAdvertisedLocator(tiny, harness.tcpLocator(designator));
    var accepted: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openAccepted(tiny, "tcp", 3, &accepted));
    var dialed: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openDialed(dialer, "tcp", 3, designator.ptr, designator.len, &dialed));
    var hello: c.GlowcapManagedFrame = undefined;
    try harness.expectOk(harness.takeOutbound(dialed, &hello));
    defer c.glowcap_managed_frame_release(&hello);
    try std.testing.expect(hello.len > 64);
    const borrowed: c.GlowcapFrame = .{ .bytes = hello.bytes, .len = hello.len, .shape = hello.shape };
    try std.testing.expectEqual(c.GLOWCAP_ERR_FRAME_TOO_LARGE, host.glowcap_host_session_feed(accepted, &borrowed));
    var abort_info: c.GlowcapLastAbort = undefined;
    try harness.expectOk(host.glowcap_host_session_last_abort(accepted, &abort_info));
    try std.testing.expect(abort_info.has_kind != 0);
    try std.testing.expectEqualStrings("ResourceExhausted", abort_info.kind_name.?[0..abort_info.kind_name_len]);
}

/// Feed one zero-length frame to a fresh accepted session and require the
/// codec's refusal: `GLOWCAP_ERR_CODEC`, a recorded `MalformedFrame` abort,
/// and a session that refuses the next frame as closed.
fn expectEmptyFrameAborts(raw: ?*host.GlowcapHost, bytes: ?[*]const u8) !void {
    var session: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openAccepted(raw, "tcp", 3, &session));
    const empty: c.GlowcapFrame = .{ .bytes = bytes, .len = 0, .shape = c.GLOWCAP_FRAME_SHAPE_BYTE };
    try std.testing.expectEqual(c.GLOWCAP_ERR_CODEC, host.glowcap_host_session_feed(session, &empty));
    var abort_info: c.GlowcapLastAbort = undefined;
    try harness.expectOk(host.glowcap_host_session_last_abort(session, &abort_info));
    try std.testing.expect(abort_info.has_kind != 0);
    try std.testing.expectEqualStrings("MalformedFrame", abort_info.kind_name.?[0..abort_info.kind_name_len]);
    try std.testing.expectEqual(c.GLOWCAP_ERR_SESSION, host.glowcap_host_session_feed(session, &empty));
}

test "libglowcap_host: whole-frame feed hands a zero-length frame to the codec, NULL or not" {
    const raw = try harness.newHost(0x93);
    defer _ = host.glowcap_host_release(raw);
    const storage: [1]u8 = .{0};
    try expectEmptyFrameAborts(raw, null);
    try expectEmptyFrameAborts(raw, &storage);

    var untouched: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openAccepted(raw, "tcp", 3, &untouched));
    const null_long: c.GlowcapFrame = .{ .bytes = null, .len = 1, .shape = c.GLOWCAP_FRAME_SHAPE_BYTE };
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, host.glowcap_host_session_feed(untouched, &null_long));
    var abort_info: c.GlowcapLastAbort = undefined;
    try std.testing.expect(host.glowcap_host_session_last_abort(untouched, &abort_info) != c.GLOWCAP_OK);
}
