//! Completion-WSS evidence over the neutral TLS transform.
//!
//! The fake engine is byte-transparent so these tests reuse the WebSocket
//! fixture while pinning TLS progression, exact failure ownership, sparse
//! storage, and deterministic runtime retirement.

const std = @import("std");
const builtin = @import("builtin");
const glowcap = @import("glowcap");
const admission = @import("../support/keyed_relay_admission.zig");
const fake_tls = @import("../support/fake_tls_runtime.zig");

const net = glowcap.net;
const AdmissionBackend = admission.AdmissionBackend;
const secureBackend = admission.secureBackend;
const relayTarget = admission.secureRelayTarget;
const startSecureRelay = admission.startSecureRelay;
const completeSecureUpgrade = admission.completeSecureUpgrade;

/// Transform, two fixed 18 KiB TLS record windows, its held-plaintext and
/// drive marks, and the retained exact failure/borrow state. Hash-map buckets and WebSocket buffers are separate.
const secure_connection_state_bytes: usize = 37_224;

test "completion WSS keeps clear state lean and pins secure state" {
    if (!builtin.optimize.runtimeSafety()) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 288), AdmissionBackend.connection_state_bytes);
    try std.testing.expectEqual(
        secure_connection_state_bytes,
        AdmissionBackend.secure_connection_state_bytes,
    );
}

test "completion WSS drives TLS below the existing WebSocket machine" {
    var fake = fake_tls.FakeRuntime{ .shutdown_ciphertext = "close-notify" };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    const conn = backend.conns.get(1).?;
    try std.testing.expectEqual(.reading_upgrade, conn.state);
    try std.testing.expectEqual(@as(usize, 1), fake.opens);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    try std.testing.expectEqual(.open, conn.state);

    const sends_before_close = backend.platform.send_submits;
    try backend.submitClose(72, fd);
    var close_seen = false;
    for (0..8) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 72) {
                try std.testing.expectEqual(@as(i32, 0), completion.result);
                close_seen = true;
            }
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
        if (close_seen) break;
    }
    try std.testing.expect(close_seen);
    // One encrypted WebSocket close frame and one terminal TLS close-notify
    // are both admitted before the platform descriptor is retired.
    try std.testing.expectEqual(sends_before_close + 2, backend.platform.send_submits);
    try std.testing.expectEqual(@as(usize, 1), fake.shutdown_steps);
    try std.testing.expectEqual(@as(usize, 1), fake.client_closes);
}

test "completion WSS delivers a whole record the engine consumed at once" {
    var fake = fake_tls.FakeRuntime{ .whole_records = true };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);

    // One binary frame in one record, many times the receive seat and spill.
    const payload_len = 6000;
    var record: [4 + payload_len]u8 = undefined;
    record[0..4].* = .{ 0x82, 126, payload_len >> 8, payload_len & 0xff };
    for (record[4..], 0..) |*byte, at| byte.* = @truncate(at *% 31);

    try backend.submitRecv(200, fd);
    try backend.platform.completeRecv(&record);
    const socket_reads = backend.platform.recv_submits;
    var delivered: usize = 0;
    while (delivered < payload_len) {
        try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
        const completion = completions[0];
        try std.testing.expectEqual(@as(u64, 200), completion.user_data);
        const bytes = completion.borrowed.recvBytes().?;
        try std.testing.expect(bytes.len != 0);
        try std.testing.expectEqualSlices(u8, record[4 + delivered ..][0..bytes.len], bytes);
        delivered += bytes.len;
        backend.recycleBorrowed(completion);
        // The record is already inside the engine, so no seat waits on the socket.
        try std.testing.expectEqual(socket_reads, backend.platform.recv_submits);
        if (delivered < payload_len) try backend.submitRecv(200, fd);
    }
}

test "completion WSS drops a read that completes after the transform retired" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [4]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    try backend.submitRecv(210, fd);
    fake.fail_phase = .transmit;
    // The transmit failure retires the transform while the socket read is armed.
    // tolerant: the injected failure settles this send through its completion.
    backend.submitSend(211, fd, "payload") catch {};
    try std.testing.expect(backend.secure.get(1).?.lifecycle == .retired);
    var late = [_]u8{ 0x82, 1, 0x5a };
    try backend.platform.completeRecv(&late);
    for (0..4) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion|
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
    }
}

test "completion WSS retains TLS primary and cleanup until recycle" {
    var fake = fake_tls.FakeRuntime{
        .fail_phase = .handshake,
        .client_cleanup = .init(error.InjectedTlsCleanupFailure),
    };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    _ = try backend.startDial(81, relayTarget());
    var completions: [2]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    const failed = completions[0];
    try std.testing.expectEqual(@as(u64, 81), failed.user_data);
    try std.testing.expectEqual(@as(i32, -1), failed.result);
    const chain = failed.borrowed.failureChain().?;
    try std.testing.expectEqual(
        net.carrier_failure.Phase.secure_handshake,
        failed.borrowed.carrierFailureValue().?.phase,
    );
    try std.testing.expectEqualStrings("InjectedTlsHandshakeFailure", chain.primaryName());
    try std.testing.expectEqualStrings("InjectedTlsCleanupFailure", chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, 1), chain.secondary_count);
    try std.testing.expectEqual(@as(usize, 1), fake.client_closes);

    backend.recycleBorrowed(failed);
    try std.testing.expectEqual(@as(usize, 0), backend.secure.get(1).?.failure_borrows);
}

test "completion WSS runtime-open refusal settles through the admitted dial" {
    var open_failure = net.tls.engine.Failure.init(
        .handshake,
        error.InjectedTlsConfigurationFailure,
    );
    open_failure.chain.note(error.InjectedTlsConfigurationCleanupFailure);
    var fake = fake_tls.FakeRuntime{ .open_failure = open_failure };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    // Engine construction happens only after the platform operation and its
    // terminal completion seat are owned. Refusal is therefore asynchronous,
    // correlated, and can retain the complete structured failure.
    _ = try backend.startDial(91, relayTarget());
    var completions: [2]net.completion.Completion = undefined;
    var count: usize = 0;
    for (0..4) |_| {
        count = try backend.poll(&completions, 0);
        if (count != 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    const failed = completions[0];
    try std.testing.expectEqual(@as(u64, 91), failed.user_data);
    try std.testing.expectEqual(@as(i32, -1), failed.result);
    const chain = failed.borrowed.failureChain().?;
    try std.testing.expectEqual(
        net.carrier_failure.Phase.secure_handshake,
        failed.borrowed.carrierFailureValue().?.phase,
    );
    try std.testing.expectEqualStrings("InjectedTlsConfigurationFailure", chain.primaryName());
    try std.testing.expectEqualStrings(
        "InjectedTlsConfigurationCleanupFailure",
        chain.secondaryName().?,
    );
    try std.testing.expectEqual(@as(u16, 1), chain.secondary_count);
    try std.testing.expectEqual(@as(usize, 0), fake.client_closes);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.close_submits);
    backend.recycleBorrowed(failed);
}

test "completion WSS platform refusal never opens a TLS client" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);
    backend.platform.fail_dial = true;

    try std.testing.expectError(error.SubmitFailed, backend.startDial(101, relayTarget()));
    try std.testing.expectEqual(@as(usize, 0), fake.opens);
    try std.testing.expectEqual(@as(usize, 0), fake.client_closes);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
    try std.testing.expectEqual(@as(usize, 0), backend.secure.count());
}

test "completion WSS close cancels an admitted handshake and joins TLS retirement" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try backend.startDial(102, relayTarget());
    backend.shutdownFd(fd);
    try backend.submitClose(103, fd);

    var dial_seen = false;
    var close_seen = false;
    var completions: [4]net.completion.Completion = undefined;
    for (0..12) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            switch (completion.user_data) {
                102 => {
                    try std.testing.expect(completion.result < 0);
                    dial_seen = true;
                },
                103 => {
                    try std.testing.expectEqual(@as(i32, 0), completion.result);
                    close_seen = true;
                },
                else => {},
            }
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
        if (dial_seen and close_seen) break;
    }
    try std.testing.expect(dial_seen);
    try std.testing.expect(close_seen);
    try std.testing.expectEqual(@as(usize, 1), fake.opens);
    try std.testing.expectEqual(@as(usize, 1), fake.client_closes);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
    try std.testing.expectEqual(@as(usize, 0), backend.secure.count());
}

test "completion WSS keeps platform connect primary ahead of TLS cleanup" {
    var fake = fake_tls.FakeRuntime{
        .client_cleanup = .init(error.InjectedTlsCleanupFailure),
    };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    _ = try backend.startDial(106, relayTarget());
    const internal_ud = backend.platform.pending_connect.?.user_data;
    var platform_chain = glowcap.foundation.FailureChain.init(error.NetworkUnreachable);
    platform_chain.note(error.ResolverCleanupFailed);
    backend.platform.pending_connect = .{
        .user_data = internal_ud,
        .result = -1,
        .failure = error.ConnectFailed,
        .borrowed = .failure(&platform_chain, 41),
    };

    var completions: [2]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    const failed = completions[0];
    try std.testing.expectEqual(@as(i32, -1), failed.result);
    try std.testing.expectEqual(net.carrier_failure.Phase.connect, failed.borrowed.carrierPhase().?);
    const chain = failed.borrowed.failureChain().?;
    try std.testing.expectEqualStrings("NetworkUnreachable", chain.primaryName());
    try std.testing.expectEqualStrings("ResolverCleanupFailed", chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, 2), chain.secondary_count);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.recycle_calls);
    try std.testing.expectEqual(@as(u32, 41), backend.platform.last_recycled_token);
    backend.recycleBorrowed(failed);
}

test "completion WSS retries refused ciphertext submission without rollback" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);
    backend.platform.fail_send = true;

    _ = try backend.startDial(111, relayTarget());
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 1), backend.tls_send_retries.count);
    try std.testing.expectEqual(@as(?u64, 111), backend.conns.get(1).?.external_connect_ud);

    backend.platform.fail_send = false;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 0), backend.tls_send_retries.count);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.send_submits);
    try std.testing.expectEqual(.reading_upgrade, backend.conns.get(1).?.state);
}

test "completion WSS delivers a frame the engine yields in many small records" {
    var fake = fake_tls.FakeRuntime{ .receive_step_bytes = 1 };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);

    // One read carries a hundred one-byte records, each a step that advances.
    const payload_len = 98;
    var frame: [2 + payload_len]u8 = undefined;
    frame[0..2].* = .{ 0x82, payload_len };
    for (frame[2..], 0..) |*byte, at| byte.* = @truncate(at *% 31);

    try backend.submitRecv(200, fd);
    try backend.platform.completeRecv(&frame);
    var delivered: usize = 0;
    while (delivered < payload_len) {
        try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
        const completion = completions[0];
        try std.testing.expectEqual(@as(u64, 200), completion.user_data);
        const bytes = completion.borrowed.recvBytes() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, frame[2 + delivered ..][0..bytes.len], bytes);
        delivered += bytes.len;
        backend.recycleBorrowed(completion);
        if (delivered < payload_len) try backend.submitRecv(200, fd);
    }
}

test "completion WSS close retires a connection still owed a refused send" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);
    backend.platform.fail_send = true;

    // Two connections owe a retry, and the one queued last closes first.
    _ = try backend.startDial(111, relayTarget());
    var completions: [4]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    const closing = try backend.startDial(112, relayTarget());
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 2), backend.tls_send_retries.count);

    backend.shutdownFd(closing);
    try backend.submitClose(113, closing);
    var close_seen = false;
    for (0..12) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 113) close_seen = true;
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
        if (close_seen) break;
    }
    try std.testing.expect(close_seen);
    try std.testing.expectEqual(@as(usize, 1), backend.tls_send_retries.count);
    try std.testing.expectEqual(@as(usize, 1), backend.secure.count());

    // The survivor's retry still finds its own state.
    backend.platform.fail_send = false;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 0), backend.tls_send_retries.count);
    try std.testing.expectEqual(.reading_upgrade, backend.conns.get(1).?.state);
}

test "completion WSS keeps platform send primary ahead of TLS cleanup" {
    var fake = fake_tls.FakeRuntime{
        .client_cleanup = .init(error.InjectedTlsCleanupFailure),
    };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    try backend.submitRecv(115, fd);
    try backend.submitSend(116, fd, "payload");
    const internal_ud = backend.platform.pending_send.?.user_data;
    backend.platform.pending_send = .{
        .user_data = internal_ud,
        .result = -1,
        .failure = error.BrokenPipe,
    };

    try std.testing.expectEqual(@as(usize, 2), try backend.poll(&completions, 0));
    const read = completions[0];
    const failed = completions[1];
    try std.testing.expectEqual(@as(u64, 115), read.user_data);
    try std.testing.expect(read.failure_origin == .terminal_io and failed.failure_origin == .terminal_io);
    try std.testing.expect(read.borrowed.failureChain().? == failed.borrowed.failureChain().?);
    const secure = backend.secure.get(1).?;
    try std.testing.expectEqual(@as(u8, 2), secure.failure_borrows);
    backend.recycleBorrowed(read);
    try std.testing.expectEqual(@as(u8, 1), secure.failure_borrows);
    try std.testing.expectEqual(@as(u64, 116), failed.user_data);
    try std.testing.expectEqual(net.carrier_failure.Phase.transmit, failed.borrowed.carrierPhase().?);
    const chain = failed.borrowed.failureChain().?;
    try std.testing.expectEqualStrings("BrokenPipe", chain.primaryName());
    // The failed platform write strands the TLS-owned ciphertext before the
    // engine destructor runs. Observation order is therefore the abandoned
    // output first, followed by the injected destructor refusal; the bounded
    // chain retains the first name and the truthful total.
    try std.testing.expectEqualStrings("TlsCiphertextAbandoned", chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, 2), chain.secondary_count);
    backend.recycleBorrowed(failed);
    try std.testing.expectEqual(@as(u8, 0), secure.failure_borrows);
}

test "completion WSS shutdown failure settles the close barrier exactly" {
    var fake = fake_tls.FakeRuntime{
        .fail_phase = .shutdown,
        .client_cleanup = .init(error.InjectedTlsShutdownCleanupFailure),
    };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    try backend.submitClose(121, fd);

    var close_failure: ?net.completion.Completion = null;
    for (0..8) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 121) close_failure = completion else if (completion.borrowed.active())
                backend.recycleBorrowed(completion);
        }
        if (close_failure != null) break;
    }
    const failed = close_failure.?;
    try std.testing.expectEqual(@as(i32, -1), failed.result);
    try std.testing.expectEqual(
        net.carrier_failure.Phase.shutdown,
        failed.borrowed.carrierFailureValue().?.phase,
    );
    const chain = failed.borrowed.failureChain().?;
    try std.testing.expectEqualStrings("InjectedTlsShutdownFailure", chain.primaryName());
    try std.testing.expectEqualStrings(
        "InjectedTlsShutdownCleanupFailure",
        chain.secondaryName().?,
    );
    try std.testing.expectEqual(@as(u16, 1), chain.secondary_count);
    backend.recycleBorrowed(failed);
}

test "completion WSS close settles when the platform refuses its close frame" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    try backend.submitClose(121, fd);
    const internal_ud = backend.platform.pending_send.?.user_data;
    backend.platform.pending_send = .{
        .user_data = internal_ud,
        .result = -1,
        .failure = error.BrokenPipe,
    };

    try std.testing.expectEqual(@as(i32, -1), try closeResult(&backend, 121));
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

test "completion WSS close settles when the read fails before its close frame is written" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    try backend.submitRecv(115, fd);
    try backend.submitClose(121, fd);
    // The fake platform reports a send first. Hold the close frame's write
    // back so the read failure lands while it is still in flight.
    const write = backend.platform.pending_send.?;
    backend.platform.pending_send = null;
    backend.platform.pending_recv = .{
        .user_data = backend.platform.armed_recv_ud.?,
        .result = -1,
        .failure = error.ConnectionResetByPeer,
    };
    const count = try backend.poll(&completions, 0);
    for (completions[0..count]) |completion|
        if (completion.borrowed.active()) backend.recycleBorrowed(completion);
    try std.testing.expect(backend.platform.pending_send == null);
    backend.platform.pending_send = write;

    try std.testing.expectEqual(@as(i32, -1), try closeResult(&backend, 121));
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

test "completion WSS close settles when a write outlives the failed client" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    try backend.submitRecv(115, fd);
    try backend.submitSend(116, fd, "payload");
    // The kernel finishes the write, and the turn that fails the read does
    // not reap it.
    const write = backend.platform.pending_send.?;
    backend.platform.pending_send = null;
    backend.platform.pending_recv = .{
        .user_data = backend.platform.armed_recv_ud.?,
        .result = -1,
        .failure = error.ConnectionResetByPeer,
    };
    const count = try backend.poll(&completions, 0);
    for (completions[0..count]) |completion|
        if (completion.borrowed.active()) backend.recycleBorrowed(completion);

    // The close waits on the write, whose success is all that is left to
    // carry the row to its socket close.
    try backend.submitClose(121, fd);
    backend.platform.pending_send = write;
    _ = try closeResult(&backend, 121);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

/// Poll until the close `user_data` names settles and return its result,
/// recycling every borrowed completion met on the way.
fn closeResult(backend: *AdmissionBackend, user_data: u64) !i32 {
    var completions: [2]net.completion.Completion = undefined;
    var result: ?i32 = null;
    for (0..8) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == user_data) result = completion.result;
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
        if (result) |settled| return settled;
    }
    return error.CloseNeverSettled;
}
