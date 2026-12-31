//! A collection schedule never spins, never loses a trace to an outside write, and tries again once the store has moved.
//!
//! The walk drives one schedule through every sequence of `depth` events
//! over a small model of the store: commits that leave more or fewer record
//! bytes, a write refused for room, and each way a due step can end. Each
//! rule was checked by breaking it and seeing the walk fail: a step restored
//! whenever the bytes fell, a refused smallest step tried again with nothing
//! moved, a failed step that waited on nothing, and a refused write that left
//! such a step waiting. The walk does not reach
//! a store reopened in the middle of a cycle.
const std = @import("std");
const Schedule = @import("fixture.zig").core.Schedule;

const work = 4;
const depth = 9;

const history = @import("schedule_history.zig");
const Event = history.Event;
const Model = history.Model;

fn walk(model: Model, left: usize, reached: *[std.enums.values(Event).len]usize) !void {
    if (left == 0) return;
    for (std.enums.values(Event)) |event| {
        var next = model;
        if (!try next.apply(event)) continue;
        reached[@backingInt(event)] += 1;
        try walk(next, left - 1, reached);
    }
}

test "a collection schedule keeps its rules through every short history" {
    const start: Model = .{ .plan = undefined };
    var reached: [std.enums.values(Event).len]usize = @splat(0);
    for ([_]u64{ 1, 3 }) |growth| {
        var model = start;
        model.plan = try .init(model.now.record_bytes, growth, work, model.now);
        try walk(model, depth, &reached);
    }
    for (reached) |count| try std.testing.expect(count != 0);
}

test "a collection schedule refuses limits it cannot keep" {
    const now = (Model{ .plan = undefined }).now;
    try std.testing.expectError(error.InvalidLimits, Schedule.init(now.record_bytes + 1, 1, 1, now));
    try std.testing.expectError(error.InvalidLimits, Schedule.init(0, 0, 1, now));
    try std.testing.expectError(error.InvalidLimits, Schedule.init(0, 1, 0, now));
}

test "a store near full traces once until a record could be unreachable" {
    var now: Schedule.Facts = .{ .revision = 1, .record_bytes = 8, .refused_for_room = 0, .near_full = true, .could_orphan = 3, .running = false, .traces = true };
    var plan = Schedule.forRoom(work, now);
    try std.testing.expect(plan.due(now));
    plan.began(now, plan.nextStep(now));
    now.revision += 1;
    plan.finishedStep(now);
    // Still near full and refusing writes, with every record in use.
    now.refused_for_room += 1;
    try std.testing.expect(!plan.due(now));
    now.could_orphan += 1;
    try std.testing.expect(plan.due(now));
}

test "a near full store whose cycles free nothing waits twice as long for each" {
    var now: Schedule.Facts = .{ .revision = 1, .record_bytes = 8, .refused_for_room = 0, .near_full = true, .could_orphan = 0, .running = false, .traces = true };
    var plan = Schedule.forRoom(work, now);
    var wait: u64 = 1;
    for (0..Schedule.most_fruitless + 2) |_| {
        try std.testing.expect(plan.due(now));
        plan.began(now, plan.nextStep(now));
        now.revision += 1;
        plan.finishedStep(now);
        wait = @min(wait * 2, 1 << Schedule.most_fruitless);
        // Every commit adds a record and none is let go.
        now.could_orphan += wait - 1;
        try std.testing.expect(!plan.due(now));
        now.could_orphan += 1;
    }
    // A write refused for room does not wait.
    try std.testing.expect(plan.due(now));
    plan.began(now, plan.nextStep(now));
    plan.finishedStep(now);
    now.could_orphan += 1;
    try std.testing.expect(!plan.due(now));
    now.refused_for_room += 1;
    try std.testing.expect(plan.due(now));
    // A cycle that frees a record is followed at the next event.
    plan.began(now, plan.nextStep(now));
    now.reclaimed = 1;
    plan.finishedStep(now);
    try std.testing.expect(!plan.due(now));
    now.could_orphan += 1;
    try std.testing.expect(plan.due(now));
}
