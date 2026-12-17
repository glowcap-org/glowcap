//! What the Zig side accepts from the iroh library's results. The library is
//! first-party code the process links, so a count it reports is checked as a
//! contract: bytes within what was offered, a wait, or a fault.

const std = @import("std");
const net = @import("net");
const iroh = @import("iroh");
const stub = @import("iroh_sidecar_stub.zig");
const script = @import("iroh_script_platform.zig");
const ScriptPlatform = script.Platform;
const resetSidecar = script.reset;
const resident = script.resident;
const Backend = iroh.CompletionBackend(ScriptPlatform);

test "managed iroh: a readiness count past the buffer is refused, not read" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    var events: [8]net.multiplexed_resident.ReadyEvent = undefined;
    stub.ready_past_cap = true;
    try std.testing.expectError(error.ReadinessFailed, adapter.drainReady(&events));
}

test "managed iroh: every count a read or write can report is bytes offered, a wait, or a fault" {
    resetSidecar();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var endpoint = resident(threaded.io());
    var adapter = try iroh.MultiplexedAdapter.init(std.testing.allocator, &endpoint);
    defer std.debug.assert(adapter.deinit() == null);
    stub.next_connect = @ptrFromInt(97);
    const id = try adapter.finishConnect(1, null);

    var storage: [8]u8 = @splat(0);
    for (0..storage.len + 1) |len| {
        const offered: isize = @intCast(len);
        var reported: [10]isize = undefined;
        for (reported[0..7], 0..) |*count, i| count.* = offered - 3 + @as(isize, @intCast(i));
        reported[7] = std.math.minInt(isize);
        reported[8] = std.math.maxInt(isize);
        reported[9] = iroh.loop_would_block;
        for (reported) |count| {
            stub.io_result = count;
            for ([_]bool{ true, false }) |reading| {
                const result = if (reading) adapter.tryRead(id, storage[0..len]) else adapter.tryWrite(id, storage[0..len]);
                const failure = adapter.takeFailure(id);
                if (count > offered) {
                    try std.testing.expectEqual(@as(isize, -1), result);
                    try std.testing.expectEqual(error.IrohSidecarContract, failure.?.cause);
                } else if (count >= 0 or count == iroh.loop_would_block) {
                    try std.testing.expectEqual(count, result);
                    try std.testing.expect(failure == null);
                } else {
                    try std.testing.expectEqual(count, result);
                    try std.testing.expectEqual(error.ConnectionLost, failure.?.cause);
                }
            }
        }
    }
    adapter.closeConnection(id);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}

test "iroh completion backend fails a readiness drain the library overfills" {
    resetSidecar();
    var transport = resident(undefined);
    var backend = try Backend.initBoundWithPlatform(std.testing.allocator, &transport, .{}, 1, 64);
    defer backend.deinit();
    _ = try backend.openListener({});
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));

    stub.ready_past_cap = true;
    script.emit_platform_readiness = true;
    try std.testing.expectError(error.SidecarDrainFailed, backend.poll(&completions, 0));
}

/// A backend holding one accepted connection, and that connection's handle.
fn acceptOne(backend: *Backend) !Backend.Fd {
    _ = try backend.openListener({});
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    stub.accept_burst = 1;
    stub.emit_sidecar_accept = true;
    script.emit_platform_readiness = true;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try backend.submitAccept(1, Backend.listen_fd);
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    return completions[0].accepted_fd.?;
}

/// What one read or write completes with when the library reports `count`.
/// Null when the operation is still waiting.
fn completeWith(count: isize, comptime op: enum { read, write }) !?net.completion.Completion {
    resetSidecar();
    var transport = resident(undefined);
    var backend = try Backend.initBoundWithPlatform(std.testing.allocator, &transport, .{}, 1, 64);
    defer backend.deinit();
    const fd = try acceptOne(&backend);
    stub.io_result = count;
    switch (op) {
        .read => try backend.submitRecv(2, fd),
        .write => try backend.submitSend(2, fd, "abcd"),
    }
    var completions: [1]net.completion.Completion = undefined;
    if (try backend.poll(&completions, 0) == 0) return null;
    try std.testing.expectEqual(@as(u64, 2), completions[0].user_data);
    if (completions[0].borrowed.recvBytes() != null) backend.recycleBorrowed(completions[0]);
    return completions[0];
}

test "iroh completion backend takes a write count up to the bytes offered and faults past it" {
    try std.testing.expect(try completeWith(iroh.loop_would_block, .write) == null);
    try std.testing.expectEqual(@as(usize, 4), stub.io_offered);

    const whole = (try completeWith(4, .write)).?;
    try std.testing.expectEqual(@as(i32, 4), whole.result);
    try std.testing.expect(whole.failure == null);

    for ([_]isize{ 5, std.math.maxInt(isize) }) |count| {
        const past = (try completeWith(count, .write)).?;
        try std.testing.expect(past.result < 0);
        try std.testing.expectEqual(error.IrohSidecarContract, past.failure.?);
    }
    for ([_]isize{ 0, -1, std.math.minInt(isize) }) |count| {
        const fault = (try completeWith(count, .write)).?;
        try std.testing.expect(fault.result < 0);
        try std.testing.expectEqual(error.IrohWriteFailed, fault.failure.?);
    }
}

test "iroh completion backend takes a read count up to the buffer offered and faults past it" {
    try std.testing.expect(try completeWith(iroh.loop_would_block, .read) == null);
    const offered: isize = @intCast(stub.io_offered);
    try std.testing.expect(offered > 0);

    const whole = (try completeWith(offered, .read)).?;
    try std.testing.expectEqual(offered, @as(isize, whole.result));
    try std.testing.expect(whole.failure == null);

    for ([_]isize{ offered + 1, std.math.maxInt(isize) }) |count| {
        const past = (try completeWith(count, .read)).?;
        try std.testing.expect(past.result < 0);
        try std.testing.expectEqual(error.IrohSidecarContract, past.failure.?);
    }
    for ([_]isize{ -1, std.math.minInt(isize) }) |count| {
        const fault = (try completeWith(count, .read)).?;
        try std.testing.expect(fault.result < 0);
        try std.testing.expectEqual(error.IrohReadFailed, fault.failure.?);
    }
}
