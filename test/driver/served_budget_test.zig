//! Served's per-ingress turn limits. Exercise batch slicing and an exhausted
//! feed retry by reading the latest settled counter after each slice.
const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const actors = glowcap.actors;
const driver = glowcap.driver;
const capture = @import("../support/capture.zig");
const support_actors = @import("../support/actors.zig");

const Counter = support_actors.Counter;

fn queueHits(vat: *actors.Vat, counter: actors.Ref, queued: usize, hits: *i64) !void {
    for (0..queued) |_| {
        const vow = try vat.send(counter, .{ .verb = "hit" });
        try vat.on(vow, .{ .ctx = hits, .func = capture.captureInt });
    }
}

fn checkBatch(served: *driver.Served, vat: *actors.Vat, queued: usize, budget: usize) !usize {
    if (queued > budget)
        try std.testing.expectError(error.LocalTurnLimitExceeded, served.drivePostBatch(vat, budget))
    else
        try served.drivePostBatch(vat, budget);
    return queued -| budget;
}

test "post-batch turn budgets leave the same residual across slices" {
    const allocator = std.testing.allocator;
    var pair = try engine.pairing.paired(allocator);
    defer pair.deinit();
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();
    var served = driver.Served.over(allocator, &pair.p1);
    defer served.deinit(&vat);

    // The turn-budget law covers all budget splits. Observe real commits
    // across zero, partial, and exact budgets on the same nonempty batch.
    try served.drivePostBatch(&vat, 0);
    const counter = try vat.spawn(Counter, .{});
    var hits: i64 = 0;
    const queued = 4;
    try queueHits(&vat, counter, queued, &hits);
    var remaining: usize = queued;
    for ([_]usize{ 0, 1, 2, 1 }) |budget| {
        remaining = try checkBatch(&served, &vat, remaining, budget);
        try std.testing.expectEqual(@as(i64, @intCast(queued - remaining)), hits);
    }
    try served.drivePostBatch(&vat, std.math.maxInt(usize));
    try std.testing.expectEqual(@as(i64, queued), hits);
    try queueHits(&vat, counter, 1, &hits);
    try served.drivePostBatch(&vat, 2);
    try std.testing.expectEqual(@as(i64, queued + 1), hits);
}

test "retrying an exhausted fed turn budget consumes no more turns" {
    const allocator = std.testing.allocator;
    var pair = try engine.pairing.paired(allocator);
    defer pair.deinit();
    var vat = actors.Vat.init(allocator);
    defer vat.deinit();
    var served = driver.Served.over(allocator, &pair.p1);
    defer served.deinit(&vat);

    for ([_]usize{ 0, 2 }) |limit| {
        served.local_turn_budget = limit;
        served.budgeted_local_turns = null;
        const counter = try vat.spawn(Counter, .{});
        const queued = limit + 2;
        var hits: i64 = 0;
        try queueHits(&vat, counter, queued, &hits);
        for (0..limit -| 1) |_| try std.testing.expectEqual(.more_pending, try served.driveFedBudgeted(&vat));
        for (0..2) |_| {
            try std.testing.expectError(error.LocalTurnLimitExceeded, served.driveFedBudgeted(&vat));
            try std.testing.expectEqual(@as(i64, @intCast(limit)), hits);
        }
        try served.drivePostBatch(&vat, queued - limit);
        try std.testing.expectEqual(@as(i64, @intCast(queued)), hits);
    }
}
