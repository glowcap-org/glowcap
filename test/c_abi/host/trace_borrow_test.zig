//! A popped trace record is lent until the next pop: a fact the Host captures
//! in between does not overwrite the bytes the caller is still reading.
const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const harness = @import("harness.zig");
const widgetBehavior = @import("behaviors.zig").widgetBehavior;
const expectOk = harness.expectOk;

test "libglowcap_host: a popped trace record keeps its bytes until the next pop" {
    const dialer = try harness.newHost(0x41);
    defer _ = cd.glowcap_host_release(dialer);
    const acceptor = try harness.newHost(0x42);
    defer _ = cd.glowcap_host_release(acceptor);
    // One slot, so the record popped below is the only window a later
    // capture could land in.
    try expectOk(cd.glowcap_host_set_trace_queue(dialer, 1, 96));

    var dials = harness.Dials{};
    var watches = harness.Watches{};
    const hosts = [_]?*cd.GlowcapHost{ dialer, acceptor };
    const pair = try harness.openPair(&hosts, dialer, acceptor, "127.0.0.1:7004", &dials, &watches);
    defer _ = cd.glowcap_host_session_release(pair.a);
    defer _ = cd.glowcap_host_session_release(pair.b);

    var open: cd.GlowcapTraceEvent = undefined;
    try expectOk(cd.glowcap_host_next_trace(dialer, &open));
    try std.testing.expectEqual(cd.GLOWCAP_TRACE_SESSION_OPEN, open.kind);
    var session_id: [64]u8 = undefined;
    @memcpy(&session_id, open.session_id.?[0..open.session_id_len]);

    // The dialer sends and receives while the open is still lent.
    try expectOk(cd.glowcap_host_publish(acceptor, "widget", 6, widgetBehavior, null, null));
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    try std.testing.expectEqualSlices(u8, &session_id, open.session_id.?[0..open.session_id_len]);

    // The next pop returns the slot, and the gap is reported on the next
    // record the ring captures.
    var next: cd.GlowcapTraceEvent = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_next_trace(dialer, &next));
    try expectOk(cd.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));
    try harness.pump(&hosts, &.{pair}, &dials, &watches);
    try expectOk(cd.glowcap_host_next_trace(dialer, &next));
    try std.testing.expectEqual(cd.GLOWCAP_TRACE_MESSAGE, next.kind);
    try std.testing.expect(next.dropped > 0);
}
