//! The pressure limiter starts new work whenever it is not refusing, keeps new
//! and started work under the hard limit, keeps the room above it for work
//! that removes data, and gives a collection room of its own. The first
//! test walks every state small marks can reach, with requests of up to
//! three bytes, and compares each answer and each count with the rules
//! written apart from the limiter. From every state it also changes to every
//! other set of small marks, and it starts from every count a limiter can
//! open on.
//!
//! The walk does not reach marks above six bytes. The sweep in
//! `limiter_range_test.zig` covers both ends of a `u64`.
//!
//! The suite was held against planted defects and refused every one. They
//! were a latch that sets or clears one byte off, new work admitted while
//! refusing or past the band, a wait one byte off, a limit raised for
//! started work or lowered for work that removes data, a collection counted
//! as kept or given a byte more room, room asked of spare that is short or
//! ignores spare, a release or an unpin that skips the latch, counts lost or
//! doubled by a pin, an unpin or a collection's release, spare admitted past
//! the soft limit, held back by a collection, or summed past the top of the
//! range, owed and excess measured from the wrong count, a total that leaves
//! a kind out, a collection's sums that wrap at the top of the range, a
//! limiter told its owner is drained that clears at the soft limit, not at
//! all, or forgets what it was told when bytes are counted, a limiter told
//! there is something to free that keeps the old answer or drops the
//! latch, a limiter opened as if its owner were drained, a call that changes
//! the marks without being asked to, a
//! request for nothing that waits, marks with no band, a limiter opened
//! without its latch or past its limit, and changed marks that leave the
//! latch alone, tell it from the kept bytes alone or forget what the owner
//! said, lose spare bytes, ignore a kind, or refuse an exact fit.

const std = @import("std");
const pressure = @import("glowcap").foundation.pressure;
const Answer = pressure.Answer;
const Limiter = pressure.Limiter;
const Marks = pressure.Marks;
const Purpose = pressure.Purpose;
const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;
const holding = @import("holding.zig").holding;

const purposes = [_]Purpose{ .new, .grow, .remove };
const max_request = 3;
const max_capacity = 6;

/// A state the walk has reached. The limiter keeps one count of kept bytes, so
/// the walk remembers how many of them work that removes data took, which is
/// what the rule for its room is stated in.
const State = struct {
    kept: u8,
    removing: u8,
    collecting: u8,
    spare: u8,
    refusing: bool,
    drained: bool,

    fn toLimiter(self: State, marks: Marks) Limiter {
        return .{
            .marks = marks,
            .kept = self.kept,
            .collecting = self.collecting,
            .spare = self.spare,
            .refusing = self.refusing,
            .drained = self.drained,
        };
    }

    fn ordinary(self: State) u8 {
        return self.kept - self.removing;
    }
};

/// What the walks reached, so a walk that went nowhere cannot pass.
const Reached = struct {
    states: usize = 0,
    refusing: bool = false,
    above_hard: bool = false,
    make_room: bool = false,
    wait: bool = false,
    never: bool = false,
    spare_refused: bool = false,
    pinned: bool = false,
    drained: bool = false,
    marks_refused: bool = false,
    marks_changed: bool = false,
    latch_retold: bool = false,
};

const Walk = struct {
    seen: std.AutoHashMap(State, void),
    queue: std.ArrayList(State) = .empty,
    allocator: std.mem.Allocator,

    fn visit(self: *Walk, limiter: Limiter, removing: u64) !void {
        const state: State = .{
            .kept = @intCast(limiter.kept),
            .removing = @intCast(removing),
            .collecting = @intCast(limiter.collecting),
            .spare = @intCast(limiter.spare),
            .refusing = limiter.refusing,
            .drained = limiter.drained,
        };
        if ((try self.seen.getOrPut(state)).found_existing) return;
        try self.queue.append(self.allocator, state);
    }
};

/// The answer the rules give to a collection.
fn expectedCollecting(marks: Marks, limiter: Limiter, bytes: u64) Answer {
    const room = marks.capacity - marks.remove_limit;
    if (bytes > room) return .never;
    const wanted = limiter.collecting + bytes;
    return if (wanted > room) .{ .wait = wanted - room } else .yes;
}

/// The answer the rules give to a request for kept bytes.
fn expected(marks: Marks, limiter: Limiter, purpose: Purpose, bytes: u64) Answer {
    if (purpose == .new) {
        // Refusing ends at the resume point, or just below the soft limit
        // once the owner is drained.
        if (limiter.refusing and limiter.drained) return .{ .wait = limiter.kept + 1 - marks.soft };
        if (limiter.refusing) return .{ .wait = limiter.kept - marks.resume_at };
    }
    if (bytes == 0) return .yes;
    const ceiling = if (purpose == .remove) marks.remove_limit else marks.hard;
    if (bytes > ceiling) return .never;
    if (limiter.kept + bytes > ceiling) return .{ .wait = limiter.kept + bytes - ceiling };
    const wanted = limiter.kept + limiter.spare + bytes;
    return if (wanted > ceiling) .{ .make_room = wanted - ceiling } else .yes;
}

/// The latch after kept bytes changed, told from the latch before and the
/// new count alone: on at the soft limit, off at the resume point, and
/// between them as it was unless the owner is drained.
fn latchFollows(marks: Marks, from: Limiter, to: Limiter) !void {
    // Only `setMarks` changes the marks.
    try expectEqual(marks, to.marks);
    const lasts = from.refusing and to.kept > marks.resume_at and !to.drained;
    try expectEqual(to.kept >= marks.soft or lasts, to.refusing);
    // Only the owner changes what it reported.
    try expectEqual(from.drained, to.drained);
}

fn holds(marks: Marks, state: State, limiter: Limiter) !void {
    // Each kind keeps to its own room, so no kind can take another's.
    try expectEqual(limiter.kept + limiter.spare + limiter.collecting, limiter.total());
    try expect(limiter.total() <= marks.capacity);
    try expect(state.ordinary() <= marks.hard);
    try expect(limiter.kept + limiter.spare <= marks.remove_limit);
    try expect(limiter.collecting <= marks.capacity - marks.remove_limit);

    try expect(!(limiter.kept >= marks.soft) or limiter.refusing);
    try expect(!limiter.refusing or limiter.kept > marks.resume_at);
    try expect(!(limiter.drained and limiter.kept < marks.soft) or !limiter.refusing);
    // The owner works on what is above the resume point, and on nothing
    // once it has none to free.
    const above_resume = if (limiter.kept > marks.resume_at) limiter.kept - marks.resume_at else 0;
    try expectEqual(if (limiter.drained) 0 else above_resume, limiter.excess());

    // What is owed is spare, dropping it clears the excess over the soft
    // limit or the spare, and one byte less would not.
    const owed = limiter.owed();
    try expect(owed <= limiter.spare);
    var after = limiter;
    after.releaseSpare(owed);
    try expect(after.kept + after.spare <= marks.soft or after.spare == 0);
    try expectEqual(@as(u64, 0), after.owed());
    if (owed != 0) try expect(limiter.kept + limiter.spare - (owed - 1) > marks.soft);

    // A collection finds its whole room unless a collection holds it, and
    // work that removes data finds its own unless such work holds it. Spare
    // bytes in the way are dropped on request and never make either wait.
    if (state.collecting == 0) {
        var collection = limiter;
        try expectEqual(Answer.yes, collection.admitCollecting(marks.capacity - marks.remove_limit));
    }
    if (state.removing == 0) try fitsAfterRoom(limiter, .remove, marks.remove_limit - marks.hard);

    // New work no larger than the band is turned away by the latch alone.
    if (!limiter.refusing) try fitsAfterRoom(limiter, .new, marks.hard - marks.soft);
}

fn fitsAfterRoom(from: Limiter, purpose: Purpose, bytes: u64) !void {
    var limiter = from;
    switch (limiter.admit(purpose, bytes)) {
        .yes => {},
        .make_room => |room| {
            limiter.releaseSpare(room);
            try expectEqual(Answer.yes, limiter.admit(purpose, bytes));
        },
        .wait, .never => return error.TestUnexpectedResult,
    }
}

fn everyMarks(allocator: std.mem.Allocator) !std.ArrayList(Marks) {
    var all: std.ArrayList(Marks) = .empty;
    errdefer all.deinit(allocator);
    var capacity: u64 = 2;
    while (capacity <= max_capacity) : (capacity += 1) {
        var remove_limit: u64 = 2;
        while (remove_limit <= capacity) : (remove_limit += 1) {
            var hard: u64 = 2;
            while (hard <= remove_limit) : (hard += 1) {
                var soft: u64 = 1;
                while (soft < hard) : (soft += 1) {
                    var resume_at: u64 = 0;
                    while (resume_at < soft) : (resume_at += 1) {
                        try all.append(allocator, try .init(resume_at, soft, hard, remove_limit, capacity));
                    }
                }
            }
        }
    }
    return all;
}

fn walk(allocator: std.mem.Allocator, marks: Marks, all: []const Marks, reached: *Reached) !void {
    var w: Walk = .{ .seen = .init(allocator), .allocator = allocator };
    defer w.seen.deinit();
    defer w.queue.deinit(allocator);
    try w.visit(.init(marks), 0);

    // A limiter opens on any count up to the limit for work that removes data,
    // refusing from the soft limit, and on nothing past it.
    var opened: u64 = 0;
    while (opened <= marks.remove_limit) : (opened += 1) {
        const limiter = try holding(marks, opened);
        try expectEqual(Limiter{
            .marks = marks,
            .kept = opened,
            .collecting = 0,
            .spare = 0,
            .refusing = opened >= marks.soft,
            .drained = false,
        }, limiter);
        try w.visit(limiter, opened -| marks.hard);
    }
    try std.testing.expectError(error.KeptAboveRemoveLimit, holding(marks, marks.remove_limit + 1));

    var next: usize = 0;
    while (next < w.queue.items.len) : (next += 1) {
        const state = w.queue.items[next];
        const from = state.toLimiter(marks);
        try holds(marks, state, from);
        reached.refusing = reached.refusing or from.refusing;
        reached.above_hard = reached.above_hard or from.kept > marks.hard;

        for (purposes) |purpose| {
            var bytes: u64 = 0;
            while (bytes <= max_request) : (bytes += 1) {
                var limiter = from;
                const answer = limiter.admit(purpose, bytes);
                try expectEqual(expected(marks, from, purpose, bytes), answer);
                switch (answer) {
                    .yes => {
                        try expectEqual(from.kept + bytes, limiter.kept);
                        try expectEqual(from.collecting, limiter.collecting);
                        try expectEqual(from.spare, limiter.spare);
                        try latchFollows(marks, from, limiter);
                        try w.visit(limiter, state.removing + if (purpose == .remove) bytes else 0);
                    },
                    .make_room => |room| {
                        // The room asked for is spare the limiter counts, it
                        // is enough, and one byte less is not.
                        reached.make_room = true;
                        try expectEqual(from, limiter);
                        try expect(room != 0 and room <= from.spare);
                        var short = limiter;
                        short.releaseSpare(room - 1);
                        try expectEqual(Answer{ .make_room = 1 }, short.admit(purpose, bytes));
                        limiter.releaseSpare(room);
                        try expectEqual(Answer.yes, limiter.admit(purpose, bytes));
                    },
                    .wait => |short| {
                        // The bytes named are kept. Giving back one fewer
                        // leaves the request waiting, and giving back that
                        // many ends the wait.
                        reached.wait = true;
                        try expectEqual(from, limiter);
                        try expect(short != 0 and short <= from.kept);
                        // New work no larger than the band never waits for
                        // room, only for the latch. Larger new work waits
                        // for the latch first and then for room like growth.
                        const within_band = bytes <= marks.hard - marks.soft;
                        if (purpose == .new and within_band) try expect(from.refusing);
                        var fewer = from;
                        fewer.release(short - 1);
                        try expect(fewer.admit(purpose, bytes) == .wait);
                        limiter.release(short);
                        const asked = limiter.admit(purpose, bytes);
                        // Past the latch, larger new work is answered as
                        // growth is.
                        if (purpose != .new or within_band or !from.refusing)
                            try expect(asked == .yes or asked == .make_room);
                    },
                    .never => {
                        reached.never = true;
                        try expectEqual(from, limiter);
                        // No count of bytes would let it fit.
                        var empty: Limiter = .init(marks);
                        try expectEqual(Answer.never, empty.admit(purpose, bytes));
                    },
                }
            }
        }

        // A collection is counted in its own room and changes nothing else.
        var borrowed: u64 = 0;
        while (borrowed <= max_request) : (borrowed += 1) {
            var limiter = from;
            const answer = limiter.admitCollecting(borrowed);
            try expectEqual(expectedCollecting(marks, from, borrowed), answer);
            switch (answer) {
                .yes => {
                    var want = from;
                    want.collecting += borrowed;
                    try expectEqual(want, limiter);
                    try w.visit(limiter, state.removing);
                },
                .wait => |short| {
                    reached.wait = true;
                    try expectEqual(from, limiter);
                    try expect(short != 0 and short <= from.collecting);
                    var fewer = from;
                    fewer.releaseCollecting(short - 1);
                    try expect(fewer.admitCollecting(borrowed) == .wait);
                    limiter.releaseCollecting(short);
                    try expectEqual(Answer.yes, limiter.admitCollecting(borrowed));
                },
                .never => {
                    reached.never = true;
                    try expectEqual(from, limiter);
                    try expect(borrowed > marks.capacity - marks.remove_limit);
                },
                .make_room => return error.TestUnexpectedResult,
            }
        }

        // Kept bytes go back from whichever work took them.
        const portions = [_]u8{ state.ordinary(), state.removing };
        for (portions, 0..) |portion, which| {
            var bytes: u8 = 0;
            while (bytes <= @min(portion, max_request)) : (bytes += 1) {
                const removing = state.removing - if (which == 1) bytes else 0;

                var limiter = from;
                limiter.release(bytes);
                try expectEqual(from.kept - bytes, limiter.kept);
                try expectEqual(from.spare, limiter.spare);
                try expectEqual(from.collecting, limiter.collecting);
                try latchFollows(marks, from, limiter);
                try w.visit(limiter, removing);

                limiter = from;
                limiter.unpin(bytes);
                try expectEqual(from.kept - bytes, limiter.kept);
                try expectEqual(from.spare + bytes, limiter.spare);
                try expectEqual(from.collecting, limiter.collecting);
                try latchFollows(marks, from, limiter);
                try w.visit(limiter, removing);
            }
        }

        // A collection's bytes go back and change nothing else.
        var bytes: u64 = 0;
        while (bytes <= @min(from.collecting, max_request)) : (bytes += 1) {
            var limiter = from;
            limiter.releaseCollecting(bytes);
            var want = from;
            want.collecting -= bytes;
            try expectEqual(want, limiter);
            try w.visit(limiter, state.removing);
        }

        bytes = 0;
        while (bytes <= max_request) : (bytes += 1) {
            var limiter = from;
            // A request for nothing always fits.
            const fits = bytes == 0 or from.kept + from.spare + bytes <= marks.soft;
            try expectEqual(fits, limiter.admitSpare(bytes));
            reached.spare_refused = reached.spare_refused or !fits;
            if (!fits) {
                try expectEqual(from, limiter);
                continue;
            }
            var want = from;
            want.spare += bytes;
            try expectEqual(want, limiter);
            try w.visit(limiter, state.removing);
        }

        bytes = 0;
        while (bytes <= @min(from.spare, max_request)) : (bytes += 1) {
            var limiter = from;
            limiter.releaseSpare(bytes);
            var less = from;
            less.spare -= bytes;
            try expectEqual(less, limiter);
            try w.visit(limiter, state.removing);

            for (purposes) |purpose| {
                // A pin answers as a request does, less the room: its bytes
                // are counted already.
                const want: Answer = switch (expected(marks, from, purpose, bytes)) {
                    .make_room => .yes,
                    else => |answer| answer,
                };
                limiter = from;
                try expectEqual(want, limiter.pin(purpose, bytes));
                if (want != .yes) {
                    try expectEqual(from, limiter);
                    continue;
                }
                reached.pinned = true;
                try expectEqual(from.kept + bytes, limiter.kept);
                try expectEqual(from.spare - bytes, limiter.spare);
                try expectEqual(from.collecting, limiter.collecting);
                try latchFollows(marks, from, limiter);
                try w.visit(limiter, state.removing + if (purpose == .remove) bytes else 0);
            }
        }

        // With the owner drained, refusing ends below the soft limit and
        // nowhere else, and the limiter remembers what it was told.
        var rested = from;
        rested.reportDrained();
        var want = from;
        want.drained = true;
        want.refusing = from.kept >= marks.soft;
        try expectEqual(want, rested);
        reached.drained = reached.drained or (from.refusing and !rested.refusing);
        try w.visit(rested, state.removing);

        // Something to free again changes nothing else: a refusing limiter
        // goes on refusing, now until the resume point.
        var refilled = from;
        refilled.reportFreeable();
        var again = from;
        again.drained = false;
        try expectEqual(again, refilled);
        try w.visit(refilled, state.removing);

        // Any other marks are taken unless a kind would be left past its
        // room. Taken marks keep every count. The latch is on at the new
        // soft limit, off at the new level where refusing ends, and as it
        // was between them.
        for (all) |other| {
            var limiter = from;
            const fit = from.kept + from.spare <= other.remove_limit and
                from.collecting <= other.capacity - other.remove_limit;
            if (!fit) {
                reached.marks_refused = true;
                try std.testing.expectError(error.MarksBelowUse, limiter.setMarks(other));
                try expectEqual(from, limiter);
                continue;
            }
            try limiter.setMarks(other);
            const ends_at = if (from.drained) other.soft - 1 else other.resume_at;
            want = from;
            want.marks = other;
            want.refusing = from.kept >= other.soft or (from.refusing and from.kept > ends_at);
            try expectEqual(want, limiter);
            reached.marks_changed = true;
            reached.latch_retold = reached.latch_retold or want.refusing != from.refusing;
        }
    }
    reached.states += w.queue.items.len;
}

test "every state small marks can reach keeps the limiter's rules" {
    const allocator = std.testing.allocator;
    var all = try everyMarks(allocator);
    defer all.deinit(allocator);
    var reached: Reached = .{};
    for (all.items) |marks| try walk(allocator, marks, all.items, &reached);
    try expect(reached.states > 10_000);
    try expect(reached.refusing and reached.above_hard and reached.make_room and reached.wait);
    try expect(reached.never and reached.spare_refused and reached.pinned and reached.drained);
    try expect(reached.marks_refused and reached.marks_changed and reached.latch_retold);
}
