//! The pressure limiter starts new work whenever kept bytes are below the
//! soft limit, keeps new and started work under the hard limit, keeps the
//! room above it for work that removes data, and gives a collection room of
//! its own. The first test walks every state small marks can reach, with
//! requests of up to three bytes, and compares each answer and each count
//! with the rules written apart from the limiter. From every state it also
//! changes to every other set of small marks, and it starts from every count
//! a limiter can open on.
//!
//! The walk does not reach marks above six bytes. The sweep in
//! `limiter_range_test.zig` covers both ends of a `u64`.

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

    fn toLimiter(self: State, marks: Marks) Limiter {
        return .{ .marks = marks, .kept = self.kept, .collecting = self.collecting };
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
    wait: bool = false,
    never: bool = false,
    marks_refused: bool = false,
    marks_changed: bool = false,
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
    if (purpose == .new and limiter.kept >= marks.soft) return .{ .wait = limiter.kept + 1 - marks.soft };
    if (bytes == 0) return .yes;
    const ceiling = if (purpose == .remove) marks.remove_limit else marks.hard;
    if (bytes > ceiling) return .never;
    return if (limiter.kept + bytes > ceiling) .{ .wait = limiter.kept + bytes - ceiling } else .yes;
}

fn holds(marks: Marks, state: State, limiter: Limiter) !void {
    // Each kind keeps to its own room, so no kind can take another's.
    try expectEqual(limiter.kept + limiter.collecting, limiter.total());
    try expect(limiter.total() <= marks.capacity);
    try expect(state.ordinary() <= marks.hard);
    try expect(limiter.kept <= marks.remove_limit);
    try expect(limiter.collecting <= marks.capacity - marks.remove_limit);
    try expectEqual(limiter.kept >= marks.soft, limiter.refusing());

    // A collection finds its whole room unless a collection holds it, and
    // work that removes data finds its own unless such work holds it.
    if (state.collecting == 0) {
        var collection = limiter;
        try expectEqual(Answer.yes, collection.admitCollecting(marks.capacity - marks.remove_limit));
    }
    if (state.removing == 0) {
        var removal = limiter;
        try expectEqual(Answer.yes, removal.admit(.remove, marks.remove_limit - marks.hard));
    }
    // New work no larger than the band is turned away by the soft limit alone.
    if (!limiter.refusing()) {
        var work = limiter;
        try expectEqual(Answer.yes, work.admit(.new, marks.band()));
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
                while (soft < hard) : (soft += 1) try all.append(allocator, try .init(soft, hard, remove_limit, capacity));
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

    // A limiter opens on any count up to the limit for work that removes
    // data, and on nothing past it.
    var opened: u64 = 0;
    while (opened <= marks.remove_limit) : (opened += 1) {
        const limiter = try holding(marks, opened);
        try expectEqual(Limiter{ .marks = marks, .kept = opened, .collecting = 0 }, limiter);
        try w.visit(limiter, opened -| marks.hard);
    }
    try std.testing.expectError(error.KeptAboveRemoveLimit, holding(marks, marks.remove_limit + 1));

    var next: usize = 0;
    while (next < w.queue.items.len) : (next += 1) {
        const state = w.queue.items[next];
        const from = state.toLimiter(marks);
        try holds(marks, state, from);
        reached.refusing = reached.refusing or from.refusing();
        reached.above_hard = reached.above_hard or from.kept > marks.hard;

        for (purposes) |purpose| {
            var bytes: u64 = 0;
            while (bytes <= max_request) : (bytes += 1) {
                var limiter = from;
                const answer = limiter.admit(purpose, bytes);
                try expectEqual(expected(marks, from, purpose, bytes), answer);
                switch (answer) {
                    .yes => {
                        var want = from;
                        want.kept += bytes;
                        try expectEqual(want, limiter);
                        try w.visit(limiter, state.removing + if (purpose == .remove) bytes else 0);
                    },
                    .wait => |short| {
                        // The bytes named are kept. Giving back one fewer
                        // leaves the request waiting, and giving back that
                        // many ends the wait.
                        reached.wait = true;
                        try expectEqual(from, limiter);
                        try expect(short != 0 and short <= from.kept);
                        // New work no larger than the band never waits for
                        // room, only for the soft limit. Larger new work
                        // waits for the soft limit first and then for room
                        // like growth.
                        const within_band = bytes <= marks.band();
                        if (purpose == .new and within_band) try expect(from.refusing());
                        var fewer = from;
                        fewer.release(short - 1);
                        try expect(fewer.admit(purpose, bytes) == .wait);
                        limiter.release(short);
                        if (purpose != .new or within_band or !from.refusing())
                            try expectEqual(Answer.yes, limiter.admit(purpose, bytes));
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
            }
        }

        // Kept bytes go back from whichever work took them.
        const portions = [_]u8{ state.ordinary(), state.removing };
        for (portions, 0..) |portion, which| {
            var bytes: u8 = 0;
            while (bytes <= @min(portion, max_request)) : (bytes += 1) {
                var limiter = from;
                limiter.release(bytes);
                var want = from;
                want.kept -= bytes;
                try expectEqual(want, limiter);
                try w.visit(limiter, state.removing - if (which == 1) bytes else 0);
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

        // Any other marks are taken unless a kind would be left past its
        // room. Taken marks keep every count.
        for (all) |other| {
            var limiter = from;
            const fit = from.kept <= other.remove_limit and
                from.collecting <= other.capacity - other.remove_limit;
            if (!fit) {
                reached.marks_refused = true;
                try std.testing.expectError(error.MarksBelowUse, limiter.setMarks(other));
                try expectEqual(from, limiter);
                continue;
            }
            try limiter.setMarks(other);
            var want = from;
            want.marks = other;
            try expectEqual(want, limiter);
            reached.marks_changed = true;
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
    try expect(reached.states > 1_000);
    try expect(reached.refusing and reached.above_hard and reached.wait and reached.never);
    try expect(reached.marks_refused and reached.marks_changed);
}
