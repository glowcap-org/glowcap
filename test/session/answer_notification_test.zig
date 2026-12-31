//! Answer-notification ownership when `op:gc-answers` frees a pipelining name.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;

// A batch on either side of the eight inline rows. Each resolver names a
// different import so a transfer to the wrong detached answer is visible.
const batch_size = 10;

fn installBatch(s: *session.Session, positions: []u64, targets: []session.AnswerTarget) !void {
    try s.registerExport(.from(100));
    for (positions, targets, 1..) |*position, *target, id| {
        position.* = id;
        const name = model.AnswerName.fromWire(.from(id));
        try s.recordRecv(.{ .deliver = .{
            .target = .{ .near = model.NearRef.object(100) },
            .args = &.{},
            .answer = name.wire,
        } });
        try s.installInboundResolver(name, .from(id));
        target.* = s.answerTargetNamed(name).?;
    }
}

fn expectAttached(s: *session.Session, targets: []const session.AnswerTarget) !void {
    for (targets, 1..) |target, id| {
        try std.testing.expectEqual(target, s.answerTargetNamed(target.name).?);
        try std.testing.expectEqual(1, s.inboundAnswer(target.name.wire).?.count);
        try std.testing.expectEqual(model.ImportPosition.from(id), s.resolverForInboundAnswer(target.name).?);
        try std.testing.expect(s.answerPayloadForTarget(target) == null);
    }
}

test "gc-answers notification detachment is allocation atomic and retryable" {
    for ([_]usize{ 1, batch_size }) |count| {
        var fail_offset: usize = 0;
        while (true) : (fail_offset += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var s = session.Session.initWith(failing.allocator(), .{ .captp_version = .v1_0, .features = .full() });
            defer s.deinit();
            var targets: [batch_size]session.AnswerTarget = undefined;
            var positions: [batch_size]u64 = undefined;
            try installBatch(&s, positions[0..count], targets[0..count]);
            const release: model.Message = .{ .gc_answer = .{ .positions = positions[0..count] } };

            failing.fail_index = failing.alloc_index + fail_offset;
            var refused = false;
            s.recordRecv(release) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try expectAttached(&s, targets[0..count]);
                refused = true;
                failing.fail_index = std.math.maxInt(usize);
                try s.recordRecv(release);
            };
            for (targets[0..count], 1..) |target, id| {
                try std.testing.expect(s.answerTargetNamed(target.name) == null);
                try std.testing.expectEqual(model.ImportPosition.from(id), s.answerPayloadForTarget(target).?.resolver_import.?);
            }
            if (!refused) break;
        }
    }
}

// Witness the answer batch laws on both receive paths. The offending
// position can repeat any earlier one, including across a spill.
test "gc-answers rejects a duplicate anywhere before detaching any resolver" {
    var s = session.Session.initWith(std.testing.allocator, .{ .captp_version = .v1_0, .features = .full() });
    defer s.deinit();
    var targets: [batch_size]session.AnswerTarget = undefined;
    var positions: [batch_size + 1]u64 = undefined;
    try installBatch(&s, positions[0..batch_size], &targets);
    for (1..positions.len) |count| {
        for (0..count) |repeat| {
            positions[count] = positions[repeat];
            const release: model.Message = .{ .gc_answer = .{ .positions = positions[0 .. count + 1] } };
            try std.testing.expectError(error.GcUnderflow, s.recordRecv(release));
            try std.testing.expectError(error.GcUnderflow, s.recordRecvView(model.view.Body.fromOwned(&release)));
        }
        positions[count] = count + 1;
    }
    try expectAttached(&s, &targets);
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
