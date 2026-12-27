const std = @import("std");
const crypto = @import("crypto");
const engine = @import("engine");
const net = @import("net");
const iroh = @import("iroh");
const c = @import("c_abi_shared");
const c_iroh = @import("c_abi_net_transport_iroh");
const stub = @import("iroh_sidecar_stub.zig");

const script = @import("iroh_script_platform.zig");
const ScriptPlatform = script.Platform;
const resetSidecar = script.reset;
const resident = script.resident;

comptime {
    _ = @import("iroh_close_test.zig");
    _ = @import("iroh_result_contract_test.zig");
}

fn listenerFrom(outcome: net.netlayer.ListenStartOutcome) !net.netlayer.Listener {
    return switch (outcome) {
        .failed => error.ListenFailed,
        .admitted => |result| switch (result) {
            .ready => |listener| listener,
            .pending => error.SetupPending,
        },
    };
}

test "dial OOM retires the sidecar conn without publishing channel identity" {
    resetSidecar();
    stub.next_connect = @ptrFromInt(2);
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var transport = resident(threaded.io());
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var peer = engine.Peer.init(failing.allocator());
    defer peer.deinit();
    var read: [1]u8 = undefined;
    var write: [1]u8 = undefined;

    try std.testing.expectError(
        error.OutOfMemory,
        transport.netlayer().dial(
            &peer,
            iroh.locator("0000000000000000000000000000000000000000000000000000000000000000"),
            .{ .read = &read, .write = &write },
            .inherit,
        ),
    );
    try std.testing.expect(peer.verifiedChannelName() == null);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}

test "accept OOM retires the sidecar conn without publishing channel identity" {
    resetSidecar();
    stub.next_accept = @ptrFromInt(3);
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var transport = resident(threaded.io());
    const listener = try listenerFrom(transport.netlayer().listen(
        std.testing.allocator,
        .{ .designator = "" },
    ));
    defer std.debug.assert(listener.close() == null);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var peer = engine.Peer.init(failing.allocator());
    defer peer.deinit();
    var read: [1]u8 = undefined;
    var write: [1]u8 = undefined;
    try std.testing.expectError(
        error.OutOfMemory,
        listener.accept(&peer, .{ .read = &read, .write = &write }),
    );
    try std.testing.expect(peer.verifiedChannelName() == null);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}

test "successful dial publishes identity after stream adoption" {
    resetSidecar();
    stub.next_connect = @ptrFromInt(4);
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var transport = resident(threaded.io());
    var peer = engine.Peer.init(std.testing.allocator);
    defer peer.deinit();
    var read: [1]u8 = undefined;
    var write: [1]u8 = undefined;
    var connection = try transport.netlayer().dial(
        &peer,
        iroh.locator("0000000000000000000000000000000000000000000000000000000000000000"),
        .{ .read = &read, .write = &write },
        .inherit,
    );
    try std.testing.expect(peer.verifiedChannelName().?.ed25519.eql(crypto.PeerKey.fromBytes(stub.remote_key)));
    try std.testing.expectEqual(@as(usize, 0), stub.conn_free_count);
    connection.deinit();
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}

test "direct-address short output is typed and retryable" {
    resetSidecar();
    stub.direct_required = 8;
    var transport = resident(undefined);
    var short: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), (try transport.directAddrs(&short)).too_small);

    var exact: [8]u8 = undefined;
    const value = (try transport.directAddrs(&exact)).written;
    try std.testing.expectEqual(@as(usize, 8), value.len);
    try std.testing.expectEqualSlices(u8, "aaaaaaaa", value);
}

test "iroh C finish leaves a pending dial live after a stale readiness hint" {
    resetSidecar();
    const config: c_iroh.GlowcapIrohConfig = .{
        .reachability = c_iroh.GLOWCAP_IROH_REACH_LOCAL_DISCOVERY,
        .connect_timeout_ms = 0,
        .idle_timeout_ms = 0,
        .worker_threads = 0,
    };
    var raw: ?*c_iroh.GlowcapIrohNetlayer = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_new(null, 0, &config, &raw, null, 0, null));
    defer {
        const release_rc = c_iroh.glowcap_iroh_netlayer_release(raw, null, 0, null);
        std.testing.expectEqual(c.GLOWCAP_OK, release_rc) catch @panic("iroh netlayer release failed");
    }
    var conn: ?*c_iroh.GlowcapIrohConn = null;
    stub.connect_pending = true;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, c_iroh.glowcap_iroh_netlayer_finish_connect(raw, 17, &conn));
    try std.testing.expect(conn == null);
    stub.connect_pending = false;
    stub.next_connect = @ptrFromInt(91);
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_finish_connect(raw, 17, &conn));
    c_iroh.glowcap_iroh_conn_release(conn);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}

test "direct-address C ABI reports required length on short output" {
    resetSidecar();
    stub.direct_required = 8;
    const config: c_iroh.GlowcapIrohConfig = .{
        .reachability = c_iroh.GLOWCAP_IROH_REACH_LOCAL_DISCOVERY,
        .connect_timeout_ms = 0,
        .idle_timeout_ms = 0,
        .worker_threads = 0,
    };
    var raw: ?*c_iroh.GlowcapIrohNetlayer = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_new(null, 0, &config, &raw, null, 0, null));
    defer {
        const release_rc = c_iroh.glowcap_iroh_netlayer_release(raw, null, 0, null);
        std.testing.expectEqual(c.GLOWCAP_OK, release_rc) catch @panic("iroh netlayer release failed");
    }
    const netlayer = raw.?;

    var len: usize = 0;
    try std.testing.expectEqual(c.GLOWCAP_ERR_BUFFER_TOO_SMALL, c_iroh.glowcap_iroh_netlayer_direct_addrs(netlayer, null, 0, &len));
    try std.testing.expectEqual(@as(usize, 8), len);

    var short: [4]u8 = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_BUFFER_TOO_SMALL, c_iroh.glowcap_iroh_netlayer_direct_addrs(netlayer, &short, short.len, &len));
    try std.testing.expectEqual(@as(usize, 8), len);

    var exact: [8]u8 = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_direct_addrs(netlayer, &exact, exact.len, &len));
    try std.testing.expectEqualSlices(u8, "aaaaaaaa", exact[0..len]);
}

test "packaged iroh finish_accept retains a post-claim refusal and serves the next arrival" {
    resetSidecar();
    const abi = @import("c_abi");
    var owner: @import("support_c_abi_counting_alloc").CountingHost = .{};
    defer std.testing.expect(owner.balanced()) catch @panic("iroh allocation imbalance");
    var context: ?*abi.GlowcapContext = null;
    try std.testing.expectEqual(c.GLOWCAP_OK, abi.glowcap_context_new_with_allocator(&owner.spec(), &context));
    defer abi.glowcap_context_release(context);
    var endpoint: ?*c_iroh.GlowcapIrohNetlayer = null;
    const config: c_iroh.GlowcapIrohConfig = .{
        .reachability = c_iroh.GLOWCAP_IROH_REACH_LOCAL_DISCOVERY,
        .connect_timeout_ms = 0,
        .idle_timeout_ms = 0,
        .worker_threads = 0,
    };
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_new_in(context, null, 0, &config, &endpoint, null, 0, null));
    defer std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_release(endpoint, null, 0, null)) catch @panic("iroh release failed");
    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_transport_provider(endpoint, &provider));
    const table: *const c.GlowcapMultiplexedTransport = @ptrCast(@alignCast(provider.entries.?[0].implementation.?));
    var listener: c.GlowcapListenResult = undefined;
    var failure = c.transport_provider.emptyProviderFailure();
    try std.testing.expectEqual(c.GLOWCAP_OK, table.listen.?(table.ctx, 7, "iroh", 4, null, 0, null, 0, null, &listener, &failure));
    defer std.testing.expectEqual(c.GLOWCAP_OK, table.stop_listen.?(listener.listener, &failure)) catch @panic("iroh listener close failed");

    var conn: u64 = 37;
    stub.next_accept = @ptrFromInt(91);
    owner.fail_allocations = true;
    const refused = table.finish_accept.?(listener.listener, &conn, &failure);
    owner.fail_allocations = false;
    try std.testing.expectEqual(c.GLOWCAP_ACCEPT_ARRIVAL_FAILED, refused);
    try std.testing.expectEqual(@as(u64, 37), conn);
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, failure.result);
    try std.testing.expectEqualStrings("OutOfMemory", failure.primary_name.?[0..failure.primary_name_len]);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);

    stub.next_accept = @ptrFromInt(92);
    try std.testing.expectEqual(c.GLOWCAP_OK, table.finish_accept.?(listener.listener, &conn, &failure));
    try std.testing.expectEqual(c.GLOWCAP_OK, table.conn_close.?(table.ctx, conn, &failure));
    try std.testing.expectEqual(@as(usize, 2), stub.conn_free_count);
}

test "the iroh provider's shutdown ends the endpoint only for its last holder" {
    resetSidecar();
    var endpoint: ?*c_iroh.GlowcapIrohNetlayer = null;
    const config: c_iroh.GlowcapIrohConfig = .{
        .reachability = c_iroh.GLOWCAP_IROH_REACH_LOCAL_DISCOVERY,
        .connect_timeout_ms = 0,
        .idle_timeout_ms = 0,
        .worker_threads = 0,
    };
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_new(null, 0, &config, &endpoint, null, 0, null));
    var provider: c.GlowcapTransportProvider = undefined;
    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_transport_provider(endpoint, &provider));
    try std.testing.expectEqual(c.GLOWCAP_OK, provider.retain.?(provider.lease_ctx, null));
    const table: *const c.GlowcapMultiplexedTransport = @ptrCast(@alignCast(provider.entries.?[0].implementation.?));
    var failure = c.transport_provider.emptyProviderFailure();

    // The caller still holds its reference, so this lease closes nothing.
    stub.shutdown_code = -2;
    try std.testing.expectEqual(c.GLOWCAP_OK, table.shutdown.?(table.ctx, &failure));
    try std.testing.expectEqual(@as(usize, 0), stub.shutdown_calls);

    try std.testing.expectEqual(c.GLOWCAP_OK, c_iroh.glowcap_iroh_netlayer_release(endpoint, null, 0, null));
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, table.shutdown.?(table.ctx, &failure));
    stub.shutdown_code = 0;
    try std.testing.expectEqual(c.GLOWCAP_OK, table.shutdown.?(table.ctx, &failure));
    stub.shutdown_code = -1;
    try std.testing.expectEqual(c.GLOWCAP_ERR_IO, table.shutdown.?(table.ctx, &failure));
    try std.testing.expectEqualStrings("SidecarFailed", failure.primary_name.?[0..failure.primary_name_len]);
    try std.testing.expectEqual(@as(usize, 3), stub.shutdown_calls);
    try std.testing.expectEqual(c.GLOWCAP_OK, provider.release.?(provider.lease_ctx, &failure));
}

test "direct-address owned helper refuses oversized sidecar metadata" {
    resetSidecar();
    stub.direct_required = iroh.max_direct_address_bytes + 1;
    var transport = resident(undefined);
    try std.testing.expectError(error.AddressListTooLarge, transport.directAddrsOwned(std.testing.allocator));
}

test "listener metadata refuses a missing endpoint identity" {
    resetSidecar();
    stub.node_id_fails = true;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var transport = resident(threaded.io());
    const listener = try listenerFrom(transport.netlayer().listen(
        std.testing.allocator,
        .{ .designator = "" },
    ));
    defer std.debug.assert(listener.close() == null);

    try std.testing.expectError(error.BindFailed, listener.localLocator(std.testing.allocator));
    const candidate = iroh.locator("0000000000000000000000000000000000000000000000000000000000000000");
    try std.testing.expectError(
        error.BindFailed,
        listener.canonicalizeLocator(std.testing.allocator, candidate),
    );
}

test "bounded accept timeout stays retryable while endpoint close is terminal" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var transport = resident(threaded.io());
    const listener = try listenerFrom(transport.netlayer().listen(
        std.testing.allocator,
        .{ .designator = "" },
    ));
    defer std.debug.assert(listener.close() == null);

    try std.testing.expect(!try listener.waitAcceptable(0));
    transport.close();
    try std.testing.expectError(error.ConnectionLost, listener.waitAcceptable(-1));
}

test "iroh loop preserves the selected Linux TCP backend" {
    resetSidecar();
    var transport = resident(undefined);
    const platform = try net.Backend.init(std.testing.allocator, 1, 1, 64);
    const expected = platform.tcpBackendStatus();
    const backend = try iroh.Backend.initBoundWithPlatform(
        std.testing.allocator,
        &transport,
        platform,
        1,
        64,
    );
    const IrohLoop = net.completion.Loop(iroh.Backend, iroh.DialResolver);
    var loop = try IrohLoop.initWithBackend(
        std.testing.allocator,
        backend,
        unusedMakePeer,
        null,
        .{ .max_conns = 0 },
    );
    defer loop.deinit();

    try std.testing.expectEqualDeep(expected, net.tcpBackendStatus(&loop));
}

fn unusedMakePeer(_: ?*anyopaque, _: std.mem.Allocator) anyerror!engine.Peer {
    return error.Unused;
}

test "accept readiness uses the endpoint reservation before later settlement" {
    resetSidecar();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var transport = resident(undefined);
    const Backend = iroh.CompletionBackend(ScriptPlatform);
    var backend = try Backend.initBoundWithPlatform(
        failing.allocator(),
        &transport,
        .{},
        1,
        64,
    );
    defer backend.deinit();
    _ = try backend.openListener({});

    // First poll reserves the transient completion batch and arms both signal
    // descriptors. No sidecar work is available yet.
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));

    // Reserve the result slot before testing the post-claim fd allocation.
    try backend.ready.reserve(backend.allocator, 1);
    // Refuse every subsequent allocation while an accepted connection moves
    // from the consumed sidecar edge into the preallocated 128-seat stash.
    failing.fail_index = failing.alloc_index;
    stub.next_accept = @ptrFromInt(91);
    stub.emit_sidecar_accept = true;
    script.emit_platform_readiness = true;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(stub.next_accept == null);
    try std.testing.expectEqual(@as(usize, 0), stub.conn_free_count);

    try backend.submitAccept(76, Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expect(completions[0].failure_origin == .retired_arrival);
    try std.testing.expectEqual(error.OutOfMemory, completions[0].failure.?);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);

    // Restore ordinary allocator service. The next accept is claimed once
    // and publishes through the normal pending-accept boundary.
    failing.fail_index = std.math.maxInt(usize);
    stub.next_accept = @ptrFromInt(92);
    try backend.submitAccept(77, Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 0), script.delegated_accepts);
    const settled = try backend.poll(&completions, 0);
    try std.testing.expectEqual(@as(usize, 1), settled);
    try std.testing.expectEqual(@as(u64, 77), completions[0].user_data);
    try std.testing.expect(completions[0].accepted_fd != null);
}

/// One iroh loop connection's adapter row: the sidecar handle beside the
/// hinted try-I/O seats, hints, and terminal cause every multiplexed sidecar
/// backend shares. No embedded list header, so the number holds in every
/// build mode.
const iroh_connection_state_bytes: usize = 64;

test "iroh completion connection state has a measured footprint" {
    const Backend = iroh.CompletionBackend(ScriptPlatform);
    try std.testing.expectEqual(iroh_connection_state_bytes, Backend.connection_state_bytes);
}

test "managed iroh: a refused connection-map allocation closes the claimed handle once" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var refusing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var adapter = try iroh.MultiplexedAdapter.init(refusing.allocator(), &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    stub.next_connect = @ptrFromInt(91);
    try std.testing.expectError(error.OutOfMemory, adapter.finishConnect(1, null));
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
    adapter.closeConnection(91); // stale readiness cannot close another handle
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}

test "managed iroh: dial admission pressure retains its retry classification" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    stub.dial_start_result = @backingInt(iroh.DialCode.busy);
    const outcome = adapter.multiplexed().dialer().?.startDial(1, iroh.locator("node"), .inherit, .application);
    const failure = outcome.failed;
    try std.testing.expectEqual(error.WouldBlock, failure.classification);
    try std.testing.expectEqual(error.WouldBlock, failure.chain.cause);
    try std.testing.expectEqual(@as(usize, 0), stub.conn_free_count);
}

test "managed iroh: failure custody is claim-once and connection close is idempotent" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    stub.next_connect = @ptrFromInt(92);
    const id = try adapter.finishConnect(1, null);
    var bytes: [4]u8 = undefined;
    try std.testing.expectEqual(iroh.loop_would_block, adapter.tryRead(id, &bytes));
    try std.testing.expect(adapter.takeFailure(id) == null);
    stub.io_result = -1;
    try std.testing.expectEqual(@as(isize, -1), adapter.tryWrite(id, "x"));
    try std.testing.expectEqual(@as(isize, -1), adapter.tryRead(id, &bytes));
    try std.testing.expectEqual(error.ConnectionLost, adapter.takeFailure(id).?.cause);
    try std.testing.expect(adapter.takeFailure(id) == null);
    adapter.closeConnection(id);
    adapter.closeConnection(id);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}

test "managed iroh: listener stop seals raw admission and preserves a claimed sibling" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    try std.testing.expect(!stub.admission_enabled);
    try adapter.listen(7, iroh.transport_name, "", .inherit);
    try std.testing.expect(stub.admission_enabled);
    const original = try adapter.borrowListenerLocator();
    var invalid = original;
    invalid.transport = "tcp";
    try std.testing.expectError(error.InvalidAddress, adapter.validateAdvertisement(invalid));
    try std.testing.expectEqualStrings(original.designator, (try adapter.borrowListenerLocator()).designator);
    stub.next_accept = @ptrFromInt(93);
    const sibling = (try adapter.finishAccept()).?;
    stub.next_accept = @ptrFromInt(94);
    try adapter.stopListen();
    try std.testing.expect(!stub.admission_enabled);
    try std.testing.expect(stub.next_accept == null);
    try std.testing.expectEqual(@as(usize, 0), stub.conn_free_count);
    try std.testing.expect(adapter.remoteKey(sibling) != null);
    adapter.closeConnection(sibling);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
    try adapter.listen(8, iroh.transport_name, "", .inherit);
    try std.testing.expect((try adapter.finishAccept()) == null);
    try adapter.stopListen();
}

test "managed iroh: terminal admission failure still releases locator and connection custody" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    try adapter.listen(1, iroh.transport_name, "", .inherit);
    stub.next_connect = @ptrFromInt(95);
    _ = try adapter.finishConnect(1, null);
    stub.admission_fails = true;
    try std.testing.expectEqual(error.SidecarFailed, adapter.deinit().?.cause);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
    try std.testing.expect(!stub.endpoint_closed);
    var id: [iroh.node_id_len]u8 = undefined;
    try std.testing.expect(endpoint.nodeId(&id).len != 0);
}

test "managed iroh: shutdown answers the sidecar's state and its record keeps subject zero" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    const multiplexed = adapter.multiplexed();

    stub.shutdown_code = -2;
    try std.testing.expect(multiplexed.shutdownOutcome().? == .pending);
    stub.emit_shutdown = true;
    var events: [4]net.multiplexed_resident.ReadyEvent = undefined;
    try std.testing.expectEqual(@as(usize, 1), try adapter.drainReady(&events));
    try std.testing.expectEqual(@as(usize, 0), events[0].subject);
    try std.testing.expectEqual(net.multiplexed_resident.ev_shutdown, events[0].events);
    stub.shutdown_code = 0;
    try std.testing.expect(multiplexed.shutdownOutcome().? == .complete);
    stub.shutdown_code = -1;
    try std.testing.expectEqual(error.SidecarFailed, multiplexed.shutdownOutcome().?.failed.chain.cause);
    try std.testing.expectEqual(@as(usize, 3), stub.shutdown_calls);
}

test "managed iroh: cancellation consumes a connection that won the race exactly once" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    stub.next_connect = @ptrFromInt(96);
    adapter.cancelConnect(1);
    adapter.cancelConnect(1);
    try std.testing.expectEqual(@as(usize, 2), stub.cancel_calls);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
    try std.testing.expect(stub.next_connect == null);
    try std.testing.expect(adapter.remoteKey(96) == null);
}

test "managed iroh: one readiness turn drains at most 32 records" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    var events: [128]net.multiplexed_resident.ReadyEvent = undefined;
    stub.ready_records = 96;
    try std.testing.expectEqual(@as(usize, 32), try adapter.drainReady(&events));
    try std.testing.expectEqual(@as(usize, 64), stub.ready_records);
    try std.testing.expectEqual(@as(usize, 100), events[0].subject);
    // The remaining records stay with the endpoint for another runtime turn.
    try std.testing.expectEqual(@as(usize, 32), try adapter.drainReady(&events));
    try std.testing.expectEqual(@as(usize, 32), stub.ready_records);
}

test "iroh completion backend leaves accepts past the stash bound with the sidecar" {
    resetSidecar();
    var transport = resident(undefined);
    const Backend = iroh.CompletionBackend(ScriptPlatform);
    var backend = try Backend.initBoundWithPlatform(std.testing.allocator, &transport, .{}, 1, 64);
    defer backend.deinit();
    _ = try backend.openListener({});
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));

    // One readiness record announces more accepted connections than the
    // stash seats. The one past the bound stays with the sidecar, which
    // counts it against the arrivals it admits.
    stub.accept_burst = Backend.max_accept_stash + 1;
    stub.emit_sidecar_accept = true;
    script.emit_platform_readiness = true;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 1), stub.accept_burst);
    try std.testing.expectEqual(@as(usize, 0), stub.conn_free_count);

    // A claim takes the oldest stashed connection, and the next claim's pass
    // moves the waiting one into the seat that opened.
    try backend.submitAccept(77, Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 77), completions[0].user_data);
    try std.testing.expect(completions[0].accepted_fd != null);
    try backend.submitAccept(78, Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 0), stub.accept_burst);
    try std.testing.expectEqual(@as(usize, 0), stub.conn_free_count);
}

// Projection proof: the scripted platform injects exactly the completion the
// epoll backend produces for a refused buffer growth (negative result,
// `OutOfMemory`, no borrow, no `recv_no_buffer`). The allocator refusal itself
// is proved at the epoll pool in `linux_completion_test.zig`.
test "iroh readiness signal drains when its receive lacked a buffer to grow" {
    resetSidecar();
    var transport = resident(undefined);
    const Backend = iroh.CompletionBackend(ScriptPlatform);
    var backend = try Backend.initBoundWithPlatform(std.testing.allocator, &transport, .{}, 1, 64);
    defer backend.deinit();
    _ = try backend.openListener({});
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));

    stub.accept_burst = 1;
    stub.emit_sidecar_accept = true;
    script.emit_platform_readiness = true;
    script.emit_refused_readiness = true;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expect(!script.emit_refused_readiness);
    try std.testing.expectEqual(@as(usize, 0), stub.accept_burst);

    try backend.submitAccept(78, Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 78), completions[0].user_data);
    try std.testing.expect(completions[0].accepted_fd != null);
}
