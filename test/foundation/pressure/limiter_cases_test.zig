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

test "marks out of order are refused" {
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(4, 4, 6, 7, 8));
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(5, 4, 6, 7, 8));
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(2, 7, 6, 7, 8));
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(2, 4, 8, 7, 8));
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(2, 4, 6, 9, 8));
    // New work needs a band to land in.
    try std.testing.expectError(error.MarksOutOfOrder, Marks.init(2, 6, 6, 7, 8));
    _ = try Marks.init(0, 1, 2, 2, 2);
}

fn sample() !Limiter {
    return .init(try .init(40, 60, 80, 90, 100));
}

test "new work crosses the soft limit once and waits for the resume point" {
    var limiter = try sample();
    for (0..8) |_| try expectEqual(Answer.yes, limiter.admit(.new, 7));
    try expect(!limiter.refusing);
    // The request that crosses lands in the band and turns the latch on.
    try expectEqual(Answer.yes, limiter.admit(.new, 7));
    try expectEqual(@as(u64, 63), limiter.kept);
    try expectEqual(Answer{ .wait = 23 }, limiter.admit(.new, 1));
    try expectEqual(@as(u64, 23), limiter.excess());
    try expectEqual(Answer.yes, limiter.admit(.grow, 17));
    try expectEqual(Answer{ .wait = 1 }, limiter.admit(.grow, 1));
    // Under the soft limit again, and still waiting above the resume point.
    limiter.release(30);
    try expectEqual(Answer{ .wait = 10 }, limiter.admit(.new, 1));
    limiter.release(10);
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

test "a full cache is dropped for work and never refuses it" {
    var limiter = try sample();
    try expect(limiter.admitSpare(60));
    try expect(!limiter.admitSpare(1));
    try expect(!limiter.refusing);
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(@as(u64, 20), limiter.owed());
    try expectEqual(Answer{ .make_room = 10 }, limiter.admit(.new, 10));
    limiter.releaseSpare(limiter.owed());
    try expectEqual(@as(u64, 0), limiter.owed());
    try expectEqual(Answer.yes, limiter.admit(.new, 10));
    // The cache gives up what the work took and keeps the rest.
    try expectEqual(@as(u64, 10), limiter.owed());
    try expectEqual(@as(u64, 40), limiter.spare);
}

test "a collection has its own room and delays nothing" {
    var limiter = try sample();
    try expect(limiter.admitSpare(20));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 19));
    try expectEqual(Answer.yes, limiter.admitCollecting(10));
    // The cache owes nothing, and new and started work have the whole band.
    try expectEqual(@as(u64, 0), limiter.owed());
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.grow, 1));
    try expect(limiter.refusing);
    try expectEqual(Answer{ .wait = 1 }, limiter.admitCollecting(1));
    limiter.releaseCollecting(10);
    try expectEqual(@as(u64, 60), limiter.kept);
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

test "refusing ends below the soft limit once the owner is drained" {
    var limiter = try sample();
    for (0..3) |_| try expectEqual(Answer.yes, limiter.admit(.new, 20));
    limiter.release(15);
    try expectEqual(Answer{ .wait = 5 }, limiter.admit(.new, 1));
    limiter.reportDrained();
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    // At the soft limit there is no room to give, so refusing stays. The
    // limiter remembers, and refusing ends once kept bytes fall below it.
    limiter.reportDrained();
    try expectEqual(Answer{ .wait = 6 }, limiter.admit(.new, 1));
    limiter.release(10);
    try expectEqual(Answer.yes, limiter.admit(.new, 1));
    // Counting kept bytes does not tell the limiter there is something to
    // free. Only the owner does, and the resume point then applies again.
    try expectEqual(Answer.yes, limiter.admit(.new, 9));
    try expectEqual(@as(u64, 0), limiter.excess());
    try expectEqual(Answer{ .wait = 6 }, limiter.admit(.new, 1));
    limiter.reportFreeable();
    try expectEqual(@as(u64, 25), limiter.excess());
    try expectEqual(Answer{ .wait = 25 }, limiter.admit(.new, 1));
}

test "a drained Host waits for started work before it takes a loss" {
    var limiter = try sample();
    // Idle sessions keep fifty bytes, above the resume point.
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 10));
    // One request crosses the soft limit. Finishing it cannot reach the
    // resume point, so the Host is drained, and the limiter still refuses.
    try expectEqual(Answer.yes, limiter.admit(.new, 10));
    limiter.reportDrained();
    try expectEqual(Answer{ .wait = 1 }, limiter.admit(.new, 1));
    // The request finishes and new work starts again with nothing lost.
    limiter.release(10);
    try expectEqual(Answer.yes, limiter.admit(.new, 1));
}

test "work that outlasts the wait does not hold new work back below the soft limit" {
    var limiter = try sample();
    // Idle sessions keep thirty bytes, one call keeps twenty five and
    // another five, which reaches the soft limit.
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 10));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 5));
    try expectEqual(Answer.yes, limiter.admit(.new, 5));
    // The small call finishes. The large one waits on a peer that answers
    // a byte at a time, and new work waits for bytes that may never come
    // back.
    limiter.release(5);
    try expectEqual(Answer{ .wait = 15 }, limiter.admit(.new, 1));
    // Past the time the Host waits, those bytes count as held at rest, so
    // the Host is drained and new work starts.
    limiter.reportDrained();
    try expectEqual(Answer.yes, limiter.admit(.new, 1));
}

test "a write after a drained report asks for a collection again" {
    var limiter = try sample();
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 10));
    limiter.reportDrained();
    try expectEqual(@as(u64, 0), limiter.excess());
    // The write may be a record nothing reaches, so the store reports it.
    try expectEqual(Answer.yes, limiter.admit(.new, 10));
    limiter.reportFreeable();
    try expectEqual(@as(u64, 20), limiter.excess());
    try expectEqual(Answer{ .wait = 20 }, limiter.admit(.new, 1));
    // The collection frees it and runs to its end.
    limiter.release(10);
    limiter.reportDrained();
    try expectEqual(Answer.yes, limiter.admit(.new, 1));
}

test "a collection that ends while records change still ends refusing" {
    var limiter = try sample();
    for (0..3) |_| try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.grow, 5));
    // A collection frees what it can and leaves fifty bytes of live data.
    limiter.release(15);
    try expectEqual(Answer{ .wait = 10 }, limiter.admit(.new, 1));
    // It reached its end, so refusing ends. A revoke ran meanwhile, so
    // there is garbage to collect again and the limiter does not refuse.
    limiter.reportDrained();
    limiter.reportFreeable();
    try expectEqual(@as(u64, 10), limiter.excess());
    try expectEqual(Answer.yes, limiter.admit(.new, 1));
}

test "a store that opens above the hard limit keeps room to remove" {
    // Live data above the hard limit sits in the room removals use. This
    // store removes at most five bytes at once and collects with seven, so
    // its limit for removals is 93: what it keeps and one removal.
    var short: Limiter = try .initHolding(try .init(40, 60, 80, 90, 100), 88);
    try expectEqual(Answer{ .wait = 3 }, short.admit(.remove, 5));
    var limiter: Limiter = try .initHolding(try .init(40, 60, 80, 93, 100), 88);
    try expectEqual(Answer.yes, limiter.admit(.remove, 5));
    try expectEqual(Answer.yes, limiter.admitCollecting(7));
}

test "a store that keeps more than its limit opens with the limit raised" {
    const marks = try Marks.init(40, 60, 80, 90, 100);
    try std.testing.expectError(error.KeptAboveRemoveLimit, Limiter.initHolding(marks, 95));
    // The limit is raised by the largest removal too, so a store whose data
    // is all live can still delete, and a collection has the rest.
    var limiter: Limiter = try .initHolding(try .init(40, 60, 80, 96, 100), 95);
    try expectEqual(Answer.yes, limiter.admit(.remove, 1));
    try expectEqual(Answer.yes, limiter.admitCollecting(4));
    limiter.release(11);
    limiter.releaseCollecting(4);
    try limiter.setMarks(marks);
    try expect(limiter.refusing);
    try expectEqual(Answer.yes, limiter.admitCollecting(10));
    try expectEqual(Answer.yes, limiter.admit(.remove, 5));
}

test "pinning a cached copy needs no room and keeps the limit and the latch" {
    var limiter = try sample();
    try expect(limiter.admitSpare(30));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.new, 20));
    try expectEqual(Answer.yes, limiter.admit(.grow, 10));
    try expectEqual(Answer.yes, limiter.pin(.grow, 20));
    try expectEqual(@as(u64, 70), limiter.kept);
    try expectEqual(@as(u64, 10), limiter.spare);
    try expectEqual(Answer{ .wait = 30 }, limiter.pin(.new, 10));
    try expectEqual(Answer.yes, limiter.pin(.grow, 10));
    try expectEqual(Answer{ .wait = 1 }, limiter.admit(.grow, 1));
    limiter.unpin(30);
    try expectEqual(@as(u64, 50), limiter.kept);
    try expectEqual(@as(u64, 30), limiter.spare);
    try expectEqual(@as(u64, 20), limiter.owed());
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
    limiter.reportDrained();
    try limiter.recount(try .init(40, 60, 80, 95, 105), 95);
    try expectEqual(95, limiter.kept);
    try expectEqual(6, limiter.collecting);
    try expect(limiter.refusing and limiter.drained);
    // A refusal changes nothing.
    try std.testing.expectError(error.KeptAboveRemoveLimit, limiter.recount(try .init(40, 60, 80, 90, 100), 91));
    try std.testing.expectError(error.MarksBelowUse, limiter.recount(try .init(40, 60, 80, 95, 100), 10));
    try expectEqual(95, limiter.kept);
    try expectEqual(105, limiter.marks.capacity);
    try limiter.recount(try .init(40, 60, 80, 90, 100), 59);
    try expect(!limiter.refusing);
}
