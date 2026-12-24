//! The C report that a transport is gone names the received input or the queued
//! output it discards.

const std = @import("std");
const c = @import("c_abi");
const glowcap = @import("glowcap");
const host = @import("c_abi_host");
const harness = @import("harness.zig");

const stream_framing = glowcap.foundation.stream_framing;

/// Feed `session` everything `from` has queued as one stream chunk.
fn feedCoalesced(from: ?*host.GlowcapHostSession, session: ?*host.GlowcapHostSession) !void {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(std.testing.allocator);
    while (true) {
        var frame: c.GlowcapManagedFrame = undefined;
        const rc = harness.takeOutbound(from, &frame);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
        try harness.expectOk(rc);
        defer c.glowcap_managed_frame_release(&frame);
        var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try stream.appendSlice(std.testing.allocator, stream_framing.renderPrefix(&prefix, frame.len));
        try stream.appendSlice(std.testing.allocator, frame.bytes.?[0..frame.len]);
    }
    try harness.expectOk(host.glowcap_host_session_feed_bytes(session, stream.items.ptr, stream.items.len));
}

test "libglowcap_host: transport_closed reports the received input it discards and retires the session" {
    const acceptor = try harness.newHost(0x95);
    defer _ = host.glowcap_host_release(acceptor);
    const dialer = try harness.newHost(0x96);
    defer _ = host.glowcap_host_release(dialer);
    const designator = "127.0.0.1:7015";
    try harness.ensureAdvertisedLocator(dialer, "tcp");
    try harness.setAdvertisedLocator(acceptor, harness.tcpLocator(designator));
    var accepted: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openAccepted(acceptor, "tcp", 3, &accepted));
    var dialed: ?*host.GlowcapHostSession = null;
    try harness.expectOk(harness.openDialed(dialer, "tcp", 3, designator.ptr, designator.len, &dialed));

    // The dialer opens on the acceptor's hello, so its own hello and its first
    // fetch reach the acceptor together and the fetch waits for a resume.
    _ = try harness.shuttle(accepted, dialed);
    var vow: u64 = 0;
    try harness.expectOk(host.glowcap_host_session_fetch(dialed, "widget", 6, &vow));
    try feedCoalesced(dialed, accepted);
    try std.testing.expect(host.glowcap_host_session_is_open(accepted) != 0);

    const message = "transport gone";
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_SESSION,
        host.glowcap_host_session_transport_closed(accepted, message, message.len),
    );
    var detail: [128]u8 = undefined;
    const detail_len = c.glowcap_last_error(&detail, detail.len);
    try std.testing.expectEqualStrings("host: ReceivedInputDiscarded", detail[0..@intCast(detail_len)]);
    var abort: c.GlowcapLastAbort = undefined;
    try harness.expectOk(host.glowcap_host_session_last_abort(accepted, &abort));
    try std.testing.expectEqualStrings("ReceivedInputDiscarded", abort.error_name.?[0..abort.error_name_len]);

    // The session is retired, and a repeated report returns the same result.
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, host.glowcap_host_session_feed_bytes(accepted, "x", 1));
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_SESSION,
        host.glowcap_host_session_transport_closed(accepted, message, message.len),
    );
}

test "libglowcap_host: transport_closed reports the queued output it discards until the writer takes it" {
    for ([_]bool{ false, true }) |taken| {
        const client = try harness.newHost(0x97);
        defer _ = host.glowcap_host_release(client);
        const server = try harness.newHost(0x98);
        defer _ = host.glowcap_host_release(server);
        const hosts = [_]?*host.GlowcapHost{ client, server };
        var dials = harness.Dials{};
        var watches = harness.Watches{};
        const pair = try harness.openPair(&hosts, client, server, "127.0.0.1:7016", &dials, &watches);
        defer _ = host.glowcap_host_session_release(pair.a);
        defer _ = host.glowcap_host_session_release(pair.b);
        var vow: u64 = 0;
        try harness.expectOk(host.glowcap_host_session_fetch(pair.a, "widget", 6, &vow));

        if (taken) while (true) {
            var frame: c.GlowcapManagedFrame = undefined;
            const rc = harness.takeOutbound(pair.a, &frame);
            if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) break;
            try harness.expectOk(rc);
            c.glowcap_managed_frame_release(&frame);
        };
        const message = "transport gone";
        const expected = if (taken) c.GLOWCAP_OK else c.GLOWCAP_ERR_SESSION;
        try std.testing.expectEqual(expected, host.glowcap_host_session_transport_closed(pair.a, message, message.len));
        var abort: c.GlowcapLastAbort = undefined;
        if (taken) {
            try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, host.glowcap_host_session_last_abort(pair.a, &abort));
            continue;
        }
        var detail: [128]u8 = undefined;
        const detail_len = c.glowcap_last_error(&detail, detail.len);
        try std.testing.expectEqualStrings("host: QueuedOutputDiscarded", detail[0..@intCast(detail_len)]);
        try harness.expectOk(host.glowcap_host_session_last_abort(pair.a, &abort));
        try std.testing.expectEqualStrings("QueuedOutputDiscarded", abort.error_name.?[0..abort.error_name_len]);
        try std.testing.expectEqual(c.GLOWCAP_ERR_SESSION, host.glowcap_host_session_transport_closed(pair.a, message, message.len));
    }
}
