//! Relay C readiness for bytes already below the kernel's sight: admission
//! starts behind a consumed data header, and later control frames can leave the
//! following data buffered while their reply owns write progress.

const std = @import("std");
const wait = @import("../../support/wait.zig");
const glowcap = @import("glowcap");
const c = @import("c_abi_shared");
const relay_archive = @import("c_abi_net_transport_relay");
const ws_relay = @import("../../support/ws_relay.zig");
const harness = @import("harness.zig");

const Ending = enum { normal, reactor_failure, refuse_first, stop_before_accept };

fn serveBufferedRegistration(
    io: std.Io,
    server: *std.Io.net.Server,
    ending: Ending,
    replacement_ready: *std.atomic.Value(bool),
    connection_claimed: *std.atomic.Value(bool),
    data_drained: *std.atomic.Value(bool),
    close_answered: *std.atomic.Value(bool),
) !void {
    if (ending == .refuse_first or ending == .stop_before_accept) {
        var refused: ws_relay.Leg = .{ .stream = try server.accept(io), .io = io };
        refused.wire();
        defer refused.close();
        try ws_relay.serveUpgrade(&refused);
        try ws_relay.writeServerFrame(&refused, .binary, "refused");
        var buf: [16]u8 = undefined;
        try std.testing.expectError(error.EndOfStream, ws_relay.readClientFrame(&refused, &buf));
        if (ending == .stop_before_accept) return;
    }
    var admitted: ws_relay.Leg = .{ .stream = try server.accept(io), .io = io };
    admitted.wire();
    defer admitted.close();
    try ws_relay.serveUpgrade(&admitted);
    try ws_relay.writeServerFrame(&admitted, .binary, "message-one");

    try wait.untilFlag(io, wait.default_deadline_ms, connection_claimed);
    _ = try ws_relay.stageServerFrame(&admitted, .ping, "hb");
    _ = try ws_relay.stageServerFrame(&admitted, .binary, "message-two");
    try admitted.writer.interface.flush();
    var response_buf: [16]u8 = undefined;
    const pong = try ws_relay.readClientFrame(&admitted, &response_buf);
    if (pong.opcode != .pong) return error.ExpectedPong;
    if (!std.mem.eql(u8, "hb", pong.payload)) return error.ExpectedPongPayload;

    try wait.untilFlag(io, wait.default_deadline_ms, data_drained);
    try ws_relay.writeServerFrame(&admitted, .close, &.{});
    const close = try ws_relay.readClientFrame(&admitted, &response_buf);
    if (close.opcode != .close) return error.ExpectedAcceptedClose;
    close_answered.store(true, .release);

    // Accept starts the listener's replacement registration immediately. Hold
    // that route until the test has claimed the buffered connection event.
    var replacement: ws_relay.Leg = .{ .stream = try server.accept(io), .io = io };
    replacement.wire();
    defer replacement.close();
    try ws_relay.serveUpgrade(&replacement);
    replacement_ready.store(true, .release);
    const stop = ws_relay.readClientFrame(&replacement, &response_buf) catch |err| switch (err) {
        // Listener cancellation is abortive: no application byte
        // channel was admitted from this registration, so EOF is its normal
        // carrier barrier.
        error.EndOfStream => return,
        else => return err,
    };
    if (stop.opcode != .close) return error.ExpectedRegistrationClose;
    try ws_relay.writeServerFrame(&replacement, .close, &.{});
}

test "relay C accept publishes payload buffered by the registered listener" {
    try exerciseRegistration(.normal);
}

test "relay C listener stop settles after the reactor has exited" {
    try exerciseRegistration(.reactor_failure);
}

test "relay C failure lookup preserves immediate close of an untouched arrival" {
    try exerciseRegistration(.refuse_first);
}

test "relay C listener stop replaces an undrained accept with one listen record" {
    try exerciseRegistration(.stop_before_accept);
}

fn exerciseRegistration(ending: Ending) !void {
    if (!(@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()))
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var replacement_ready = std.atomic.Value(bool).init(false);
    var connection_claimed = std.atomic.Value(bool).init(false);
    var data_drained = std.atomic.Value(bool).init(false);
    var close_answered = std.atomic.Value(bool).init(false);
    var relay = try io.concurrent(serveBufferedRegistration, .{
        io,
        &server,
        ending,
        &replacement_ready,
        &connection_claimed,
        &data_drained,
        &close_answered,
    });
    var relay_joined = false;
    errdefer if (!relay_joined) wait.joinedUnwinding("relay", relay.cancel(io));

    const port = server.socket.address.getPort();
    var relay_store: [64]u8 = undefined;
    var register_store: [64]u8 = undefined;
    const relay_url = try std.mem.print(&relay_store, "ws://localhost:{d}/relay", .{port});
    const register_url = try std.mem.print(&register_store, "ws://localhost:{d}/register", .{port});
    var config = harness.copiedTrustConfig(relay_url);
    config.register_url = register_url.ptr;
    config.register_url_len = register_url.len;
    var runtime: ?*relay_archive.GlowcapRelayRuntime = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_runtime_new(&config, &runtime));
    defer {
        var diagnostic: [512]u8 = undefined;
        var diagnostic_len: usize = 0;
        const result = relay_archive.glowcap_relay_runtime_release(
            runtime,
            &diagnostic,
            diagnostic.len,
            &diagnostic_len,
        );
        const expected = c.ReleaseResult.consumed(if (ending == .reactor_failure) c.GLOWCAP_ERR_IO else c.GLOWCAP_OK);
        if (result != expected.raw())
            std.debug.print("relay runtime release: {s}\n", .{diagnostic[0..diagnostic_len]});
        std.testing.expectEqual(expected.raw(), result) catch unreachable;
    }

    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, relay_archive.glowcap_relay_transport_provider(runtime, &provider));
    const table = harness.keyedTable(provider);
    const identity = glowcap.crypto.SecretKey.fromSeed(@as([32]u8, @splat(0x71)));
    const designator = identity.publicKey().toDesignator();
    const transport = "clear-keyed-relay";
    const route_id: u64 = 91;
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
    try std.testing.expectEqual(
        c.GLOWCAP_OK,
        table.finish_listen.?(table.ctx, route_id, &listener, &failure),
    );
    if (ending == .stop_before_accept) {
        // Only this listener can wake the descriptor. Leave ACCEPT pending
        // until stop seals the route, then check the first record in full.
        try harness.waitForWake(io, table, wait.deadlineAfter(io, 2000));
        try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, table.stop_listen.?(listener, &failure));
        const either = c.GLOWCAP_MULTIPLEXED_EV_ACCEPT | c.GLOWCAP_MULTIPLEXED_EV_LISTEN;
        const events = try harness.waitForEvent(io, table, route_id, either);
        try std.testing.expectEqual(c.GLOWCAP_MULTIPLEXED_EV_LISTEN, events);
        try std.testing.expectEqual(c.GLOWCAP_OK, table.stop_listen.?(listener, &failure));
        relay_joined = true;
        try relay.await(io);
        return;
    }
    _ = try harness.waitForEvent(io, table, route_id, c.GLOWCAP_MULTIPLEXED_EV_ACCEPT);
    // One arrival is one record: nothing repeats while it waits to be taken.
    try harness.expectQuiet(io, table, 10);

    if (ending == .refuse_first) {
        var refused: u64 = 0;
        try std.testing.expectEqual(c.GLOWCAP_OK, table.finish_accept.?(listener, &refused, &failure));
        table.conn_take_failure.?(table.ctx, refused, &failure);
        try std.testing.expectEqual(c.GLOWCAP_OK, failure.result);
        try std.testing.expectEqual(c.GLOWCAP_OK, table.conn_close.?(table.ctx, refused, &failure));
        _ = try harness.waitForEvent(io, table, route_id, c.GLOWCAP_MULTIPLEXED_EV_ACCEPT);
    }
    var conn: u64 = 0;
    try std.testing.expectEqual(c.GLOWCAP_OK, table.finish_accept.?(listener, &conn, &failure));
    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_READABLE);
    // The same holds for input that waits to be read.
    try harness.expectQuiet(io, table, 10);
    var payload: [11]u8 = undefined;
    try std.testing.expectEqual(
        @as(isize, payload.len),
        table.try_read.?(table.ctx, conn, &payload, payload.len),
    );
    try std.testing.expectEqualStrings("message-one", &payload);
    connection_claimed.store(true, .release);

    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_READABLE);
    try std.testing.expectEqual(
        c.GLOWCAP_TRANSPORT_WOULD_BLOCK,
        table.try_read.?(table.ctx, conn, &payload, payload.len),
    );

    // The ping response wakes the control reactor. Its flush republishes both
    // write capacity and the binary frame already buffered behind the ping;
    // no further carrier byte is sent to manufacture a POLLIN edge.
    const resumed = try harness.waitForEvent(
        io,
        table,
        conn,
        c.GLOWCAP_MULTIPLEXED_EV_WRITABLE,
    );
    try std.testing.expect(resumed & c.GLOWCAP_MULTIPLEXED_EV_READABLE != 0);
    try std.testing.expect(resumed & c.GLOWCAP_MULTIPLEXED_EV_WRITABLE != 0);
    try std.testing.expectEqual(
        @as(isize, payload.len),
        table.try_read.?(table.ctx, conn, &payload, payload.len),
    );
    try std.testing.expectEqualStrings("message-two", &payload);
    data_drained.store(true, .release);

    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_READABLE);
    try std.testing.expectEqual(@as(isize, 0), table.try_read.?(table.ctx, conn, &payload, payload.len));
    try wait.untilFlag(io, wait.default_deadline_ms, &close_answered);
    try wait.untilFlag(io, wait.default_deadline_ms, &replacement_ready);
    if (ending == .reactor_failure) {
        relay_archive.white_box.failReactor(runtime, error.WakeDrainFailed);
        _ = try harness.waitForEvent(io, table, route_id, c.GLOWCAP_MULTIPLEXED_EV_ACCEPT);
        try std.testing.expectEqual(c.GLOWCAP_ERR_IO, table.stop_listen.?(listener, &failure));
        try std.testing.expectEqualStrings("WakeDrainFailed", failure.primary_name.?[0..failure.primary_name_len]);
        relay_joined = true;
        try relay.await(io);
        return;
    }
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, table.stop_listen.?(listener, &failure));
    _ = try harness.waitForEvent(io, table, route_id, c.GLOWCAP_MULTIPLEXED_EV_LISTEN);
    try std.testing.expectEqual(c.GLOWCAP_OK, table.stop_listen.?(listener, &failure));

    relay_joined = true;
    relay.await(io) catch |err| {
        std.debug.print("relay test server: {s}\n", .{@errorName(err)});
        return err;
    };

    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, table.conn_close.?(table.ctx, conn, &failure));
    _ = try harness.waitForEvent(io, table, conn, c.GLOWCAP_MULTIPLEXED_EV_CLOSED);
    const close_result = table.conn_close.?(table.ctx, conn, &failure);
    if (close_result != c.GLOWCAP_OK) std.debug.print(
        "connection close: {d} {s}\n",
        .{ close_result, failure.primary_name.?[0..failure.primary_name_len] },
    );
    try std.testing.expectEqual(c.GLOWCAP_OK, close_result);
}
