//! External adoption transfers a connection once. Failures before the
//! provider call return directly. Later failures settle through the observer,
//! even when a close completes after the operation.

const std = @import("std");
const glowcap = @import("glowcap");
const driver = glowcap.driver;
const net = glowcap.net;
const fixtures = @import("residents.zig");
const ExternalAdoptionResident = fixtures.ExternalAdoptionResident;
const ObservedOpen = fixtures.ObservedOpen;
const IgnoreSessionOpen = fixtures.IgnoreSessionOpen;
const frame_cap = fixtures.frame_cap;
const opts = fixtures.opts;

test "external adoption respects nested opens and their terminal failures" {
    const Nested = struct {
        fn reserve(ctx: *anyopaque, _: u64) !void {
            const host: *driver.HostRuntime = @ptrCast(@alignCast(ctx));
            try host.startAdoptExternal("nested", 10, .dialed, 2, .{
                .ctx = ctx,
                .opened = IgnoreSessionOpen.opened,
                .failed = IgnoreSessionOpen.failed,
            });
            if (host.terminal_failure != null) return;
            // Check before the outer append so a missing reservation fails here.
            try std.testing.expect(host.pending_opens.capacity >= 2);
        }
    };
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    for ([_]bool{ false, true }) |terminal| {
        var outer = ExternalAdoptionResident{ .wake = try net.wake_channel.WakeChannel.open(), .close_completes = true };
        defer outer.deinit();
        var inner = ExternalAdoptionResident{
            .wake = try net.wake_channel.WakeChannel.open(),
            .conn = 10,
            .key_seed = 0x31,
            .close_completes = true,
            .missing_key = terminal,
            .close_failure = if (terminal) .init(error.ProviderContract) else null,
        };
        defer inner.deinit();
        var observed = ObservedOpen{};
        var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{}, .ephemeral, observed.steppedOpts());
        defer runtime.deinit();
        _ = try runtime.addResident(.{ .symbol = "outer", .designator_scheme = .key }, outer.multiplexedResident());
        _ = try runtime.addResident(.{ .symbol = "nested", .designator_scheme = .key }, inner.multiplexedResident());
        try runtime.pending_opens.ensureTotalCapacityPrecise(allocator, 1);
        const result = runtime.startAdoptExternal("outer", outer.conn, .dialed, 1, .{
            .ctx = &runtime,
            .reserve = Nested.reserve,
            .opened = IgnoreSessionOpen.opened,
            .failed = IgnoreSessionOpen.failed,
        });
        if (terminal) {
            try std.testing.expectError(error.ProviderContract, result);
            try std.testing.expectEqual(0, outer.claim_calls);
            try std.testing.expectEqual(0, runtime.open_admissions);
        } else {
            try result;
            try std.testing.expectEqual(2, runtime.pending_opens.items.len);
            try std.testing.expectEqual(2, runtime.open_admissions);
        }
    }
}

test "external adoption reserves the outcome before the claim and allocates a row only for a connection" {
    const Refuse = struct {
        fn reserve(_: *anyopaque, _: u64) !void {
            return error.OutOfMemory;
        }
    };
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var resident = ExternalAdoptionResident{ .wake = try net.wake_channel.WakeChannel.open() };
    defer resident.deinit();
    var observed = ObservedOpen{};
    var runtime = try driver.HostRuntime.init(failing.allocator(), threaded.io(), .{}, .ephemeral, observed.steppedOpts());
    defer runtime.deinit();
    const transport = ExternalAdoptionResident.transport;
    _ = try runtime.addResident(.{ .symbol = transport, .designator_scheme = .key }, resident.multiplexedResident());

    var full = observed.observer();
    full.reserve = Refuse.reserve;
    try std.testing.expectError(error.OutOfMemory, runtime.startAdoptExternal(transport, resident.conn, .dialed, 41, full));
    try std.testing.expectEqual(0, resident.claim_calls);
    try std.testing.expect(observed.failure == null);

    // With no memory left, a refusal must still carry the provider's cause.
    failing.fail_index = failing.alloc_index;
    defer failing.fail_index = std.math.maxInt(usize);
    try runtime.startAdoptExternal(transport, resident.conn + 1, .dialed, 42, observed.observer());
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(error.InvalidAddress, observed.failure.?);
    try std.testing.expectEqual(1, resident.claim_calls);
    try std.testing.expectEqual(0, resident.close_calls);
    try std.testing.expectEqual(0, runtime.open_admissions);
    try std.testing.expectEqual(0, observed.reservations);

    // The provider transfers this connection. Its close can outlive the
    // failed allocation and the operation that reported it.
    try runtime.startAdoptExternal(transport, resident.conn, .dialed, 43, observed.observer());
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(error.OutOfMemory, observed.failure.?);
    try std.testing.expectEqual(2, resident.claim_calls);
    try std.testing.expectEqual(1, resident.close_calls);
    try std.testing.expectEqual(1, runtime.closing_claims.count());
    try std.testing.expect(runtime.terminal_failure == null);
    try std.testing.expectEqual(0, observed.reservations);
    try std.testing.expectEqual(0, runtime.open_admissions);

    resident.close_ready = true;
    _ = try resident.wake.nudge();
    _ = try runtime.stepAny(0);
    try std.testing.expectEqual(0, runtime.closing_claims.count());
    try std.testing.expectEqual(2, resident.close_calls);
    try std.testing.expectEqual(error.ResidentCloseFailed, runtime.release_failure.?.chain.cause);
    try std.testing.expectEqual(error.OutOfMemory, observed.failure.?);
}

test "external adoption reserves overlapping closes before taking a second claim" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const Finish = enum { ready, shutdown_after_refusal, shutdown_after_retry };
    for (std.enums.values(Finish)) |finish| {
        var failing = std.testing.FailingAllocator.init(allocator, .{});
        var first = ExternalAdoptionResident{ .wake = try net.wake_channel.WakeChannel.open(), .missing_key = true, .abortable = true };
        defer first.deinit();
        var second = ExternalAdoptionResident{ .wake = try net.wake_channel.WakeChannel.open(), .missing_key = true, .abortable = true };
        defer second.deinit();
        active: {
            var observed = ObservedOpen{};
            var runtime = try driver.HostRuntime.init(failing.allocator(), threaded.io(), .{}, .ephemeral, observed.steppedOpts());
            defer runtime.deinit();
            _ = try runtime.addResident(.{ .symbol = "first", .designator_scheme = .key }, first.multiplexedResident());
            _ = try runtime.addResident(.{ .symbol = "second", .designator_scheme = .key }, second.multiplexedResident());

            failing.fail_index = failing.alloc_index;
            try runtime.startAdoptExternal("first", first.conn, .dialed, 1, observed.observer());
            try std.testing.expectEqual(error.InvalidAddress, observed.failure.?);
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expectError(error.OutOfMemory, runtime.startAdoptExternal("second", second.conn, .dialed, 2, observed.observer()));
            try std.testing.expectEqual(0, second.claim_calls);
            try std.testing.expectEqual(0, observed.reservations);
            try std.testing.expectEqual(1, runtime.closing_claims.count());

            failing.fail_index = std.math.maxInt(usize);
            if (finish == .shutdown_after_refusal) break :active;
            try runtime.startAdoptExternal("second", second.conn, .dialed, 2, observed.observer());
            try std.testing.expectEqual(2, runtime.closing_claims.count());
            if (finish == .ready) {
                // Both residents use the same connection id. Finish in reverse order.
                for ([_]*ExternalAdoptionResident{ &second, &first }, 0..) |resident, i| {
                    resident.close_ready = true;
                    _ = try resident.wake.nudge();
                    _ = try runtime.stepAny(0);
                    try std.testing.expectEqual(1 - i, runtime.closing_claims.count());
                    try std.testing.expectEqual(2, resident.close_calls);
                    resident.close_ready = false;
                }
            }
        }
        try std.testing.expectEqual(@intFromBool(finish != .ready), first.abort_calls);
        try std.testing.expectEqual(@intFromBool(finish == .shutdown_after_retry), second.abort_calls);
    }
}

test "external adoption keeps the outer close reservation when a callback starts a second claim" {
    const Nested = struct {
        fn reserve(ctx: *anyopaque) !void {
            const observed: *ObservedOpen = @ptrCast(@alignCast(ctx));
            const host: *driver.HostRuntime = @ptrCast(@alignCast(observed.hook_ctx.?));
            try host.startAdoptExternal("inner", ExternalAdoptionResident.conn_id, .dialed, 2, observed.observer());
            try std.testing.expectEqual(error.InvalidAddress, observed.failure.?);
            return error.OutOfMemory;
        }
    };
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var outer = ExternalAdoptionResident{ .wake = try net.wake_channel.WakeChannel.open(), .abortable = true };
    defer outer.deinit();
    var inner = ExternalAdoptionResident{ .wake = try net.wake_channel.WakeChannel.open(), .abortable = true, .missing_key = true };
    defer inner.deinit();
    {
        var observed = ObservedOpen{};
        var options = observed.steppedOpts();
        options.drive.stepped.close_observer.reserve = Nested.reserve;
        var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{}, .ephemeral, options);
        defer runtime.deinit();
        observed.hook_ctx = &runtime;
        _ = try runtime.addResident(.{ .symbol = "outer", .designator_scheme = .key }, outer.multiplexedResident());
        _ = try runtime.addResident(.{ .symbol = "inner", .designator_scheme = .key }, inner.multiplexedResident());
        try runtime.startAdoptExternal("outer", outer.conn, .dialed, 1, observed.observer());
        try std.testing.expectEqual(error.OutOfMemory, observed.failure.?);
        try std.testing.expectEqual(2, runtime.closing_claims.count());
        try std.testing.expectEqual(0, observed.reservations);
    }
    try std.testing.expectEqual(1, outer.abort_calls);
    try std.testing.expectEqual(1, inner.abort_calls);
}

test "external adoption keeps the setup error when closing the claim fails" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var resident = ExternalAdoptionResident{
        .wake = try net.wake_channel.WakeChannel.open(),
        .close_completes = true,
        .close_failure = .init(error.ProviderContract),
    };
    defer resident.deinit();
    var observed = ObservedOpen{};
    var runtime = try driver.HostRuntime.init(failing.allocator(), threaded.io(), .{}, .ephemeral, observed.steppedOpts());
    defer runtime.deinit();
    const transport = ExternalAdoptionResident.transport;
    _ = try runtime.addResident(.{ .symbol = transport, .designator_scheme = .key }, resident.multiplexedResident());

    failing.fail_index = failing.alloc_index;
    try runtime.startAdoptExternal(transport, resident.conn, .accepted, 41, observed.observer());
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(error.OutOfMemory, observed.failure.?);
    try std.testing.expectEqual(error.ProviderContract, runtime.terminal_failure.?.chain.cause);
    try std.testing.expectEqual(1, resident.close_calls);
    try std.testing.expectEqual(0, observed.reservations);
}

test "external adoption reports every setup allocation failure through the reserved observer" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var resident = ExternalAdoptionResident{
            .wake = try net.wake_channel.WakeChannel.open(),
            .close_completes = true,
        };
        defer resident.wake.deinit();
        var observed = ObservedOpen{};
        var runtime = try driver.HostRuntime.init(failing.allocator(), threaded.io(), .{}, .ephemeral, observed.steppedOpts());
        defer runtime.deinit();
        const transport = ExternalAdoptionResident.transport;
        _ = try runtime.addResident(.{ .symbol = transport, .designator_scheme = .key }, resident.multiplexedResident());

        failing.fail_index = failing.alloc_index + offset;
        const result = runtime.startAdoptExternal(transport, resident.conn, .dialed, 41, observed.observer());
        failing.fail_index = std.math.maxInt(usize);
        try result;
        try std.testing.expectEqual(1, resident.claim_calls);
        if (!failing.has_induced_failure) {
            try std.testing.expect(offset > 0);
            try std.testing.expectEqual(1, runtime.pending_opens.items.len);
            break;
        }
        try std.testing.expectEqual(error.OutOfMemory, observed.failure.?);
        try std.testing.expectEqual(resident.claim_calls, resident.close_calls);
        try std.testing.expectEqual(0, observed.reservations);
        try std.testing.expectEqual(0, runtime.open_admissions);
        try std.testing.expectEqual(0, runtime.pending_opens.items.len);
        try std.testing.expectEqual(0, runtime.resident_wires.count());
    }
}

test "external adoption commits its pending-open owner before immediate EOF" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var resident = ExternalAdoptionResident{
        .wake = try net.wake_channel.WakeChannel.open(),
    };
    defer resident.wake.deinit();

    var observed = ObservedOpen{};
    var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{}, .ephemeral, observed.steppedOpts());
    defer runtime.deinit();
    _ = try runtime.addResident(.{
        .symbol = ExternalAdoptionResident.transport,
        .designator_scheme = .key,
    }, resident.multiplexedResident());

    try runtime.startAdoptExternal(
        ExternalAdoptionResident.transport,
        ExternalAdoptionResident.conn_id,
        .dialed,
        41,
        observed.observer(),
    );

    // The operation outcome and the adopted wire's eventual close each own a
    // publication seat before either transition can commit.
    try std.testing.expectEqual(@as(usize, 2), observed.reservations);
    try std.testing.expectEqual(@as(usize, 0), observed.close_events);
    try std.testing.expect(!observed.did_open);
    try std.testing.expect(observed.failure == null);

    _ = try runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 2), observed.reservations);
    try std.testing.expect(observed.failure == null);
    try std.testing.expectEqual(@as(usize, 1), resident.close_calls);

    resident.close_ready = true;
    _ = try resident.wake.nudge();
    _ = try runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 0), observed.reservations);
    try std.testing.expectEqual(error.ResidentCloseFailed, observed.failure.?);
    try std.testing.expectEqualStrings("ResidentCloseCleanupFailed", observed.failure_detail.?.chain.secondaryName().?);
    try std.testing.expectEqual(@as(u16, 1), observed.failure_detail.?.chain.secondary_count);
    try std.testing.expectEqual(@as(usize, 0), observed.close_events);
    try std.testing.expectEqual(@as(usize, 2), resident.close_calls);
}

test "message resident adoption sizes reads from the transport packet cap" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var resident = ExternalAdoptionResident{
        .wake = try net.wake_channel.WakeChannel.open(),
    };
    defer resident.wake.deinit();

    var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{}, .ephemeral, opts);
    defer runtime.deinit();
    const packet_cap = frame_cap + 2048;
    _ = try runtime.addResident(.{
        .symbol = ExternalAdoptionResident.transport,
        .designator_scheme = .key,
        .wire_framing = .message,
        .max_packet_bytes = packet_cap,
    }, resident.multiplexedResident());

    var observed = ObservedOpen{};
    try runtime.startAdoptExternal(
        ExternalAdoptionResident.transport,
        ExternalAdoptionResident.conn_id,
        .dialed,
        41,
        observed.observer(),
    );

    // A message-framed wire can deliver a whole packet, so one read grows to
    // the packet cap when it adopts one, and the shared scratch holds it.
    try std.testing.expectEqual(packet_cap, runtime.resident_read_bytes);
    try std.testing.expect(runtime.resident_read_scratch.len >= packet_cap);
}
