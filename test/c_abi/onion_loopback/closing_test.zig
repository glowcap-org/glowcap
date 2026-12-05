//! A closing onion netlayer refuses with `GLOWCAP_ERR_CLOSED` wherever its
//! I/O task fails to start, apart from I/O it cannot schedule, which stays
//! `GLOWCAP_ERR_IO`: the blocking connect and listen admitted before the
//! seal, and the provider's staged connect and listen after it.

const std = @import("std");

const c = @import("c_abi");
const cdrv = @import("c_abi_driver");
const co = @import("c_abi_net_transport_onion");

const harness = @import("harness.zig");
const SealingHost = @import("../../support/c_abi_counting_alloc.zig").SealingHost(co.GlowcapOnionNetlayer, co.glowcap_onion_netlayer_shutdown);

/// Endpoints nothing listens on: every verb here refuses before a socket.
const endpoint = "127.0.0.1:9";
const config: co.GlowcapOnionConfig = .{
    .socks = endpoint.ptr,
    .socks_len = endpoint.len,
    .control_endpoint = endpoint.ptr,
    .control_endpoint_len = endpoint.len,
};

const Diagnostic = struct {
    bytes: [128]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Diagnostic) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Run one blocking verb on a netlayer that seals at the verb's first
/// allocation, then require CLOSED, its diagnostic, and every byte returned.
fn expectSealedRefusal(comptime verb: fn (*co.GlowcapOnionNetlayer, *Diagnostic) i32, expected_text: []const u8) !void {
    var host = SealingHost{};
    const spec = host.spec();
    var ctx: ?*c.GlowcapContext = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, c.glowcap_context_new_with_allocator(&spec, &ctx));
    var netlayer: ?*co.GlowcapOnionNetlayer = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, co.glowcap_onion_netlayer_new_in(ctx, &config, &netlayer));
    host.seal = netlayer.?;
    var diagnostic: Diagnostic = .{};
    const code = verb(netlayer.?, &diagnostic);
    harness.releaseOnionNetlayer(netlayer);
    c.glowcap_context_release(ctx);

    try std.testing.expect(host.seal == null);
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, code);
    try std.testing.expectEqualStrings(expected_text, diagnostic.slice());
    try std.testing.expect(host.counting.balanced());
}

fn connect(netlayer: *co.GlowcapOnionNetlayer, diagnostic: *Diagnostic) i32 {
    var conn: ?*co.GlowcapOnionConn = null;
    const code = co.glowcap_onion_connect(netlayer, harness.service_id.ptr, harness.service_id.len, c.GLOWCAP_CODEC_SYRUP, harness.frame_cap, &conn, &diagnostic.bytes, diagnostic.bytes.len, &diagnostic.len);
    if (conn != null) return c.GLOWCAP_ERR_INTERNAL;
    return code;
}

fn listen(netlayer: *co.GlowcapOnionNetlayer, diagnostic: *Diagnostic) i32 {
    var listener: ?*co.GlowcapOnionListener = null;
    const code = co.glowcap_onion_listen(netlayer, null, 0, null, null, 0, null, &listener, &diagnostic.bytes, diagnostic.bytes.len, &diagnostic.len);
    if (listener != null) return c.GLOWCAP_ERR_INTERNAL;
    return code;
}

test "c-abi onion connect and listen admitted before their netlayer seals refuse CLOSED" {
    try expectSealedRefusal(connect, "connect: onion netlayer is closing");
    try expectSealedRefusal(listen, "listen: onion netlayer is closing");
}

test "c-abi onion provider connect and listen on a shut-down netlayer refuse CLOSED" {
    var netlayer: ?*co.GlowcapOnionNetlayer = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, co.glowcap_onion_netlayer_new(&config, &netlayer));
    defer harness.releaseOnionNetlayer(netlayer);
    var provider: cdrv.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, co.glowcap_onion_transport_provider(netlayer, &provider));
    const table: *const cdrv.GlowcapStreamTransport = @ptrCast(@alignCast(provider.entries.?[0].implementation.?));
    co.glowcap_onion_netlayer_shutdown(netlayer);

    const locator: cdrv.GlowcapLocatorView = .{
        .abi_version = cdrv.GLOWCAP_LOCATOR_VIEW_ABI_VERSION,
        .struct_size = @sizeOf(cdrv.GlowcapLocatorView),
        .transport = "onion".ptr,
        .transport_len = "onion".len,
        .designator = harness.service_id.ptr,
        .designator_len = harness.service_id.len,
        .hints = null,
        .hint_count = 0,
        .hint_wire_form = cdrv.GLOWCAP_HINTS_BOOLEAN_FALSE,
    };
    var attempt: ?*anyopaque = null;
    var readiness_fd: i32 = -1;
    var failure = std.mem.zeroes(cdrv.GlowcapProviderFailure);
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, table.start_connect.?(table.ctx, &locator, null, &attempt, &readiness_fd, &failure));
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, failure.result);
    try std.testing.expect(attempt == null);

    var result: cdrv.GlowcapListenResult = undefined;
    failure = std.mem.zeroes(cdrv.GlowcapProviderFailure);
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, table.listen.?(table.ctx, "", 0, null, 0, null, &result, &failure));
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, failure.result);
}
