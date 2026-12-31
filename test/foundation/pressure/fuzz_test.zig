//! Keep the range sweep's wider arithmetic as the oracle across long
//! histories. The seeds caught an extra byte of collection credit and
//! a heap refusal that forgot the outstanding request.
//! These are single-owner histories. Thread handoff has its own tests.
const std = @import("std");
const pressure = @import("glowcap").foundation.pressure;
const corpus = @import("../../support/corpus_seeds.zig");
const Model = @import("limiter_model.zig").Model;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const limiter_regression_seeds = [_][]const u8{};

test "fuzz: pressure marks and loans agree with wider arithmetic" {
    const cases = [_][]const u8{
        corpus.seed(&.{ 0, 10, 1, 8, 2, 2, 3, 9, 4, 15, 5, 4, 6, 1, 7, 9 }),
        corpus.seed(&.{ 1, 255, 3, 255, 7, 255, 2, 254, 6, 0, 0, 128 }),
    };
    try std.testing.fuzz({}, limiterOne, .{ .corpus = (cases ++ limiter_regression_seeds)[0..] });
}

fn limiterOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var storage: [192]u8 = undefined;
    const input = storage[0..smith.slice(&storage)];
    const start = try pressure.Marks.init(10, 18, 22, 30);
    var limiter = pressure.Limiter.init(start);
    var wide = Model.of(start);
    var rows = std.mem.window(u8, input, 2, 2);
    while (rows.next()) |row| {
        if (row.len < 2) break;
        const n: u64 = if (row[1] < 240) row[1] else std.math.maxInt(u64) - @as(u64, 255 - row[1]);
        switch (row[0] & 7) {
            0...2 => |p| {
                const purpose = ([_]pressure.Purpose{ .new, .grow, .remove })[p];
                const cap = row[0] >> 3;
                if (cap == 0) {
                    try equal(wide.admit(purpose, n), limiter.admit(purpose, n));
                } else try equal(wide.admitUnder(purpose, n, cap), limiter.admitUnder(purpose, n, cap));
            },
            3 => try equal(wide.admitCollecting(n), limiter.admitCollecting(n)),
            4 => {
                const amount = @min(n, limiter.kept);
                limiter.release(amount);
                wide.kept -= amount;
            },
            5 => {
                const amount = @min(n, limiter.collecting);
                limiter.releaseCollecting(amount);
                wide.collecting -= amount;
            },
            6, 7 => {
                const soft: u64 = 1 + (row[0] >> 3);
                const hard = @max(soft + 1, n -| 16);
                const marks = try pressure.Marks.init(soft, hard, hard + 8, hard + 16);
                var proposed = wide;
                const changing_count = row[0] & 1 != 0;
                const kept = if (changing_count) n else limiter.kept;
                proposed.kept = kept;
                if (proposed.setMarks(marks)) {
                    if (changing_count) try limiter.recount(marks, kept) else try limiter.setMarks(marks);
                    wide = proposed;
                } else if (!changing_count) {
                    try std.testing.expectError(error.MarksBelowUse, limiter.setMarks(marks));
                } else {
                    const why = if (kept > marks.remove_limit) error.KeptAboveRemoveLimit else error.MarksBelowUse;
                    try std.testing.expectError(why, limiter.recount(marks, kept));
                }
            },
            else => unreachable,
        }
        try wide.agrees(limiter);
    }
}

const heap_regression_seeds = [_][]const u8{};

test "fuzz: pressure heap placement and charges survive mixed operations" {
    const cases = [_][]const u8{
        // Interleave two allocations, a resize, a free and a pair probe.
        corpus.seed(&.{ 0, 1, 1, 63, 16, 121, 9, 0, 32, 127, 48, 8, 56, 0 }),
        corpus.seed(&.{ 0, 255, 8, 16, 0, 32, 88, 255, 57, 1, 41, 3, 64, 64 }),
    };
    try std.testing.fuzz({}, @import("heap_history.zig").run, .{ .corpus = (cases ++ heap_regression_seeds)[0..] });
}
