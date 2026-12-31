//! Worked cases of the pressure limiter at marks a reader can follow. The
//! walk in `limiter_test.zig` covers every small state, and the sweep in
//! `limiter_range_test.zig` covers both ends of a `u64`.

const std = @import("std");
const pressure = @import("glowcap").foundation.pressure;
const Answer = pressure.Answer;
const Limiter = pressure.Limiter;
const Marks = pressure.Marks;
const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;
const holding = @import("holding.zig").holding;

test "marks out of order are refused" {
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(0, 6, 7, 8));
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(7, 6, 7, 8));
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(4, 8, 7, 8));
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(4, 6, 9, 8));
    // New work needs a band to land in.
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(6, 6, 7, 8));
    _ = try Marks.init(1, 2, 2, 2);
}

fn sample() !Limiter {
    return .init(try .init(60, 80, 90, 100));
}

test "new work crosses the soft limit once and waits until kept bytes are below it" {
    var limiter = try sample();
    for (0..8) |_| try expectEqual(Answer.yes, limiter.admit(.new, 7));
    try expect(!limiter.refusing());
    // The request that crosses lands in the band.
    try expectEqual(Answer.yes, limiter.admit(.new, 7));
    try expectEqual(@as(u64, 63), limiter.kept);
    try expectEqual(Answer{ .wait = 4 }, limiter.admit(.new, 1));
    try expectEqual(Answer.yes, limiter.admit(.grow, 17));
    try expectEqual(Answer{ .wait = 1 }, limiter.admit(.grow, 1));
    limiter.release(20);
    try expectEqual(Answer{ .wait = 1 }, limiter.admit(.new, 1));
    limiter.release(1);
    try expectEqual(Answer.yes, limiter.admit(.new, 1));
}

test "new work the size of the band always fits from below the soft limit" {
    var limiter = try sample();
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 19));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(@as(u64, 79), limiter.kept);
    try expectEqual(Answer.never, limiter.admit(.grow, 81));
    try expectEqual(Answer.never, limiter.admit(.remove, 91));
    try expectEqual(Answer.never, limiter.admitCollecting(11));
    try expectEqual(Answer.never, limiter.admitCollecting(std.math.maxInt(u64)));
}

test "a collection has its own room and delays nothing" {
    var limiter = try sample();
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 19));
    try expectEqual(Answer.yes, limiter.admitCollecting(10));
    // New and started work have the whole band.
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.grow, 1));
    try expect(limiter.refusing());
    try expectEqual(Answer{ .wait = 1 }, limiter.admitCollecting(1));
    limiter.releaseCollecting(10);
    try expectEqual(@as(u64, 80), limiter.total());
}

test "work that removes data cannot use up a collection's room" {
    var limiter = try sample();
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    for (0..3) |_| try expectEqual(Answer.yes, limiter.admit(.grow, 20));
    try expectEqual(Answer.yes, limiter.admit(.remove, 10));
    try expectEqual(Answer{ .wait = 1 }, limiter.admit(.remove, 1));
    try expectEqual(Answer.yes, limiter.admitCollecting(10));
    try expectEqual(@as(u64, 100), limiter.total());
    // The collection frees what removal left behind and its own bytes.
    limiter.release(30);
    limiter.releaseCollecting(10);
    try expectEqual(Answer.yes, limiter.admit(.remove, 1));
}

test "a store that opens above the hard limit keeps room to remove" {
    // Live data above the hard limit sits in the room removals use. This
    // store removes at most five bytes at once and collects with seven, so
    // its limit for removals is 93: what it keeps and one removal.
    var short = try holding(try .init(60, 80, 90, 100), 88);
    try expectEqual(Answer{ .wait = 3 }, short.admit(.remove, 5));
    var limiter = try holding(try .init(60, 80, 93, 100), 88);
    try expectEqual(Answer.yes, limiter.admit(.remove, 5));
    try expectEqual(Answer.yes, limiter.admitCollecting(7));
}

test "a store that keeps more than its limit opens with the limit raised" {
    const marks = try Marks.init(60, 80, 90, 100);
    try std.testing.expectError(error.KeptAboveRemoveLimit, holding(marks, 95));
    // The limit is raised by the largest removal too, so a store whose data
    // is all live can still delete, and a collection has the rest.
    var limiter = try holding(try .init(60, 80, 96, 100), 95);
    try expectEqual(Answer.yes, limiter.admit(.remove, 1));
    try expectEqual(Answer.yes, limiter.admitCollecting(4));
    limiter.release(11);
    limiter.releaseCollecting(4);
    try limiter.setMarks(marks);
    try expect(limiter.refusing());
    try expectEqual(Answer.yes, limiter.admitCollecting(10));
    try expectEqual(Answer.yes, limiter.admit(.remove, 5));
}

test "work admitted under a lower ceiling stops there and a refusal counts nothing" {
    var limiter = try sample();
    try expectEqual(Answer.yes, limiter.admitUnder(.remove, 70, 85));
    try expectEqual(Answer{ .wait = 5 }, limiter.admitUnder(.remove, 20, 85));
    try expectEqual(Answer.never, limiter.admitUnder(.remove, 86, 85));
    try expectEqual(70, limiter.kept);
    try expectEqual(Answer.yes, limiter.admitUnder(.remove, 15, 85));
    // The purpose's own ceiling still holds under a higher one.
    try expectEqual(Answer{ .wait = 5 }, limiter.admitUnder(.remove, 10, 200));
    // Nothing fits anywhere, as it does for `admit`.
    try expectEqual(Answer.yes, limiter.admit(.remove, 5));
    try expectEqual(Answer.yes, limiter.admitUnder(.remove, 0, 85));
    try expectEqual(90, limiter.kept);
}

test "a recount takes the marks and the measure and keeps what a collection borrowed" {
    var limiter = try sample();
    try expectEqual(Answer.yes, limiter.admit(.new, 30));
    try expectEqual(Answer.yes, limiter.admitCollecting(6));
    try limiter.recount(try .init(60, 80, 95, 105), 95);
    try expectEqual(95, limiter.kept);
    try expectEqual(6, limiter.collecting);
    try expect(limiter.refusing());
    // A refusal changes nothing.
    try std.testing.expectError(error.KeptAboveRemoveLimit, limiter.recount(try .init(60, 80, 90, 100), 91));
    try std.testing.expectError(error.MarksBelowUse, limiter.recount(try .init(60, 80, 95, 100), 10));
    try expectEqual(95, limiter.kept);
    try expectEqual(105, limiter.marks.capacity);
    try limiter.recount(try .init(60, 80, 90, 100), 59);
    try expect(!limiter.refusing());
}
