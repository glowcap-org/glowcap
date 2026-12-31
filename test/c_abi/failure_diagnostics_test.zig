const std = @import("std");
const testing = std.testing;
const diagnostics = @import("c_abi_shared").failure_diagnostics;
const shared = @import("c_abi_shared");
const foundation = @import("glowcap").foundation;
const c = @import("c_abi");

fn cBytes(ptr: ?[*]const u8, len: usize) []const u8 {
    return if (ptr) |p| p[0..len] else &.{};
}

fn providerResult(cause: anyerror) i32 {
    return switch (cause) {
        error.CleanupDenied => shared.GLOWCAP_ERR_CLOSED,
        else => shared.GLOWCAP_ERR_IO,
    };
}

test "provider failure projection preserves one neutral chain exactly" {
    var failure = foundation.FailureChain.initNamed(error.ProviderProxy, "ProviderRefusedByName");
    failure.noteChain(.initNamed(error.CleanupDenied, "SocketUnlinkRefused"));
    failure.note(error.LaterCleanup);

    var report = shared.transport_provider.emptyProviderFailure();
    try testing.expectEqual(
        shared.GLOWCAP_ERR_IO,
        shared.transport_provider.failProviderChain(
            &report,
            shared.GLOWCAP_ERR_IO,
            failure,
            providerResult,
        ),
    );
    try testing.expectEqual(shared.GLOWCAP_ERR_IO, report.result);
    try testing.expectEqualStrings("ProviderRefusedByName", cBytes(report.primary_name, report.primary_name_len));
    try testing.expectEqual(shared.GLOWCAP_ERR_CLOSED, report.secondary_result);
    try testing.expectEqualStrings("SocketUnlinkRefused", cBytes(report.secondary_name, report.secondary_name_len));
    try testing.expectEqual(@as(u32, 2), report.secondary_count);

    shared.lastErrorClear();
    shared.setLastErrorChain("provider release", failure);
    var message: [256]u8 = undefined;
    const len = shared.lastErrorRead(&message, message.len);
    try testing.expectEqualStrings(
        "provider release: ProviderRefusedByName; cleanup: SocketUnlinkRefused (2 secondary failures)",
        message[0..len],
    );
}

test "Context lifecycle identities are stable nonzero and do not wrap" {
    var context: ?*c.GlowcapContext = null;
    try testing.expectEqual(c.GLOWCAP_OK, c.glowcap_context_new(&context));
    defer c.glowcap_context_release(context);

    var first: u64 = 0;
    var second: u64 = 0;
    try testing.expectEqual(c.GLOWCAP_OK, c.glowcap_context_allocate_lifecycle_id(context, &first));
    try testing.expectEqual(c.GLOWCAP_OK, c.glowcap_context_allocate_lifecycle_id(context, &second));
    try testing.expectEqual(@as(u64, 1), first);
    try testing.expectEqual(@as(u64, 2), second);
    try testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, c.glowcap_context_allocate_lifecycle_id(context, null));

    var ids = shared.LifecycleIds.init();
    ids.value.store(std.math.maxInt(u64), .monotonic);
    try testing.expectError(error.IdentifierExhausted, ids.allocate());
}

test "failure diagnostics preserve typed cause identity and claim once" {
    var journal = try diagnostics.Journal.init(testing.allocator, 2, 256);
    defer journal.deinit(testing.allocator);
    journal.record(.{
        .layer = .transport,
        .operation = "listener.close",
        .scope_kind = .listener,
        .scope_id = 31,
        .operation_id = 47,
        .primary_result = c.GLOWCAP_ERR_IO,
        .primary_name = "CloseFailed",
        .primary_message = "socket refused shutdown",
        .secondary_result = c.GLOWCAP_ERR_INTERNAL,
        .secondary_name = "ReleaseFailed",
        .secondary_message = "descriptor remained live",
        .secondary_count = 2,
    });

    var payload: [256]u8 = undefined;
    var event: diagnostics.Claim = undefined;
    var required: usize = undefined;
    try testing.expect(try journal.pop(&event, &payload, &required));
    try testing.expectEqual(@as(usize, 85), required);
    try testing.expectEqual(@as(u64, 1), event.sequence);
    try testing.expectEqual(diagnostics.Layer.transport, event.layer);
    try testing.expectEqual(diagnostics.ScopeKind.listener, event.scope_kind);
    try testing.expectEqual(@as(u64, 31), event.scope_id);
    try testing.expectEqual(@as(u64, 47), event.operation_id);
    try testing.expectEqual(c.GLOWCAP_ERR_IO, event.primary_result);
    try testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, event.secondary_result);
    try testing.expectEqual(@as(u32, 2), event.secondary_count);
    try testing.expectEqualStrings("listener.close", event.operation);
    try testing.expectEqualStrings("CloseFailed", event.primary_name);
    try testing.expectEqualStrings("socket refused shutdown", event.primary_message);
    try testing.expectEqualStrings("ReleaseFailed", event.secondary_name);
    try testing.expectEqualStrings("descriptor remained live", event.secondary_message);
    try testing.expect(!try journal.pop(&event, &payload, &required));
}

test "failure diagnostics expose saturation before the surviving prefix" {
    var journal = try diagnostics.Journal.init(testing.allocator, 2, 64);
    defer journal.deinit(testing.allocator);
    for (1..5) |id| journal.record(.{
        .layer = .binding,
        .operation = "finalizer",
        .scope_kind = .operation,
        .scope_id = id,
        .primary_name = "ReleaseFailed",
    });

    var payload: [64]u8 = undefined;
    var event: diagnostics.Claim = undefined;
    var required: usize = undefined;
    try testing.expect(try journal.pop(&event, &payload, &required));
    try testing.expectEqual(@as(u64, 3), event.sequence);
    try testing.expectEqual(@as(u64, 2), event.dropped_before);
    try testing.expectEqual(@as(u64, 3), event.scope_id);
    try testing.expect(try journal.pop(&event, &payload, &required));
    try testing.expectEqual(@as(u64, 4), event.sequence);
    try testing.expectEqual(@as(u64, 0), event.dropped_before);
}

test "one-slot failure diagnostics retain the entire saturation gap" {
    var journal = try diagnostics.Journal.init(testing.allocator, 1, 32);
    defer journal.deinit(testing.allocator);
    for (1..5) |id| journal.record(.{
        .layer = .binding,
        .operation = "finalizer",
        .scope_kind = .operation,
        .scope_id = id,
        .primary_name = "ReleaseFailed",
    });

    var payload: [32]u8 = undefined;
    var event: diagnostics.Claim = undefined;
    var required: usize = undefined;
    try testing.expect(try journal.pop(&event, &payload, &required));
    try testing.expectEqual(@as(u64, 4), event.sequence);
    try testing.expectEqual(@as(u64, 3), event.dropped_before);
    try testing.expectEqual(@as(u64, 4), event.scope_id);
}

test "failure diagnostics refuse a short claim without consuming" {
    var journal = try diagnostics.Journal.init(testing.allocator, 1, 32);
    defer journal.deinit(testing.allocator);
    journal.record(.{
        .layer = .application_observer,
        .operation = "trace.sink",
        .scope_kind = .process,
        .primary_name = "CallbackFailed",
    });
    var short: [1]u8 = undefined;
    var event: diagnostics.Claim = undefined;
    var required: usize = undefined;
    try testing.expectError(error.BufferTooSmall, journal.pop(&event, &short, &required));
    try testing.expect(required > short.len);
    var payload: [32]u8 = undefined;
    try testing.expect(try journal.pop(&event, &payload, &required));
    try testing.expectEqual(@as(u64, 1), event.sequence);
}

test "failure diagnostics keep the longest whole UTF-8 prefix of each field in ABI order" {
    const input: diagnostics.Input = .{
        .layer = .binding,
        .scope_kind = .context,
        .operation = "abécd",
        .primary_name = "Fail",
        .primary_message = "猫!",
        .secondary_name = "𐐀",
        .secondary_message = "end",
    };
    const fields = .{
        .{ "operation", c.GLOWCAP_FAILURE_TRUNCATED_OPERATION },
        .{ "primary_name", c.GLOWCAP_FAILURE_TRUNCATED_PRIMARY_NAME },
        .{ "primary_message", c.GLOWCAP_FAILURE_TRUNCATED_PRIMARY_MESSAGE },
        .{ "secondary_name", c.GLOWCAP_FAILURE_TRUNCATED_SECONDARY_NAME },
        .{ "secondary_message", c.GLOWCAP_FAILURE_TRUNCATED_SECONDARY_MESSAGE },
    };
    var payload: [32]u8 = undefined;
    for (1..payload.len + 1) |capacity| {
        var journal = try diagnostics.Journal.init(testing.allocator, 1, capacity);
        defer journal.deinit(testing.allocator);
        journal.record(input);
        var claim: diagnostics.Claim = undefined;
        var required: usize = undefined;
        try testing.expect(try journal.pop(&claim, &payload, &required));
        const event = diagnostics.eventFromClaim(claim);

        var used: usize = 0;
        var flags: u32 = 0;
        inline for (fields) |pair| {
            const name, const flag = pair;
            const bytes = @field(input, name);
            var n = @min(bytes.len, capacity - used);
            while (!std.unicode.utf8ValidateSlice(bytes[0..n])) n -= 1;
            if (n < bytes.len) flags |= flag;
            try testing.expectEqual(n, @field(event, name ++ "_len"));
            const ptr = @field(event, name);
            try testing.expectEqual(n == 0, ptr == null);
            try testing.expectEqualStrings(bytes[0..n], cBytes(ptr, n));
            used += n;
        }
        try testing.expectEqual(used, required);
        try testing.expectEqual(flags, event.flags);
    }
}

test "C Context rejects non-UTF-8 diagnostic text" {
    var context: ?*c.GlowcapContext = null;
    try testing.expectEqual(c.GLOWCAP_OK, c.glowcap_context_new(&context));
    defer c.glowcap_context_release(context);

    const invalid = [_]u8{0xff};
    const primary_name = "Cause";
    const report = c.GlowcapFailureReport{
        .abi_version = c.GLOWCAP_FAILURE_EVENT_ABI_VERSION,
        .struct_size = @sizeOf(c.GlowcapFailureReport),
        .layer = c.GLOWCAP_FAILURE_LAYER_BINDING,
        .scope_kind = c.GLOWCAP_FAILURE_SCOPE_CONTEXT,
        .scope_id = 0,
        .operation_id = 0,
        .primary_result = c.GLOWCAP_ERR_INTERNAL,
        .secondary_result = 0,
        .secondary_count = 0,
        .operation = invalid[0..].ptr,
        .operation_len = invalid.len,
        .primary_name = primary_name.ptr,
        .primary_name_len = primary_name.len,
        .primary_message = null,
        .primary_message_len = 0,
        .secondary_name = null,
        .secondary_name_len = 0,
        .secondary_message = null,
        .secondary_message_len = 0,
    };
    try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));
}

test "C Context reports and atomically claims the cross-language failure vector" {
    var context: ?*c.GlowcapContext = null;
    try testing.expectEqual(c.GLOWCAP_OK, c.glowcap_context_new(&context));
    defer c.glowcap_context_release(context);

    const operation = "listener.close";
    const primary_name = "CloseFailed";
    const primary_message = "socket refused shutdown";
    const secondary_name = "ReleaseFailed";
    const secondary_message = "descriptor remained live";
    var report = c.GlowcapFailureReport{
        .abi_version = c.GLOWCAP_FAILURE_EVENT_ABI_VERSION,
        .struct_size = @sizeOf(c.GlowcapFailureReport),
        .layer = c.GLOWCAP_FAILURE_LAYER_TRANSPORT,
        .scope_kind = c.GLOWCAP_FAILURE_SCOPE_LISTENER,
        .scope_id = 31,
        .operation_id = 47,
        .primary_result = c.GLOWCAP_ERR_IO,
        .secondary_result = c.GLOWCAP_ERR_INTERNAL,
        .secondary_count = 2,
        .operation = operation.ptr,
        .operation_len = operation.len,
        .primary_name = primary_name.ptr,
        .primary_name_len = primary_name.len,
        .primary_message = primary_message.ptr,
        .primary_message_len = primary_message.len,
        .secondary_name = secondary_name.ptr,
        .secondary_name_len = secondary_name.len,
        .secondary_message = secondary_message.ptr,
        .secondary_message_len = secondary_message.len,
    };
    try testing.expectEqual(c.GLOWCAP_OK, c.glowcap_context_report_failure(context, &report));

    var event: c.GlowcapFailureEvent = undefined;
    var required: usize = 0;
    try testing.expectEqual(
        c.GLOWCAP_ERR_BUFFER_TOO_SMALL,
        c.glowcap_context_next_failure(context, &event, null, 0, &required),
    );
    try testing.expect(required > 0);
    var payload: [128]u8 = undefined;
    try testing.expect(required <= payload.len);
    try testing.expectEqual(
        c.GLOWCAP_OK,
        c.glowcap_context_next_failure(context, &event, &payload, payload.len, &required),
    );
    try testing.expectEqual(c.GLOWCAP_FAILURE_EVENT_ABI_VERSION, event.abi_version);
    try testing.expectEqual(@as(u64, 1), event.sequence);
    try testing.expectEqual(c.GLOWCAP_FAILURE_LAYER_TRANSPORT, event.layer);
    try testing.expectEqual(c.GLOWCAP_FAILURE_SCOPE_LISTENER, event.scope_kind);
    try testing.expectEqual(@as(u64, 31), event.scope_id);
    try testing.expectEqual(@as(u64, 47), event.operation_id);
    try testing.expectEqual(c.GLOWCAP_ERR_IO, event.primary_result);
    try testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, event.secondary_result);
    try testing.expectEqual(@as(u32, 2), event.secondary_count);
    try testing.expectEqualStrings(operation, cBytes(event.operation, event.operation_len));
    try testing.expectEqualStrings(primary_name, cBytes(event.primary_name, event.primary_name_len));
    try testing.expectEqualStrings(primary_message, cBytes(event.primary_message, event.primary_message_len));
    try testing.expectEqualStrings(secondary_name, cBytes(event.secondary_name, event.secondary_name_len));
    try testing.expectEqualStrings(secondary_message, cBytes(event.secondary_message, event.secondary_message_len));
    try testing.expectEqual(
        c.GLOWCAP_ERR_WOULD_BLOCK,
        c.glowcap_context_next_failure(context, &event, &payload, payload.len, &required),
    );
    try testing.expectEqual(@as(usize, 0), required);

    for ([_]u32{ c.GLOWCAP_FAILURE_LAYER_APPLICATION_OBSERVER + 1, std.math.maxInt(u32) }) |invalid| {
        report.layer = invalid;
        try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));
    }
    report.layer = c.GLOWCAP_FAILURE_LAYER_TRANSPORT;
    for ([_]u32{ c.GLOWCAP_FAILURE_SCOPE_OPERATION + 1, std.math.maxInt(u32) }) |invalid| {
        report.scope_kind = invalid;
        try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));
    }
    report.scope_kind = c.GLOWCAP_FAILURE_SCOPE_LISTENER;

    report.abi_version += 1;
    try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));

    report.abi_version -= 1;
    report.primary_result = -99;
    try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));

    report.primary_result = c.GLOWCAP_OK;
    report.primary_name_len = 0;
    try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));

    report.primary_result = c.GLOWCAP_ERR_INTERNAL;
    report.primary_name_len = primary_name.len;
    report.secondary_count = 0;
    try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));

    report.secondary_result = c.GLOWCAP_OK;
    report.secondary_name_len = 0;
    report.secondary_count = 1;
    try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));

    report.secondary_result = c.GLOWCAP_ERR_IO;
    try testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, c.glowcap_context_report_failure(context, &report));
}

test "release ownership preserves error codes on both sides of commit" {
    const ReleaseResult = shared.ReleaseResult;
    const success = ReleaseResult.fromRaw(ReleaseResult.consumed(shared.GLOWCAP_OK).raw());
    try testing.expectEqual(.consumed, success.ownership);
    try testing.expectEqual(shared.GLOWCAP_OK, success.code());
    for ([_]i32{ -1, shared.GLOWCAP_ERR_INVALID_ARGUMENT, shared.GLOWCAP_ERR_WOULD_BLOCK, shared.GLOWCAP_ERR_IO, -std.math.maxInt(i32) }) |code| {
        const refused = ReleaseResult.fromRaw(ReleaseResult.retained(code).raw());
        const consumed = ReleaseResult.fromRaw(ReleaseResult.consumed(code).raw());
        try testing.expectEqual(.retained, refused.ownership);
        try testing.expectEqual(.consumed, consumed.ownership);
        try testing.expectEqual(code, refused.raw());
        try testing.expectEqual(code, refused.code());
        try testing.expectEqual(code, consumed.code());
    }
}
