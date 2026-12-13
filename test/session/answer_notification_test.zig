//! Answer-notification ownership when `op:gc-answers` frees a pipelining name.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;

test "gc-answers notification detachment is allocation atomic and retryable" {
    var reached_success = false;
    var fail_offset: usize = 0;
    while (fail_offset < 16) : (fail_offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        failing.fail_index = std.math.maxInt(usize);
        var s = session.Session.initWith(failing.allocator(), .{
            .captp_version = .v1_0,
            .features = model.FeatureSet.full(),
        });
        defer {
            failing.fail_index = std.math.maxInt(usize);
            s.deinit();
        }

        try s.registerExport(.from(1));
        const answer = model.AnswerName.fromWire(.from(99));
        try s.recordRecv(.{ .deliver = .{
            .target = .{ .near = model.NearRef.object(1) },
            .args = &.{},
            .answer = answer.wire,
        } });
        try s.installInboundResolver(answer, .from(3));
        const target = s.answerTargetNamed(answer).?;

        failing.fail_index = failing.alloc_index + fail_offset;
        if (s.recordRecv(.{ .gc_answer = .{ .positions = &.{99} } })) |_| {
            reached_success = true;
            try std.testing.expect(s.inboundAnswer(.from(99)) == null);
            try std.testing.expect(s.answerPayloadForTarget(target) != null);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(u64, 1), s.inboundAnswer(.from(99)).?.count);
            try std.testing.expectEqual(
                @as(?model.ImportPosition, .from(3)),
                s.resolverForInboundAnswer(answer),
            );
            try std.testing.expectEqual(target, s.answerTargetNamed(answer).?);

            // The refused turn adopted nothing. The identical message succeeds
            // once allocation is available and detaches the exact incarnation.
            failing.fail_index = std.math.maxInt(usize);
            try s.recordRecv(.{ .gc_answer = .{ .positions = &.{99} } });
            try std.testing.expect(s.inboundAnswer(.from(99)) == null);
            try std.testing.expect(s.answerPayloadForTarget(target) != null);
        }
    }
    try std.testing.expect(reached_success);
}

test "duplicate gc-answers positions refuse before decrementing" {
    const allocator = std.testing.allocator;
    var s = session.Session.initWith(allocator, .{
        .captp_version = .v1_0,
        .features = model.FeatureSet.full(),
    });
    defer s.deinit();

    try s.registerExport(.from(1));
    const answer = model.AnswerName.fromWire(.from(99));
    try s.recordRecv(.{ .deliver = .{
        .target = .{ .near = model.NearRef.object(1) },
        .args = &.{},
        .answer = answer.wire,
    } });
    try s.installInboundResolver(answer, .from(3));

    try std.testing.expectError(
        error.GcUnderflow,
        s.recordRecv(.{ .gc_answer = .{ .positions = &.{ 99, 99 } } }),
    );
    try std.testing.expectEqual(@as(u64, 1), s.inboundAnswer(.from(99)).?.count);
    try std.testing.expectEqual(
        @as(?model.ImportPosition, .from(3)),
        s.resolverForInboundAnswer(answer),
    );
}

test "detached answers remain inside the inbound answer budget" {
    const allocator = std.testing.allocator;
    var s = session.Session.initWith(allocator, .{
        .captp_version = .v1_0,
        .features = model.FeatureSet.full(),
        .limits = .{ .max_inbound_answers = 1 },
    });
    defer s.deinit();

    try s.registerExport(.from(1));
    try s.recordRecv(.{ .deliver = .{
        .target = .{ .near = model.NearRef.object(1) },
        .args = &.{},
        .answer = .from(99),
    } });
    try s.installInboundResolver(.fromWire(.from(99)), .from(3));
    try s.recordRecv(.{ .gc_answer = .{ .positions = &.{99} } });

    try std.testing.expectEqual(@as(usize, 1), s.inboundAnswerObligationCount());
    try std.testing.expectError(
        error.InboundAnswerCapExceeded,
        s.recordRecv(.{ .deliver = .{
            .target = .{ .near = model.NearRef.object(1) },
            .args = &.{},
            .answer = .from(100),
        } }),
    );
}

test "answer lifetime keeps a detached notification separate from position reuse" {
    const allocator = std.testing.allocator;
    var s = session.Session.initWith(allocator, .{
        .captp_version = .v1_0,
        .features = model.FeatureSet.full(),
    });
    defer s.deinit();

    try s.registerExport(.from(1));
    const answer = model.AnswerName.fromWire(.from(99));
    const call: model.Message = .{ .deliver = .{
        .target = .{ .near = model.NearRef.object(1) },
        .args = &.{},
        .answer = answer.wire,
    } };
    const release: model.Message = .{ .gc_answer = .{ .positions = &.{99} } };
    try s.recordRecv(call);
    const expired = s.answerTargetNamed(answer).?;
    try s.recordRecv(release);

    try s.recordRecv(call);
    const old_target = s.answerTargetNamed(answer).?;
    const old_settlement = try s.beginAnswerSettlement(old_target);
    defer s.releaseAnswerPayload(old_settlement.payload);

    try s.recordRecv(release);
    try s.recordRecv(call);
    try s.installInboundResolver(answer, .from(3));
    try std.testing.expect(old_target.row_id != s.answerTargetNamed(answer).?.row_id);

    // Only the middle incarnation retained a notification when it was
    // released. The expired target must leave both remaining answers alone.
    try std.testing.expectError(error.InvalidReference, s.beginAnswerSettlement(expired));
    const old_again = try s.beginAnswerSettlement(old_target);
    defer s.releaseAnswerPayload(old_again.payload);
    try std.testing.expectEqual(old_settlement.payload, old_again.payload);
    try std.testing.expect(old_again.payload.resolver_import == null);
    try std.testing.expectEqual(
        @as(?model.ImportPosition, .from(3)),
        s.resolverForInboundAnswer(answer),
    );

    const resolution: model.Resolution = .{ .fulfill = .{ .integer = 1 } };
    const inventory = try s.inventoryResolution(resolution, session.inventory.NoMeter);
    defer inventory.deinit(allocator);
    try s.recordSentResolutionTarget(old_settlement.target, old_settlement.payload, resolution, inventory);
    try std.testing.expectEqual(@as(i64, 1), s.answerPayloadResolution(old_settlement.payload).?.fulfill.integer);
    try std.testing.expectEqual(.pending, s.inboundAnswer(answer.wire).?.status);
    try std.testing.expect(s.peekResolution(answer.wire) == null);

    try s.recordSentResolutionNamed(answer, .{ .fulfill = .{ .integer = 2 } });
    try std.testing.expectEqual(@as(i64, 2), s.peekResolution(answer.wire).?.fulfill.integer);
    try std.testing.expectEqual(@as(i64, 1), s.answerPayloadResolution(old_settlement.payload).?.fulfill.integer);
}
