//! A TCP netlayer shut down while the driver still holds a dial attempt. The
//! shutdown cancels and joins the attempt's task, but the attempt stays alive
//! until its holder releases it through `finish_connect` or `cancel_connect`,
//! so the driver never touches a freed attempt.

const std = @import("std");

const c = @import("c_abi_shared");
const tcp = @import("c_abi_net_transport_tcp");
const wait = @import("../support/wait.zig");

const closed_port = "127.0.0.1:1";

const Held = struct {
    netlayer: ?*tcp.GlowcapTcpNetlayer,
    table: *const c.GlowcapStreamTransport,
    attempt: ?*anyopaque,

    /// Start a connect to a closed port, wait for its task to publish, then
    /// shut the netlayer down and wait for the worker to sweep it.
    fn shutDownWhileHeld(netlayer: ?*tcp.GlowcapTcpNetlayer) !Held {
        var provider: c.GlowcapTransportProvider = undefined;
        try std.testing.expectEqual(c.GLOWCAP_OK, tcp.glowcap_tcp_transport_provider(netlayer, &provider));
        const table: *const c.GlowcapStreamTransport = @ptrCast(@alignCast(provider.entries.?[0].implementation.?));
        const locator: c.GlowcapLocatorView = .{
            .abi_version = c.GLOWCAP_LOCATOR_VIEW_ABI_VERSION,
            .struct_size = @sizeOf(c.GlowcapLocatorView),
            .transport = "tcp".ptr,
            .transport_len = "tcp".len,
            .designator = closed_port.ptr,
            .designator_len = closed_port.len,
            .hints = null,
            .hint_count = 0,
            .hint_wire_form = c.locator.GLOWCAP_HINTS_MAP,
        };
        var attempt: ?*anyopaque = null;
        var completion_fd: i32 = -1;
        try std.testing.expectEqual(c.GLOWCAP_OK, table.start_connect.?(table.ctx, &locator, null, &attempt, &completion_fd, null));
        // A failing check releases the attempt, so the netlayer's join holds.
        errdefer _ = table.cancel_connect.?(attempt, null);
        var completion_poll = [_]std.posix.pollfd{.{ .fd = completion_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&completion_poll, 5_000));

        const passes = tcp.white_box.passes(netlayer);
        tcp.glowcap_tcp_netlayer_shutdown(netlayer);
        try wait.until(std.testing.io, wait.default_deadline_ms, Sweep{ .netlayer = netlayer, .before = passes }, Sweep.done);
        try std.testing.expectEqual(@as(usize, 0), tcp.white_box.retired(netlayer));
        return .{ .netlayer = netlayer, .table = table, .attempt = attempt };
    }

    fn expectRetiredOnce(self: Held) !void {
        try wait.until(std.testing.io, wait.default_deadline_ms, self.netlayer, retiredOnce);
        try std.testing.expectEqual(@as(usize, 1), tcp.white_box.retired(self.netlayer));
    }
};

const Sweep = struct {
    netlayer: ?*tcp.GlowcapTcpNetlayer,
    before: usize,

    fn done(self: Sweep) bool {
        return tcp.white_box.passes(self.netlayer) > self.before;
    }
};

fn retiredOnce(netlayer: ?*tcp.GlowcapTcpNetlayer) bool {
    return tcp.white_box.retired(netlayer) != 0;
}

fn newNetlayer() !?*tcp.GlowcapTcpNetlayer {
    const config: tcp.GlowcapTcpConfig = .{ .stream = .{ .keepalive_idle_sec = 0, .keepalive_interval_sec = 0, .keepalive_count = 0 }, .profiles = tcp.GLOWCAP_TCP_PROFILES_ALL };
    var netlayer: ?*tcp.GlowcapTcpNetlayer = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, tcp.glowcap_tcp_netlayer_new(&config, &netlayer));
    return netlayer;
}

test "a shut-down TCP netlayer keeps a held dial attempt until the driver cancels it" {
    const netlayer = try newNetlayer();
    defer tcp.glowcap_tcp_netlayer_release(netlayer);
    const held = try Held.shutDownWhileHeld(netlayer);
    try std.testing.expectEqual(c.GLOWCAP_OK, held.table.cancel_connect.?(held.attempt, null));
    try held.expectRetiredOnce();
}

test "a shut-down TCP netlayer keeps a held dial attempt until the driver finishes it" {
    const netlayer = try newNetlayer();
    defer tcp.glowcap_tcp_netlayer_release(netlayer);
    const held = try Held.shutDownWhileHeld(netlayer);
    var conn: ?*anyopaque = null;
    var conn_fd: i32 = -1;
    var failure = c.transport_provider.emptyProviderFailure();
    const result = held.table.finish_connect.?(held.attempt, &conn, &conn_fd, &failure);
    try std.testing.expect(result != c.GLOWCAP_OK);
    try std.testing.expectEqual(result, failure.result);
    try held.expectRetiredOnce();
}
