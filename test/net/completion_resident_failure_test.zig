//! Failure observation and claim order at the completion resident, using a
//! scriptable platform so each submission and completion is independently driven.

const std = @import("std");
const glowcap = @import("glowcap");
const admission = @import("../support/relay_admission.zig");
const fake_tls = @import("../support/fake_tls_runtime.zig");
const Platform = admission.AdmissionPlatform;
const net = glowcap.net;
const Resident = net.completion_resident.Resident(Platform, net.external_completion.PlatformRefused(Platform));
/// The resident over the clear-keyed-relay backend, for the cases where the relay's
/// own WebSocket and TLS state sit between the resident and the platform.
const RelayResident = net.completion_resident.Resident(admission.AdmissionBackend, net.external_completion.PlatformRefused(admission.AdmissionBackend));

test "connection failure order identifies a lost send before readiness is drained" {
    var resident = try Resident.init(std.testing.allocator, .{}, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const ops = resident.resident();
    const id = try resident.adopt(100);
    try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "bytes"));
    Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    const ud = resident.backend.pending_send.?.user_data;
    resident.backend.pending_send = .{ .user_data = ud, .result = -1, .failure = error.BrokenPipe };
    resident.pump();
    const report = ops.takeFailure(id) orelse return error.FailureMissing;
    try std.testing.expect(report.lost_send);
    try std.testing.expect(report.phase == null);
    try std.testing.expect(ops.takeFailure(id) == null);
}

test "connection failure order keeps a refused receive before an independent failed send" {
    var resident = try Resident.init(std.testing.allocator, .{}, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const ops = resident.resident();
    resident.backend.fail_recv = true;
    const id = try resident.adopt(100);
    ops.beforeWait(.park);
    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, -1), ops.tryRead(id, &buf));
    try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "later"));
    Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    const ud = resident.backend.pending_send.?.user_data;
    resident.backend.pending_send = .{ .user_data = ud, .result = -1, .failure = error.BrokenPipe };
    var events: [4]net.multiplexed_resident.ReadyEvent = undefined;
    const ready = try ops.drainReady(&events);
    for (ready) |event| {
        if (event.subject == id and event.events & net.multiplexed_resident.ev_write_failed != 0) break;
    } else return error.MissingFailedSend;
    const result = ops.connCloseOutcome(id, .awaited);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqual(error.SubmitFailed, result.failed.chain.cause);
    try std.testing.expectEqualStrings("BrokenPipe", result.failed.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, 1), result.failed.chain.secondary_count);
    try std.testing.expectEqual(@as(usize, 1), resident.backend.send_submits);
    try std.testing.expect(ops.takeFailure(id) == null);
}

test "connection failure order closes after a refused receive, staging append and physical write" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var resident = try Resident.init(failing.allocator(), .{ .fail_recv = true }, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const ops = resident.resident();
    const id = try resident.adopt(100);
    ops.beforeWait(.park);
    try std.testing.expectEqual(@as(isize, 4), ops.tryWrite(id, "send"));
    Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    failing.fail_index = failing.alloc_index;
    const refused = ops.tryWrite(id, "append");
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(isize, -1), refused);
    var detail = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "CarrierWrite");
    detail.note(error.CleanupFailed);
    resident.backend.terminal_report = .{ .chain = detail };
    const ud = resident.backend.pending_send.?.user_data;
    resident.backend.pending_send = .{ .user_data = ud, .result = -1, .failure = error.BrokenPipe, .failure_origin = .terminal_io };
    const result = ops.connCloseOutcome(id, .awaited);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqual(error.SubmitFailed, result.failed.chain.cause);
    try std.testing.expectEqualStrings("OutOfMemory", result.failed.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, 3), result.failed.chain.secondary_count);
    try std.testing.expectEqual(@as(usize, 1), resident.backend.reports_taken);
}

test "connection failure order counts a marked borrowed report also kept by the provider just once" {
    for ([_]bool{ false, true }) |earlier_staging| {
        for ([_]bool{ false, true }) |phase_only| try expectSharedCarrier(earlier_staging, phase_only);
    }
}

fn expectSharedCarrier(earlier_staging: bool, phase_only: bool) !void {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var resident = try Resident.init(failing.allocator(), .{}, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const id = try resident.adopt(100);
    const ops = resident.resident();
    try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "first"));
    Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    if (earlier_staging) {
        failing.fail_index = failing.alloc_index;
        const refused = ops.tryWrite(id, "later");
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(@as(isize, -1), refused);
    }
    var detail = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "CarrierWrite");
    detail.note(error.CleanupFailed);
    const borrowed: net.carrier_failure.Failure = .{
        .chain = detail,
        .phase = .transmit,
        .detail = .{ .engine_code = -19, .verification_flags = 1 },
    };
    resident.backend.terminal_report = if (phase_only)
        .{ .chain = detail }
    else
        .{ .chain = detail, .phase = .transmit, .detail = .{ .peer_alert = 48, .verification_flags = 2 } };
    const ud = resident.backend.pending_send.?.user_data;
    resident.backend.pending_send = .{
        .user_data = ud,
        .result = -1,
        .failure_origin = .terminal_io,
        .borrowed = if (phase_only) .phaseOnly(.transmit) else .carrierFailure(&borrowed, 17),
    };
    resident.pump();
    try std.testing.expectEqual(@as(u32, if (phase_only) 0 else 17), resident.backend.last_recycled_token);
    const report = ops.takeFailure(id) orelse return error.FailureMissing;
    try std.testing.expectEqualStrings(if (earlier_staging) "OutOfMemory" else "CarrierWrite", report.chain.primaryName());
    try std.testing.expectEqualStrings(if (earlier_staging) "CarrierWrite" else "CleanupFailed", report.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, if (earlier_staging) 2 else 1), report.chain.secondary_count);
    try std.testing.expectEqual(@as(?net.carrier_failure.Phase, if (earlier_staging) null else .transmit), report.phase);
    const expect_detail = !earlier_staging and !phase_only;
    try std.testing.expectEqual(@as(?i32, if (expect_detail) -19 else null), report.detail.engine_code);
    try std.testing.expectEqual(@as(?u8, if (expect_detail) 48 else null), report.detail.peer_alert);
    try std.testing.expectEqual(@as(u32, if (expect_detail) 3 else 0), report.detail.verification_flags);
    try std.testing.expectEqual(@as(usize, 1), resident.backend.reports_taken);
    try std.testing.expect(ops.takeFailure(id) == null);
}

test "connection failure order enriches a scalar read from the same latch on the write" {
    var resident = try Resident.init(std.testing.allocator, .{}, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const id = try resident.adopt(100);
    const ops = resident.resident();
    ops.beforeWait(.park);
    const read_ud = resident.backend.armed_recv_ud.?;
    resident.backend.pending_recv = .{ .user_data = read_ud, .result = -1, .failure = error.WriteFailed, .failure_origin = .terminal_io };
    resident.pump();
    try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "first"));
    Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    var detail = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "CarrierWrite");
    detail.note(error.CleanupFailed);
    const send_ud = resident.backend.pending_send.?.user_data;
    resident.backend.pending_send = .{
        .user_data = send_ud,
        .result = -1,
        .failure_origin = .terminal_io,
        .borrowed = .failure(&detail, 17),
    };
    resident.pump();
    const report = ops.takeFailure(id) orelse return error.FailureMissing;
    try std.testing.expectEqualStrings("CarrierWrite", report.chain.primaryName());
    try std.testing.expectEqualStrings("CleanupFailed", report.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, 1), report.chain.secondary_count);
}

test "connection failure order keeps a retained terminal report at the position of its write" {
    try retainedWrite(false, false);
    try retainedWrite(true, false);
}

test "connection failure order claims a retained terminal write before dispatch without staging refusal" {
    try retainedWrite(false, true);
}

test "connection failure order claims a retained terminal write before dispatch behind staging refusal" {
    try retainedWrite(true, true);
}

fn retainedWrite(earlier_staging: bool, before_dispatch: bool) !void {
    const External = net.external_completion.CompletionBackend(Platform);
    const Wrapped = net.completion_resident.Resident(External, net.external_completion.PlatformRefused(External));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const backend = try External.initWithPlatform(std.testing.allocator, .{ .providers = &.{} }, .{}, 16, 256);
    var resident = try Wrapped.init(failing.allocator(), backend, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const id = try resident.adopt(100);
    const ops = resident.resident();
    try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "first"));
    Wrapped.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    if (earlier_staging) {
        failing.fail_index = failing.alloc_index;
        const refused = ops.tryWrite(id, "later");
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(@as(isize, -1), refused);
    }
    var detail = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "CarrierWrite");
    detail.note(error.CleanupFailed);
    resident.backend.platform.terminal_report = .{ .chain = detail };
    const ud = resident.backend.platform.pending_send.?.user_data;
    resident.backend.platform.pending_send = .{ .user_data = ud, .result = -1, .failure = error.WriteFailed, .failure_origin = .terminal_io };
    if (!before_dispatch) resident.pump();
    const report = ops.takeFailure(id) orelse return error.FailureMissing;
    try std.testing.expectEqualStrings(if (earlier_staging) "OutOfMemory" else "CarrierWrite", report.chain.primaryName());
    try std.testing.expectEqualStrings(if (earlier_staging) "CarrierWrite" else "CleanupFailed", report.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, if (earlier_staging) 2 else 1), report.chain.secondary_count);
    switch (ops.connCloseOutcome(id, .awaited)) {
        .complete => {},
        .failed => |duplicate| return duplicate.chain.cause,
        .pending => return error.UnexpectedPendingClose,
    }
    try std.testing.expect(ops.takeFailure(id) == null);
    try std.testing.expectEqual(@as(usize, 1), resident.backend.platform.send_submits);
    try std.testing.expectEqual(@as(usize, 1), resident.backend.platform.reports_taken);
}

test "draining resident returns an ignored read borrow on success, independent failure or abort" {
    const Outcome = enum { success, independent, abort, drain };
    for ([_]Outcome{ .success, .independent, .abort, .drain }) |outcome| {
        var resident = try Resident.init(std.testing.allocator, .{}, .{});
        defer {
            resident.closeAndDrain(2_000) catch unreachable;
            resident.deinit();
        }
        const id = try resident.adopt(100);
        const ops = resident.resident();
        ops.beforeWait(.park);
        try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "bytes"));
        Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
        const send = resident.backend.pending_send.?;
        resident.backend.pending_send = null;
        try std.testing.expect(ops.connCloseOutcome(id, .awaited) == .pending);
        var detail = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "IgnoredRead");
        detail.note(error.TransportCleanup);
        resident.backend.pending_recv = .{
            .user_data = resident.backend.armed_recv_ud.?,
            .result = -1,
            .failure_origin = .terminal_io,
            .borrowed = .failure(&detail, 73),
        };
        resident.pump();
        try std.testing.expect(ops.takeFailure(id) == null);
        try std.testing.expect(ops.connCloseOutcome(id, .awaited) == .pending);
        try std.testing.expectEqual(@as(usize, 0), resident.backend.recycle_calls);
        resident.backend.pending_send = send;
        switch (outcome) {
            .success => try std.testing.expect(ops.connCloseOutcome(id, .awaited) == .complete),
            .independent => {
                resident.backend.pending_send = .{ .user_data = send.user_data, .result = -1, .failure = error.BrokenPipe };
                const close = ops.connCloseOutcome(id, .awaited);
                try std.testing.expect(close == .failed);
                try std.testing.expectEqualStrings("BrokenPipe", close.failed.chain.primaryName());
                try std.testing.expectEqual(@as(u16, 0), close.failed.chain.secondary_count);
            },
            .abort => try std.testing.expect(ops.connAbortOutcome(id, .awaited).? == .complete),
            .drain => try resident.closeAndDrain(2_000),
        }
        try std.testing.expect(ops.takeFailure(id) == null);
        try std.testing.expectEqual(@as(usize, 1), resident.backend.recycle_calls);
        try std.testing.expectEqual(@as(u32, 73), resident.backend.last_recycled_token);
    }
}

test "draining resident refines an unclaimed marked send from the following read" {
    const Case = struct {
        claimed: bool = false,
        shared: bool = true,
        internal_steps: usize = 0,
        expected: enum { rich, scalar, complete } = .rich,
    };
    for ([_]Case{
        .{},
        .{ .claimed = true, .expected = .complete },
        .{ .shared = false, .expected = .scalar },
        .{ .internal_steps = 1 },
        .{ .internal_steps = 128, .expected = .scalar },
    }) |case| {
        var resident = try Resident.init(std.testing.allocator, .{}, .{});
        defer {
            resident.closeAndDrain(2_000) catch unreachable;
            resident.deinit();
        }
        const id = try resident.adopt(100);
        const ops = resident.resident();
        ops.beforeWait(.park);
        try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "bytes"));
        Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
        const send_ud = resident.backend.pending_send.?.user_data;
        resident.backend.pending_send = null;
        try std.testing.expect(ops.connCloseOutcome(id, .awaited) == .pending);

        var detail = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "CarrierWrite");
        detail.note(error.TransportCleanup);
        resident.backend.pending_send = .{
            .user_data = send_ud,
            .result = -1,
            .failure = error.BrokenPipe,
            .failure_origin = if (case.shared) .terminal_io else .operation,
        };
        resident.backend.pending_recv = .{
            .user_data = resident.backend.armed_recv_ud.?,
            .result = -1,
            .failure_origin = .terminal_io,
            .borrowed = .failure(&detail, 73),
        };
        // Only the earlier snapshot consumes the scalar before close.
        resident.backend.internal_steps = case.internal_steps;
        if (case.claimed) {
            resident.pump();
            const first = ops.takeFailure(id) orelse return error.FailureMissing;
            try std.testing.expectEqualStrings("BrokenPipe", first.chain.primaryName());
        }
        // Close reaps the already-ready read before claiming the write.
        const close = ops.connCloseOutcome(id, .awaited);
        switch (case.expected) {
            .complete => try std.testing.expect(close == .complete),
            .rich, .scalar => {
                try std.testing.expect(close == .failed);
                const chain = close.failed.chain;
                if (case.expected == .rich) {
                    try std.testing.expectEqualStrings("CarrierWrite", chain.primaryName());
                    try std.testing.expectEqualStrings("TransportCleanup", chain.secondaryName().?);
                    try std.testing.expectEqual(@as(u16, 1), chain.secondary_count);
                } else {
                    try std.testing.expectEqualStrings("BrokenPipe", chain.primaryName());
                    try std.testing.expectEqual(@as(u16, 0), chain.secondary_count);
                }
            },
        }
        if (case.internal_steps == 128) {
            // The close returned while unrelated ready work still preceded
            // the read. Retirement releases its eventual borrow.
            try std.testing.expect(resident.backend.internal_steps >= 64);
            try std.testing.expectEqual(@as(usize, 0), resident.backend.recycle_calls);
            try resident.closeAndDrain(2_000);
        }
        try std.testing.expectEqual(@as(usize, 1), resident.backend.recycle_calls);
        try std.testing.expectEqual(@as(u32, 73), resident.backend.last_recycled_token);
        try std.testing.expect(ops.takeFailure(id) == null);
    }
}

test "draining resident gives the first close the same read disposition as a subsequent close" {
    for ([_]bool{ false, true }) |marked| {
        for ([_]bool{ false, true }) |write_fails| {
            try closeWithReadyRead(marked, write_fails, false);
            try closeWithReadyRead(marked, write_fails, true);
        }
    }
}

fn closeWithReadyRead(marked: bool, write_fails: bool, observed_before_close: bool) !void {
    var resident = try Resident.init(std.testing.allocator, .{}, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const ops = resident.resident();
    const id = try resident.adopt(100);
    ops.beforeWait(.park);
    try std.testing.expectEqual(@as(isize, 5), ops.tryWrite(id, "bytes"));
    Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    const send = resident.backend.pending_send.?;
    resident.backend.pending_send = null;
    var read = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "ReadCause");
    read.note(error.ReadCleanup);
    resident.backend.pending_recv = .{
        .user_data = resident.backend.armed_recv_ud.?,
        .result = -1,
        .failure_origin = if (marked) .terminal_io else .operation,
        .borrowed = .failure(&read, 19),
    };
    if (observed_before_close) {
        resident.pump();
        const snapshot = ops.takeFailure(id) orelse return error.FailureMissing;
        try std.testing.expectEqualStrings("ReadCause", snapshot.chain.primaryName());
        try std.testing.expectEqualStrings("ReadCleanup", snapshot.chain.secondaryName().?);
    } else {
        try std.testing.expect(ops.takeFailure(id) == null);
    }
    if (marked and !observed_before_close) resident.backend.terminal_report = .{ .chain = read };
    // The caller's read ownership ends at this first close. The physical
    // write remains outstanding while the close processes a ready read.
    try std.testing.expect(ops.connCloseOutcome(id, .awaited) == .pending);
    if (!write_fails) try std.testing.expect(ops.takeFailure(id) == null);
    resident.backend.pending_send = if (write_fails)
        .{ .user_data = send.user_data, .result = -1, .failure = error.WriteFailed }
    else
        send;
    const close = ops.connCloseOutcome(id, .awaited);
    if (write_fails) {
        try std.testing.expect(close == .failed);
        try std.testing.expectEqual(error.WriteFailed, close.failed.chain.cause);
        try std.testing.expectEqual(0, close.failed.chain.secondary_count);
        try std.testing.expectEqual(@as(u16, 0), close.failed.chain.secondary_count);
    } else {
        try std.testing.expect(close == .complete);
    }
    try std.testing.expectEqual(@as(usize, 1), resident.backend.recycle_calls);
    try std.testing.expectEqual(@as(u32, 19), resident.backend.last_recycled_token);
    try std.testing.expect(ops.takeFailure(id) == null);
}

test "an independent report precedes a marked transfer with the same scalar across live snapshots" {
    for ([_]bool{ false, true }) |dispatched| {
        for ([_]TransferDetail{ .scalar, .retained, .borrowed_and_retained }) |detail|
            try expectLiveOrder(dispatched, detail);
    }
}

const TransferDetail = enum { scalar, retained, borrowed_and_retained };

fn expectLiveOrder(dispatched: bool, detail: TransferDetail) !void {
    var resident = try Resident.init(std.testing.allocator, .{}, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const id = try resident.adopt(100);
    const ops = resident.resident();
    ops.beforeWait(.park);
    try std.testing.expectEqual(5, ops.tryWrite(id, "bytes"));
    Resident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    resident.backend.independent_report = .{ .chain = .initNamed(error.BrokenPipe, "PriorFailure"), .phase = .receive, .detail = .{ .engine_code = -12 } };
    var transfer = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "TransferFailure");
    transfer.note(error.TransferCleanup);
    if (detail != .scalar) resident.backend.terminal_report = .{ .chain = transfer };
    const send = resident.backend.pending_send.?.user_data;
    resident.backend.pending_send = .{ .user_data = send, .result = -1, .failure = error.BrokenPipe, .failure_origin = .terminal_io };
    resident.backend.pending_recv = .{
        .user_data = resident.backend.armed_recv_ud.?,
        .result = -1,
        .failure = error.BrokenPipe,
        .failure_origin = .terminal_io,
        .borrowed = if (detail == .borrowed_and_retained) .failure(&transfer, 23) else .{},
    };
    if (dispatched) ops.beforeWait(.park);
    var report = ops.takeFailure(id) orelse return error.FailureMissing;
    try std.testing.expectEqualStrings("PriorFailure", report.chain.primaryName());
    try std.testing.expectEqual(@as(?i32, -12), report.detail.engine_code);
    ops.beforeWait(.park);
    // A scalar-only backend first exposes the transfer when its completion dispatches.
    if (!dispatched and detail == .scalar) {
        try std.testing.expectEqual(0, report.chain.secondary_count);
        const late = ops.takeFailure(id) orelse return error.FailureMissing;
        report.chain.noteChain(late.chain);
    }
    try std.testing.expectEqualStrings(if (detail == .scalar) "BrokenPipe" else "TransferFailure", report.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, if (detail == .scalar) 1 else 2), report.chain.secondary_count);
    try std.testing.expect(ops.takeFailure(id) == null);
}

test "draining resident keeps the clear relay read borrow for its failed write" {
    try clearDrainingWrite(false);
    try clearDrainingWrite(true);
}

fn clearDrainingWrite(staging_refused: bool) !void {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var resident = try RelayResident.init(failing.allocator(), try admission.admissionBackend(std.testing.allocator), .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const fd = try admission.openAdmissionRelay(&resident.backend);
    const id = try resident.adopt(fd);
    const ops = resident.resident();
    ops.beforeWait(.park);
    try std.testing.expectEqual(@as(isize, 7), ops.tryWrite(id, "payload"));
    RelayResident.Completions.startSend(&resident, id, resident.conns.getPtr(id).?);
    if (staging_refused) {
        failing.fail_index = failing.alloc_index;
        const result = ops.tryWrite(id, "more");
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(@as(isize, -1), result);
    }
    const allocation = @intFromPtr(resident.conns.getPtr(id).?.front.items.ptr);
    const held = resident.backend.platform.pending_send.?;
    resident.backend.platform.pending_send = null;
    try std.testing.expect(ops.connCloseOutcome(id, .awaited) == .pending);
    const row = resident.conns.getPtr(id).?;
    try std.testing.expect(row.close == .draining and row.recv == .armed and row.send == .armed);

    var detail = glowcap.foundation.FailureChain.initNamed(error.BrokenPipe, "ClearRelayRead");
    detail.note(error.TransportCleanup);
    const recycled = resident.backend.platform.recycle_calls;
    resident.backend.platform.pending_recv = .{
        .user_data = resident.backend.platform.armed_recv_ud.?,
        .result = -1,
        .borrowed = .failure(&detail, 73),
    };
    resident.pump();
    // The relay returned the external send seat. Its lower send completion
    // is still held, and the resident still owns the submitted allocation.
    try std.testing.expect(row.send == .idle);
    try std.testing.expectEqual(@as(usize, 7), row.front.items.len);
    try std.testing.expectEqual(row.front.items.len, row.sent);
    try std.testing.expectEqual(allocation, @intFromPtr(row.front.items.ptr));
    resident.backend.platform.pending_send = held;
    const close = ops.connCloseOutcome(id, .awaited);
    try std.testing.expect(close == .failed);
    if (staging_refused) {
        try std.testing.expectEqual(error.OutOfMemory, close.failed.chain.cause);
        try std.testing.expectEqualStrings("ClearRelayRead", close.failed.chain.secondaryName().?);
        try std.testing.expectEqual(@as(u16, 2), close.failed.chain.secondary_count);
    } else {
        try std.testing.expectEqual(error.BrokenPipe, close.failed.chain.cause);
        try std.testing.expectEqualStrings("ClearRelayRead", close.failed.chain.primaryName());
        try std.testing.expectEqualStrings("TransportCleanup", close.failed.chain.secondaryName().?);
        try std.testing.expectEqual(@as(u16, 1), close.failed.chain.secondary_count);
    }
    try std.testing.expectEqual(recycled + 1, resident.backend.platform.recycle_calls);
    try std.testing.expectEqual(@as(u32, 73), resident.backend.platform.last_recycled_token);
    try std.testing.expect(ops.takeFailure(id) == null);
}

test "connection failure order retains the WSS write and TLS cleanup behind a staging refusal" {
    try wssFanOut(false);
}

test "connection failure order retains one scalar WSS write when report storage refuses" {
    try wssFanOut(true);
}

fn wssFanOut(refuse_report_storage: bool) !void {
    var fake = fake_tls.FakeRuntime{ .client_cleanup = .init(error.InjectedTlsCleanupFailure) };
    var runtime = fake.erased();
    var owner = try net.tls.runtime_owner.Owner.init(std.testing.allocator, &runtime);
    defer std.debug.assert(owner.release() == .released);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var resident = try RelayResident.init(failing.allocator(), try admission.secureBackend(&owner), .{});
    defer {
        failing.fail_index = std.math.maxInt(usize);
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    const fd = try admission.startSecureRelay(&resident.backend);
    var completions: [2]net.completion.Completion = undefined;
    try admission.completeSecureUpgrade(&resident.backend, 71, &completions);
    const id = try resident.adopt(fd);
    const row = resident.conns.getPtr(id).?;
    const ops = resident.resident();
    ops.beforeWait(.park);
    try std.testing.expect(row.recv == .armed);
    try std.testing.expectEqual(@as(isize, 7), ops.tryWrite(id, "payload"));
    RelayResident.Completions.startSend(&resident, id, row);
    try std.testing.expect(row.send == .armed);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectEqual(@as(isize, -1), ops.tryWrite(id, "second"));
    if (!refuse_report_storage) failing.fail_index = std.math.maxInt(usize);

    const ud = resident.backend.platform.pending_send.?.user_data;
    resident.backend.platform.pending_send = .{ .user_data = ud, .result = -1, .failure = error.BrokenPipe };
    resident.pump();
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(row.send != .armed);
    try std.testing.expectEqual(@as(usize, @intFromBool(!refuse_report_storage)), resident.conn_failures.count());
    const report = ops.takeFailure(id) orelse return error.FailureMissing;
    try std.testing.expectEqual(error.OutOfMemory, report.chain.cause);
    try std.testing.expectEqualStrings("BrokenPipe", report.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, if (refuse_report_storage) 1 else 3), report.chain.secondary_count);
    try std.testing.expectEqual(@as(usize, 0), resident.conn_failures.count());
    try std.testing.expect(ops.takeFailure(id) == null);
    // WSS also lends its close failure. Returning that borrow retires
    // the backend handle after the resident has finished draining it.
    try resident.closeAndDrain(2_000);
    try std.testing.expectEqual(@as(usize, 0), resident.backend.conns.count());
}

test "close ownership: cancellation returns a close failure once after both dial completions" {
    for ([_]bool{ false, true }) |close_first| {
        for ([_]bool{ false, true }) |detail| {
            var resident = try Resident.init(std.testing.allocator, .{ .internal_steps = 1, .close_result = -1 }, .{});
            defer {
                resident.closeAndDrain(2_000) catch unreachable;
                resident.deinit();
            }
            const dialer = resident.resident().dialer().?;
            const id = 7;
            try resident.dials.put(std.testing.allocator, id, .{ .fd = 101, .state = .connecting });
            try std.testing.expect(dialer.cancelDial(id) == null);
            var failure = glowcap.foundation.FailureChain.init(error.CloseFailed);
            failure.note(error.CleanupFailed);
            if (detail) resident.backend.pending_close.?.borrowed = .failure(&failure, 13);
            if (close_first) resident.pump();
            resident.backend.pending_connect = .{ .user_data = net.completion_resident.userData(.connect, id), .result = -1 };
            if (!close_first) resident.pump();
            try std.testing.expectEqual(0, resident.records.len);
            resident.pump();
            try std.testing.expectEqual(1, resident.records.len);
            try std.testing.expectEqual(@intFromBool(detail), resident.backend.recycle_calls);
            const result = dialer.cancelDial(id) orelse return error.LostCloseFailure;
            try std.testing.expectEqual(error.CloseFailed, result.cause);
            try std.testing.expectEqual(@as(?anyerror, if (detail) error.CleanupFailed else null), result.secondary_cause);
            try std.testing.expect(dialer.cancelDial(id) == null);
            try std.testing.expectEqual(0, resident.dial_failures.count());
        }
    }
}

test "completion lifetime: withdrawing a listener returns every borrowed report" {
    var resident = try Resident.init(std.testing.allocator, .{}, .{});
    defer {
        resident.closeAndDrain(2_000) catch unreachable;
        resident.deinit();
    }
    resident.listen_waits = 1;
    resident.closing_listeners = 1;
    var returned: [3]u32 = undefined;
    const report = glowcap.foundation.FailureChain.init(error.ListenerClosed);
    for ([_]u64{
        net.completion_resident.userData(.listen_ready, 1),
        net.completion_resident.userData(.accept, 1),
        net.completion_resident.userData(.listen_close, 1),
    }, 1..) |ud, token| {
        Resident.Completions.dispatch(&resident, .{
            .user_data = ud,
            .result = -1,
            .borrowed = .failure(&report, @intCast(token)),
        });
        returned[token - 1] = resident.backend.last_recycled_token;
    }
    try std.testing.expectEqual(3, resident.backend.recycle_calls);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, &returned);
    try std.testing.expectEqual(0, resident.records.len);
}
