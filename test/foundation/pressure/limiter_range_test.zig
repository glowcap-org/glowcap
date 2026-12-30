//! The pressure limiter across the whole range of a `u64`, held against a
//! model that counts in a wider integer and so cannot overflow.
//!
//! Every mark, opening count and request is drawn from the three smallest
//! and the three largest values. Every ordered set of those marks is opened
//! on every count, brought to every split of kept and collecting bytes those
//! values make, and given every call with every request, including a change
//! to every other set of marks. After each call the answer and the whole
//! limiter must equal the model's. The walk in `limiter_test.zig` checks
//! what the answers mean. This sweep checks that the limiter's arithmetic
//! gives the same answers when a mark, a count or a request sits at either
//! end of the range, where a sum that traps, wraps or stops at the top would
//! differ.

const std = @import("std");
const pressure = @import("glowcap").foundation.pressure;
const Answer = pressure.Answer;
const Limiter = pressure.Limiter;
const Marks = pressure.Marks;
const Purpose = pressure.Purpose;
const expectEqual = std.testing.expectEqual;

const top = std.math.maxInt(u64);
const holding = @import("holding.zig").holding;
const values = [_]u64{ 0, 1, 2, top - 2, top - 1, top };
const purposes = [_]Purpose{ .new, .grow, .remove };

/// The limiter's rules written with sums in a wider integer.
const Model = struct {
    soft: u128,
    hard: u128,
    remove_limit: u128,
    capacity: u128,
    kept: u128 = 0,
    collecting: u128 = 0,

    fn ordered(soft: u128, hard: u128, remove_limit: u128, capacity: u128) bool {
        return 1 <= soft and soft + 1 <= hard and hard <= remove_limit and remove_limit <= capacity;
    }

    fn of(marks: Marks) Model {
        return .{ .soft = marks.soft, .hard = marks.hard, .remove_limit = marks.remove_limit, .capacity = marks.capacity };
    }

    fn admit(self: *Model, purpose: Purpose, bytes: u128) Answer {
        if (purpose == .new and self.kept >= self.soft) return .{ .wait = @intCast(self.kept + 1 - self.soft) };
        if (bytes == 0) return .yes;
        const limit = if (purpose == .remove) self.remove_limit else self.hard;
        if (bytes > limit) return .never;
        if (self.kept + bytes > limit) return .{ .wait = @intCast(self.kept + bytes - limit) };
        self.kept += bytes;
        return .yes;
    }

    fn admitCollecting(self: *Model, bytes: u128) Answer {
        const room = self.capacity - self.remove_limit;
        if (bytes > room) return .never;
        if (self.collecting + bytes > room) return .{ .wait = @intCast(self.collecting + bytes - room) };
        self.collecting += bytes;
        return .yes;
    }

    fn setMarks(self: *Model, marks: Marks) bool {
        if (self.kept > marks.remove_limit) return false;
        if (self.collecting + marks.remove_limit > marks.capacity) return false;
        const counts = self.*;
        self.* = .of(marks);
        self.kept = counts.kept;
        self.collecting = counts.collecting;
        return true;
    }

    fn agrees(self: Model, limiter: Limiter) !void {
        try expectEqual(self.soft, limiter.marks.soft);
        try expectEqual(self.hard, limiter.marks.hard);
        try expectEqual(self.remove_limit, limiter.marks.remove_limit);
        try expectEqual(self.capacity, limiter.marks.capacity);
        try expectEqual(self.kept, limiter.kept);
        try expectEqual(self.collecting, limiter.collecting);
        try expectEqual(self.kept >= self.soft, limiter.refusing());
        try expectEqual(self.kept + self.collecting, limiter.total());
    }
};

/// Every call with every request, from one state.
fn sweepCalls(all_marks: []const Marks, from: Limiter, model: Model, calls: *u64) !void {
    for (values) |bytes| {
        for (purposes) |purpose| {
            var limiter = from;
            var wide = model;
            try expectEqual(wide.admit(purpose, bytes), limiter.admit(purpose, bytes));
            try wide.agrees(limiter);
        }
        // A caller can narrow any purpose. Its cap is checked first,
        // including when the purpose would have refused for another cause.
        for (values) |cap| for (purposes) |purpose| {
            var limited = from;
            var expected = model;
            const answer: Answer = if (bytes > cap)
                .never
            else if (bytes != 0 and model.kept + bytes > cap)
                .{ .wait = @intCast(model.kept + bytes - cap) }
            else
                expected.admit(purpose, bytes);
            try expectEqual(answer, limited.admitUnder(purpose, bytes, cap));
            try expected.agrees(limited);
        };
        var limiter = from;
        var wide = model;
        try expectEqual(wide.admitCollecting(bytes), limiter.admitCollecting(bytes));
        try wide.agrees(limiter);

        if (bytes <= from.kept) {
            limiter = from;
            wide = model;
            limiter.release(bytes);
            wide.kept -= bytes;
            try wide.agrees(limiter);
        }
        if (bytes <= from.collecting) {
            limiter = from;
            wide = model;
            limiter.releaseCollecting(bytes);
            wide.collecting -= bytes;
            try wide.agrees(limiter);
        }
        calls.* += 1;
    }

    for (all_marks) |marks| {
        // Recount can replace the kept measure, but never a loan. On
        // refusal neither the new measure nor the marks become visible.
        for (values) |kept| {
            var next = from;
            var expected = model;
            expected.kept = kept;
            if (expected.setMarks(marks)) {
                try next.recount(marks, kept);
                try expected.agrees(next);
            } else {
                const why = if (kept > marks.remove_limit) error.KeptAboveRemoveLimit else error.MarksBelowUse;
                try std.testing.expectError(why, next.recount(marks, kept));
                try model.agrees(next);
            }
        }
        var limiter = from;
        var wide = model;
        const taken = wide.setMarks(marks);
        if (limiter.setMarks(marks)) |_| {
            try std.testing.expect(taken);
        } else |err| {
            try expectEqual(error.MarksBelowUse, err);
            try std.testing.expect(!taken);
        }
        try wide.agrees(limiter);
    }
}

test "the limiter agrees with a wider model at both ends of the range" {
    var marks_buffer: [values.len * values.len * values.len * values.len]Marks = undefined;
    var marks_count: usize = 0;
    for (values) |soft| for (values) |hard| for (values) |remove_limit| for (values) |capacity| {
        const wanted = Model.ordered(soft, hard, remove_limit, capacity);
        if (Marks.init(soft, hard, remove_limit, capacity)) |marks| {
            try std.testing.expect(wanted);
            marks_buffer[marks_count] = marks;
            marks_count += 1;
        } else |err| {
            try expectEqual(error.MarksOutOfOrder, err);
            try std.testing.expect(!wanted);
        }
    };
    const all_marks = marks_buffer[0..marks_count];
    try std.testing.expect(marks_count > 20);

    var calls: u64 = 0;
    var at_top = false;
    var collecting_near_top = false;
    for (all_marks) |marks| {
        for (values) |opened| {
            const start = holding(marks, opened) catch |err| {
                try expectEqual(error.KeptAboveRemoveLimit, err);
                try std.testing.expect(opened > marks.remove_limit);
                continue;
            };
            try std.testing.expect(opened <= marks.remove_limit);
            var start_model: Model = .of(marks);
            start_model.kept = opened;
            try start_model.agrees(start);

            // Every amount given back, with every amount a collection can
            // borrow.
            for (values) |released| {
                if (released > opened) continue;
                for (values) |borrowed| {
                    if (borrowed > marks.capacity - marks.remove_limit) continue;
                    var limiter = start;
                    var model = start_model;
                    limiter.release(released);
                    model.kept -= released;
                    try expectEqual(Answer.yes, limiter.admitCollecting(borrowed));
                    model.collecting = borrowed;
                    try model.agrees(limiter);
                    at_top = at_top or limiter.kept == top;
                    collecting_near_top = collecting_near_top or limiter.collecting == top - 2;
                    try sweepCalls(all_marks, limiter, model, &calls);
                }
            }
        }
    }
    // The sweep reached the states it is for.
    try std.testing.expect(at_top and collecting_near_top);
    try std.testing.expect(calls > 1_000);
}
