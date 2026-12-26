//! How a completion-WSS connection closes and sends when its TLS client
//! fails, outlives a write, or writes bytes of its own.

const std = @import("std");
const glowcap = @import("glowcap");
const admission = @import("../support/keyed_relay_admission.zig");
const fake_tls = @import("../support/fake_tls_runtime.zig");

const net = glowcap.net;
const AdmissionBackend = admission.AdmissionBackend;
const secureBackend = admission.secureBackend;
const relayTarget = admission.secureRelayTarget;
const startSecureRelay = admission.startSecureRelay;
const completeSecureUpgrade = admission.completeSecureUpgrade;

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

/// Deliver one frame whose record makes the TLS client write bytes of its
/// own, and return that write while it is still in flight.
fn selfWrittenInFlight(
    backend: *AdmissionBackend,
    fake: *fake_tls.FakeRuntime,
    fd: AdmissionBackend.Fd,
) !net.completion.Completion {
    try backend.submitRecv(130, fd);
    fake.self_written = "alert";
    var frame = [_]u8{ 0x82, 1, 'x' };
    try backend.platform.completeRecv(&frame);
    var completions: [2]net.completion.Completion = undefined;
    const count = try backend.poll(&completions, 0);
    for (completions[0..count]) |completion|
        if (completion.borrowed.active()) backend.recycleBorrowed(completion);
    try std.testing.expectEqual(@as(usize, 0), fake.self_written.len);
    const write = backend.platform.pending_send orelse return error.SelfWrittenBytesNotInFlight;
    backend.platform.pending_send = null;
    return write;
}

test "completion WSS stages a send that waited on bytes the TLS client wrote for itself" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    const write = try selfWrittenInFlight(&backend, &fake, fd);

    // No frame is staged, yet the send seat is taken. The send waits, and
    // only that write's completion can stage it.
    try backend.submitSend(131, fd, "payload");
    backend.platform.pending_send = write;
    var sent: ?i32 = null;
    for (0..4) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 131) sent = completion.result;
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
    }
    try std.testing.expectEqual(@as(?i32, 7), sent);
}

test "completion WSS close resumes after bytes the TLS client wrote for itself" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    const write = try selfWrittenInFlight(&backend, &fake, fd);

    // The close waits on that write, and no frame's completion follows it.
    try backend.submitClose(141, fd);
    backend.platform.pending_send = write;
    _ = try closeResult(&backend, 141);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

test "completion WSS close asked for during the upgrade request stays a close" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try backend.startDial(71, relayTarget());
    var completions: [2]net.completion.Completion = undefined;
    for (0..4) |_| {
        if (backend.conns.get(1)) |c|
            if (c.state == .sending_upgrade and backend.platform.pending_send != null) break;
        _ = try backend.poll(&completions, 0);
    } else return error.UpgradeRequestNeverInFlight;
    const write = backend.platform.pending_send.?;
    backend.platform.pending_send = null;

    backend.shutdownFd(fd);
    try backend.submitClose(151, fd);
    backend.platform.pending_send = write;
    _ = try closeResult(&backend, 151);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

test "completion WSS send settles when its frame fails behind bytes the TLS client wrote for itself" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);
    const write = try selfWrittenInFlight(&backend, &fake, fd);

    try backend.submitSend(151, fd, "payload");
    fake.fail_phase = .transmit;
    backend.platform.pending_send = write;
    var sent: ?i32 = null;
    for (0..4) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 151) sent = completion.result;
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
    }
    try std.testing.expectEqual(@as(?i32, -1), sent);
}

test "completion WSS send waits behind a control reply the platform refused to write" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);

    // The pong is staged and its write refused, so no send is armed while
    // the frame still holds the seat.
    try backend.submitRecv(160, fd);
    backend.platform.fail_send = true;
    var ping = [_]u8{ 0x89, 0 };
    try backend.platform.completeRecv(&ping);
    _ = try backend.poll(&completions, 0);
    try std.testing.expect(backend.platform.pending_send == null);

    try backend.submitSend(161, fd, "payload");
    backend.platform.fail_send = false;
    var sent: ?i32 = null;
    for (0..6) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 161) sent = completion.result;
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
    }
    try std.testing.expectEqual(@as(?i32, 7), sent);
}

test "completion WSS holds a ping behind a send the platform refused to write" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);

    // A data frame and a ping arrive together, and the ping stays retained
    // behind the delivered data.
    try backend.submitRecv(180, fd);
    var input = [_]u8{ 0x82, 1, 'x', 0x89, 0 };
    try backend.platform.completeRecv(&input);
    var delivered = false;
    for (0..4) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 180) delivered = true;
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
    }
    try std.testing.expect(delivered);

    // The reply is staged and its write refused, so no send is armed while
    // the frame holds the seat. The next receive reads the retained ping.
    backend.platform.fail_send = true;
    try backend.submitSend(181, fd, "payload");
    try std.testing.expect(backend.platform.pending_send == null);
    try backend.submitRecv(182, fd);

    const writes = backend.platform.send_submits;
    backend.platform.fail_send = false;
    var sent: ?i32 = null;
    for (0..8) |_| {
        const count = try backend.poll(&completions, 0);
        for (completions[0..count]) |completion| {
            if (completion.user_data == 181) sent = completion.result;
            if (completion.borrowed.active()) backend.recycleBorrowed(completion);
        }
    }
    try std.testing.expectEqual(@as(?i32, 7), sent);
    // The payload and then the pong.
    try std.testing.expectEqual(writes + 2, backend.platform.send_submits);
}

test "completion WSS writes nothing more once its socket close is queued" {
    var fake = fake_tls.FakeRuntime{};
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var backend = try secureBackend(&owner);
    defer admission.deinitAdmissionBackend(&backend);

    const fd = try startSecureRelay(&backend);
    var completions: [2]net.completion.Completion = undefined;
    try completeSecureUpgrade(&backend, 71, &completions);

    // The relay takes one byte of the goodbye, and the close's grace runs
    // out before that write is reaped.
    try backend.submitClose(171, fd);
    backend.platform.pending_send.?.result = 1;
    backend.conns.get(1).?.close.grace_due_ms = 0;
    const writes = backend.platform.send_submits;

    _ = try closeResult(&backend, 171);
    try std.testing.expectEqual(writes, backend.platform.send_submits);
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
