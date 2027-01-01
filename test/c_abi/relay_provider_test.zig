//! Direct relay-provider ownership scenarios. These meet the multiplexed C
//! table below the driver so event publication, claim, and release cannot be
//! made accidentally correct by a higher adapter.

const std = @import("std");
const wait = @import("../support/wait.zig");
const glowcap = @import("glowcap");
const c = @import("c_abi_shared");
const relay_archive = @import("c_abi_net_transport_relay");
const ws_relay = @import("../support/ws_relay.zig");
const tls_server_pem = @embedFile("../net/fixtures/tls_server.pem");
const harness = @import("relay_provider/harness.zig");
const copiedTrustConfig = harness.copiedTrustConfig;
const keyedTable = harness.keyedTable;

fn serveTailThenClose(
    io: std.Io,
    server: *std.Io.net.Server,
    upgraded: *std.atomic.Value(bool),
    send_tail: *std.atomic.Value(bool),
) !void {
    var leg: ws_relay.Leg = .{ .stream = try server.accept(io), .io = io };
    leg.wire();
    defer leg.close();
    try ws_relay.serveUpgrade(&leg);
    upgraded.store(true, .release);
    try wait.untilFlag(io, wait.default_deadline_ms, send_tail);
    try ws_relay.writeServerFrame(&leg, .binary, "tail");
}

fn serveUpgradesUntilClose(io: std.Io, server: *std.Io.net.Server, count: usize) !void {
    var index: usize = 0;
    while (index < count) : (index += 1) {
        var leg: ws_relay.Leg = .{ .stream = try server.accept(io), .io = io };
        leg.wire();
        defer leg.close();
        try ws_relay.serveUpgrade(&leg);
        var payload: [64]u8 = undefined;
        // tolerant: the client closing its leg, by close frame, end of stream, or reset, ends this drain, and the client side holds the assertions.
        while (true) _ = ws_relay.readClientFrame(&leg, &payload) catch break;
    }
}

test "relay C configuration validates its version and trust before construction" {
    const url = "ws://127.0.0.1:1/relay";
    var runtime: ?*relay_archive.GlowcapRelayRuntime = @ptrFromInt(@alignOf(usize));

    var config = copiedTrustConfig(url);
    config.abi_version += 1;
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        relay_archive.glowcap_relay_runtime_new(&config, &runtime),
    );
    try std.testing.expectEqual(null, runtime);

    config = copiedTrustConfig(url);
    config.struct_size -= 1;
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        relay_archive.glowcap_relay_runtime_new(&config, &runtime),
    );
    try std.testing.expectEqual(null, runtime);

    config = copiedTrustConfig(url);
    config.trust = relay_archive.GLOWCAP_RELAY_TRUST_SYSTEM;
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        relay_archive.glowcap_relay_runtime_new(&config, &runtime),
    );
    try std.testing.expectEqual(null, runtime);

    config = copiedTrustConfig(url);
    config.trust_pem = null;
    config.trust_pem_len = 0;
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        relay_archive.glowcap_relay_runtime_new(&config, &runtime),
    );
    try std.testing.expectEqual(null, runtime);
}

test "relay C runtime copies PEM trust before construction returns" {
    const allocator = std.testing.allocator;
    const pem = try allocator.dupe(u8, @embedFile("../net/fixtures/tls_root.pem"));
    defer allocator.free(pem);
    const url = "ws://127.0.0.1:1/relay";
    var config = copiedTrustConfig(url);
    config.trust_pem = pem.ptr;
    config.trust_pem_len = pem.len;
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_new(&config, &runtime),
    );
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null),
    ) catch unreachable;

    // The borrowed PEM is dead once construction returns. A runtime built
    // from the intact fixture still compares equal on parsed trust, so the
    // first runtime consumed its copy rather than the caller's buffer.
    @memset(pem, 0);
    const intact_config = copiedTrustConfig(url);
    var intact_runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_new(&intact_config, &intact_runtime),
    );
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(intact_runtime, null, 0, null),
    ) catch unreachable;

    var provider: c.GlowcapTransportProvider = undefined;
    var intact_provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_transport_provider(runtime, &provider),
    );
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_transport_provider(intact_runtime, &intact_provider),
    );
    try std.testing.expectEqual(
        @as(u8, 1),
        provider.same_configuration.?(provider.lease_ctx, intact_provider.lease_ctx),
    );
}

test "relay provider equivalence includes the immutable trust snapshot" {
    const url = "ws://127.0.0.1:1/relay";
    var first_config = copiedTrustConfig(url);
    var same_config = copiedTrustConfig(url);
    var other_config = copiedTrustConfig(url);
    other_config.trust_pem = tls_server_pem.ptr;
    other_config.trust_pem_len = tls_server_pem.len;

    var first_runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    var same_runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    var other_runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_new(&first_config, &first_runtime),
    );
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(first_runtime, null, 0, null),
    ) catch unreachable;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_new(&same_config, &same_runtime),
    );
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(same_runtime, null, 0, null),
    ) catch unreachable;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_new(&other_config, &other_runtime),
    );
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(other_runtime, null, 0, null),
    ) catch unreachable;

    var first_provider: c.GlowcapTransportProvider = undefined;
    var same_provider: c.GlowcapTransportProvider = undefined;
    var other_provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_transport_provider(first_runtime, &first_provider),
    );
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_transport_provider(same_runtime, &same_provider),
    );
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_transport_provider(other_runtime, &other_provider),
    );
    try std.testing.expectEqual(
        @as(u8, 1),
        first_provider.same_configuration.?(
            first_provider.lease_ctx,
            same_provider.lease_ctx,
        ),
    );
    try std.testing.expectEqual(
        @as(u8, 0),
        first_provider.same_configuration.?(
            first_provider.lease_ctx,
            other_provider.lease_ctx,
        ),
    );
}

test "relay C provider preserves the final tail until explicit connection release" {
    if (!(@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()))
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const listen_address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var upgraded = std.atomic.Value(bool).init(false);
    var send_tail = std.atomic.Value(bool).init(false);
    defer send_tail.store(true, .release);
    var server_future = try io.concurrent(serveTailThenClose, .{ io, &server, &upgraded, &send_tail });
    var server_joined = false;
    errdefer if (!server_joined) wait.joinedUnwinding("server", server_future.cancel(io));

    var url_store: [64]u8 = undefined;
    const url = try std.mem.print(
        &url_store,
        "ws://localhost:{d}/relay",
        .{server.socket.address.getPort()},
    );
    const config = copiedTrustConfig(url);
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_new(&config, &runtime),
    );
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null),
    ) catch unreachable;

    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_transport_provider(runtime, &provider),
    );
    const table = keyedTable(provider);
    const request_id: u64 = 77;
    try harness.startKeyedDial(table, request_id);
    try harness.waitForConnect(io, table, request_id);

    var conn: u64 = 0;
    var failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        table.finish_connect.?(table.ctx, request_id, &conn, &failure),
    );

    try wait.untilFlag(io, wait.default_deadline_ms, &upgraded);
    var tail: [4]u8 = undefined;
    try std.testing.expectEqual(
        c.GLOWCAP_TRANSPORT_WOULD_BLOCK,
        table.try_read.?(table.ctx, conn, &tail, tail.len),
    );
    table.conn_take_failure.?(table.ctx, conn, &failure);
    try std.testing.expectEqual(@as(i32, 0), failure.result);
    send_tail.store(true, .release);

    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_READABLE);

    try std.testing.expectEqual(@as(isize, tail.len), table.try_read.?(table.ctx, conn, &tail, tail.len));
    try std.testing.expectEqualStrings("tail", &tail);
    try std.testing.expectEqual(@as(isize, 0), table.try_read.?(table.ctx, conn, &tail, tail.len));

    // EOF is observation, not ownership release: the connection remains a
    // valid byte source until the caller settles its conn_close obligation.
    try std.testing.expectEqual(@as(isize, 0), table.try_read.?(table.ctx, conn, &tail, tail.len));

    failure = c.transport_provider.emptyProviderFailure();
    table.conn_take_failure.?(table.ctx, conn, &failure);
    try std.testing.expectEqual(@as(i32, 0), failure.result);

    // Close is nonblocking: the first call transfers retirement to the
    // provider, EV_CLOSED proves the joined barrier, and the second call
    // claims and removes that exact tombstone. Neither result may reappear at
    // final provider release.
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_WOULD_BLOCK,
        table.conn_close.?(table.ctx, conn, &failure),
    );
    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_CLOSED);
    failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        table.conn_close.?(table.ctx, conn, &failure),
    );
    try std.testing.expectEqual(@as(i32, 0), failure.result);
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        table.conn_close.?(table.ctx, conn, &failure),
    );
    server_joined = true;
    try server_future.await(io);
}

test "relay C provider settles a close and refuses a dial after its reactor has failed" {
    try closeAfterReactorFault(false);
    try closeAfterReactorFault(true);
}

fn closeAfterReactorFault(wait_for_fanout: bool) !void {
    if (!(@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()))
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const listen_address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var server_future = try io.concurrent(serveUpgradesUntilClose, .{ io, &server, 1 });
    var server_joined = false;
    errdefer if (!server_joined) wait.joinedUnwinding("server", server_future.cancel(io));

    var url_store: [64]u8 = undefined;
    const url = try std.mem.print(&url_store, "ws://localhost:{d}/relay", .{server.socket.address.getPort()});
    const config = copiedTrustConfig(url);
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_runtime_new(&config, &runtime));
    var released = false;
    defer if (!released) {
        _ = relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null);
    };

    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_transport_provider(runtime, &provider));
    const table = keyedTable(provider);
    try harness.startKeyedDial(table, 91);
    try harness.waitForConnect(io, table, 91);
    var conn: u64 = 0;
    var failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(c.GLOWCAP_OK, table.finish_connect.?(table.ctx, 91, &conn, &failure));

    // The terminal cause belongs to this close whether it beats the
    // reactor to the connection or waits for the final CLOSED record.
    if (wait_for_fanout)
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, table.conn_close.?(table.ctx, conn, &failure));
    relay_archive.white_box.failReactor(runtime, error.WakeDrainFailed);
    if (wait_for_fanout)
        _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_CLOSED);
    failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(c.GLOWCAP_ERR_IO, table.conn_close.?(table.ctx, conn, &failure));
    try std.testing.expectEqualStrings("WakeDrainFailed", failure.primary_name.?[0..failure.primary_name_len]);
    try std.testing.expectEqual(0, failure.secondary_count);
    try std.testing.expectEqual(c.GLOWCAP_OK, table.conn_close.?(table.ctx, conn, &failure));

    // Nothing would poll a new connection, so the dial is refused at start.
    try std.testing.expectEqual(c.GLOWCAP_ERR_IO, harness.keyedDialCode(table, 92));

    released = true;
    const result = c.ReleaseResult.fromRaw(relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null));
    try std.testing.expectEqual(.consumed, result.ownership);
    server_joined = true;
    try server_future.await(io);
}

test "relay C provider holds a connection's events until finish_connect hands over its id" {
    if (!(@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()))
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var upgraded = std.atomic.Value(bool).init(false);
    var send_tail = std.atomic.Value(bool).init(true);
    var server_future = try io.concurrent(serveTailThenClose, .{ io, &server, &upgraded, &send_tail });
    var server_joined = false;
    errdefer if (!server_joined) wait.joinedUnwinding("server", server_future.cancel(io));

    var url_store: [64]u8 = undefined;
    const url = try std.mem.print(
        &url_store,
        "ws://localhost:{d}/relay",
        .{server.socket.address.getPort()},
    );
    const config = copiedTrustConfig(url);
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_runtime_new(&config, &runtime));
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null),
    ) catch unreachable;

    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_transport_provider(runtime, &provider));
    const table = keyedTable(provider);
    const request_id: u64 = 79;
    try harness.startKeyedDial(table, request_id);
    try harness.waitForConnect(io, table, request_id);

    // The relay writes its tail and hangs up while the dial is still
    // unclaimed. The caller holds no connection id yet, so nothing may
    // publish under one.
    server_joined = true;
    try server_future.await(io);
    try harness.expectQuiet(io, table, 40);

    // The first id on a fresh runtime is predictable. Guessing it must
    // neither consume the tail nor take ownership of the pending dial.
    var tail: [4]u8 = undefined;
    const first_id = 1;
    try std.testing.expectEqual(@as(isize, -1), table.try_read.?(table.ctx, first_id, &tail, tail.len));
    var conn: u64 = 0;
    var failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(c.GLOWCAP_OK, table.finish_connect.?(table.ctx, request_id, &conn, &failure));
    try std.testing.expectEqual(@as(u64, first_id), conn);
    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_READABLE);
    try std.testing.expectEqual(@as(isize, tail.len), table.try_read.?(table.ctx, conn, &tail, tail.len));
    try std.testing.expectEqualStrings("tail", &tail);

    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, table.conn_close.?(table.ctx, conn, &failure));
    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_CLOSED);
    failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(c.GLOWCAP_OK, table.conn_close.?(table.ctx, conn, &failure));
    try std.testing.expectEqual(@as(i32, 0), failure.result);
}

fn serveReadableUntilClose(io: std.Io, server: *std.Io.net.Server, count: usize) !void {
    for (0..count) |_| {
        var leg: ws_relay.Leg = .{ .stream = try server.accept(io), .io = io };
        leg.wire();
        defer leg.close();
        try ws_relay.serveUpgrade(&leg);
        // Unread bytes keep the connection readable, so the reactor is
        // inside it whenever the cancel below frees it.
        try ws_relay.writeServerFrame(&leg, .binary, "unread");
        var payload: [64]u8 = undefined;
        // tolerant: the client closing its leg, by close frame, end of stream, or reset, ends this drain, and the client side holds the assertions.
        while (true) _ = ws_relay.readClientFrame(&leg, &payload) catch break;
    }
}

test "relay C dial cancellation frees a readable connection the reactor is polling" {
    if (!(@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()))
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const dials = 32;
    var server_future = try io.concurrent(serveReadableUntilClose, .{ io, &server, dials });
    var server_joined = false;
    errdefer if (!server_joined) wait.joinedUnwinding("server", server_future.cancel(io));

    var url_store: [64]u8 = undefined;
    const url = try std.mem.print(
        &url_store,
        "ws://localhost:{d}/relay",
        .{server.socket.address.getPort()},
    );
    const config = copiedTrustConfig(url);
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_runtime_new(&config, &runtime));
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null),
    ) catch unreachable;

    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_transport_provider(runtime, &provider));
    const table = keyedTable(provider);
    for (1..dials + 1) |request_id| {
        try harness.startKeyedDial(table, request_id);
        try harness.waitForConnect(io, table, request_id);
        // Let the unread frame arrive, so the reactor has the connection in
        // its poll set when the cancel frees it.
        try std.Io.sleep(io, .fromMilliseconds(2), .real);
        var failure = c.transport_provider.emptyProviderFailure();
        try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_connect.?(table.ctx, request_id, &failure));
        try harness.waitForConnect(io, table, request_id);
        try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_connect.?(table.ctx, request_id, &failure));
        try std.testing.expectEqual(@as(i32, 0), failure.result);
    }
    server_joined = true;
    try server_future.await(io);
}

const PauseRetirement = struct {
    io: std.Io,
    paused: std.atomic.Value(bool) = .init(false),
    resume_worker: std.Io.Event = .unset,

    fn run(raw: *anyopaque) void {
        const self: *PauseRetirement = @ptrCast(@alignCast(raw));
        self.paused.store(true, .release);
        self.resume_worker.waitUncancelable(self.io);
    }
};

test "relay C dial cancellation retires unclaimed connections before and after draining CONNECT" {
    if (!(@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()))
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var server_future = try io.concurrent(serveUpgradesUntilClose, .{ io, &server, 2 });
    var server_joined = false;
    errdefer if (!server_joined) wait.joinedUnwinding("server", server_future.cancel(io));

    var url_store: [64]u8 = undefined;
    const url = try std.mem.print(
        &url_store,
        "ws://localhost:{d}/relay",
        .{server.socket.address.getPort()},
    );
    const config = copiedTrustConfig(url);
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_runtime_new(&config, &runtime));
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null),
    ) catch unreachable;

    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_transport_provider(runtime, &provider));
    const table = keyedTable(provider);
    const request_id: u64 = 78;
    var pause: PauseRetirement = .{ .io = io };
    defer pause.resume_worker.set(io);
    relay_archive.white_box.onNextDialDrain(runtime, .{ .ctx = &pause, .run = PauseRetirement.run });
    try harness.startKeyedDial(table, request_id);
    var failure = c.transport_provider.emptyProviderFailure();

    try harness.waitForConnect(io, table, request_id);

    // The first call transfers cancellation without joining the driver. The
    // second EV_CONNECT is the operation's joined teardown recipient.
    try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_connect.?(table.ctx, request_id, &failure));
    try harness.waitForConnect(io, table, request_id);
    failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_connect.?(table.ctx, request_id, &failure));
    try std.testing.expectEqual(@as(i32, 0), failure.result);
    try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_connect.?(table.ctx, request_id, &failure));

    // Leave the next dial's success undrained. With retirement paused,
    // a CONNECT here could only be the result cancellation withdrew.
    try wait.untilFlag(io, wait.default_deadline_ms, &pause.paused);
    try harness.startKeyedDial(table, request_id);
    try harness.waitForWake(io, table, wait.deadlineAfter(io, 2000));
    try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_connect.?(table.ctx, request_id, &failure));
    try harness.expectQuiet(io, table, 1);
    pause.resume_worker.set(io);
    try harness.waitForConnect(io, table, request_id);
    try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_connect.?(table.ctx, request_id, &failure));
    try std.testing.expectEqual(@as(i32, 0), failure.result);
    server_joined = true;
    try server_future.await(io);
}

test "relay C listener cancellation and stop each settle through the route id" {
    if (!(@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()))
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var server_future = try io.concurrent(serveUpgradesUntilClose, .{ io, &server, 2 });
    var server_joined = false;
    errdefer if (!server_joined) wait.joinedUnwinding("server", server_future.cancel(io));

    var relay_store: [64]u8 = undefined;
    var register_store: [64]u8 = undefined;
    const port = server.socket.address.getPort();
    const relay_url = try std.mem.print(&relay_store, "ws://localhost:{d}/relay", .{port});
    const register_url = try std.mem.print(&register_store, "ws://localhost:{d}/register", .{port});
    var config = copiedTrustConfig(relay_url);
    config.register_url = register_url.ptr;
    config.register_url_len = register_url.len;
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_runtime_new(&config, &runtime));
    defer std.testing.expectEqual(
        c.GLOWCAP_OK,
        relay_archive.glowcap_relay_runtime_release(runtime, null, 0, null),
    ) catch unreachable;

    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_transport_provider(runtime, &provider));
    const table = keyedTable(provider);
    const identity = glowcap.crypto.SecretKey.fromSeed(
        @as([glowcap.crypto.seed_bytes]u8, @splat(0x65)),
    );
    const designator = identity.publicKey().toDesignator();
    const transport = "clear-keyed-relay";

    const routes = [_]u64{ 81, 82 };
    for (routes, 0..) |route_id, index| {
        var result = std.mem.zeroes(c.GlowcapListenResult);
        var failure = c.transport_provider.emptyProviderFailure();
        try std.testing.expectEqual(c.GLOWCAP_OK, table.listen.?(
            table.ctx,
            route_id,
            transport.ptr,
            transport.len,
            &designator,
            designator.len,
            &designator,
            designator.len,
            null,
            &result,
            &failure,
        ));
        try std.testing.expectEqual(c.GLOWCAP_LISTEN_PENDING, result.state);

        _ = try harness.waitForEvent(io, table, route_id, c.GLOWCAP_MULTIPLEXED_EV_LISTEN);

        var listener: ?*anyopaque = null;
        if (index == 0) {
            try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_listen.?(table.ctx, route_id, &failure));
        } else {
            try std.testing.expectEqual(
                c.GLOWCAP_OK,
                table.finish_listen.?(table.ctx, route_id, &listener, &failure),
            );
            try std.testing.expect(listener != null);
            try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, table.stop_listen.?(listener, &failure));
        }

        _ = try harness.waitForEvent(io, table, route_id, c.GLOWCAP_MULTIPLEXED_EV_LISTEN);
        failure = c.transport_provider.emptyProviderFailure();
        if (index == 0)
            try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_listen.?(table.ctx, route_id, &failure))
        else
            try std.testing.expectEqual(c.GLOWCAP_OK, table.stop_listen.?(listener, &failure));
        try std.testing.expectEqual(@as(i32, 0), failure.result);
        if (index == 0)
            try std.testing.expectEqual(c.GLOWCAP_OK, table.cancel_listen.?(table.ctx, route_id, &failure));
    }
    server_joined = true;
    try server_future.await(io);
}
