//! The pressure limiter across the whole range of a `u64`, held against a
//! model that counts in a wider integer and so cannot overflow.
//!
//! Every mark, opening count and request is drawn from the three smallest
//! and the three largest values. Every ordered set of those marks is opened
//! on every count, brought to every split of kept, spare and collecting
//! bytes those values make, and given every call with every request, including a change to
//! every other set of marks. After each call the answer and the whole limiter
//! must equal the model's. The walk in `pressure_test.zig` checks what the
//! answers mean. This sweep checks that the limiter's arithmetic gives the
//! same answers when a mark, a count or a request sits at either end of the
//! range, where a sum that traps, wraps or stops at the top would differ.

const std = @import("std");
const pressure = @import("glowcap").foundation.pressure;
const Answer = pressure.Answer;
const Limiter = pressure.Limiter;
const Marks = pressure.Marks;
const Purpose = pressure.Purpose;
const expectEqual = std.testing.expectEqual;

const top = std.math.maxInt(u64);
const values = [_]u64{ 0, 1, 2, top - 2, top - 1, top };
const purposes = [_]Purpose{ .new, .grow, .remove };

/// The limiter's rules written with sums in a wider integer.
const Model = struct {
    resume_at: u128,
    soft: u128,
    hard: u128,
    remove_limit: u128,
    capacity: u128,
    kept: u128 = 0,
    spare: u128 = 0,
    collecting: u128 = 0,
    refusing: bool = false,
    drained: bool = false,

    fn ordered(resume_at: u128, soft: u128, hard: u128, remove_limit: u128, capacity: u128) bool {
        return resume_at + 1 <= soft and soft + 1 <= hard and hard <= remove_limit and remove_limit <= capacity;
    }

    fn of(marks: Marks) Model {
        return .{
            .resume_at = marks.resume_at,
            .soft = marks.soft,
            .hard = marks.hard,
            .remove_limit = marks.remove_limit,
            .capacity = marks.capacity,
        };
    }

    fn settle(self: *Model) void {
        if (self.kept >= self.soft) {
            self.refusing = true;
        } else if (self.drained or self.kept <= self.resume_at) {
            self.refusing = false;
        }
    }

    fn ceiling(self: Model, purpose: Purpose) u128 {
        return if (purpose == .remove) self.remove_limit else self.hard;
    }

    /// The answer to a request for kept bytes, before spare is considered.
    fn refusal(self: Model, purpose: Purpose, bytes: u128) ?Answer {
        if (bytes == 0) return null;
        if (purpose == .new) {
            if (self.soft + bytes > self.hard) return .never;
            if (self.refusing) {
                const ends_at = if (self.drained) self.soft - 1 else self.resume_at;
                return .{ .wait = @intCast(self.kept - ends_at) };
            }
        }
        const limit = self.ceiling(purpose);
        if (bytes > limit) return .never;
        if (self.kept + bytes > limit) return .{ .wait = @intCast(self.kept + bytes - limit) };
        return null;
    }

    fn admit(self: *Model, purpose: Purpose, bytes: u128) Answer {
        if (self.refusal(purpose, bytes)) |answer| return answer;
        const limit = self.ceiling(purpose);
        if (bytes != 0 and self.kept + self.spare + bytes > limit) {
            return .{ .make_room = @intCast(self.kept + self.spare + bytes - limit) };
        }
        self.kept += bytes;
        self.settle();
        return .yes;
    }

    fn admitCollecting(self: *Model, bytes: u128) Answer {
        const room = self.capacity - self.remove_limit;
        if (bytes > room) return .never;
        if (self.collecting + bytes > room) return .{ .wait = @intCast(self.collecting + bytes - room) };
        self.collecting += bytes;
        return .yes;
    }

    fn admitSpare(self: *Model, bytes: u128) bool {
        if (self.kept + self.spare + bytes > self.soft and bytes != 0) return false;
        self.spare += bytes;
        return true;
    }

    fn pin(self: *Model, purpose: Purpose, bytes: u128) Answer {
        if (self.refusal(purpose, bytes)) |answer| return answer;
        self.spare -= bytes;
        self.kept += bytes;
        self.settle();
        return .yes;
    }

    fn setMarks(self: *Model, marks: Marks) bool {
        if (self.kept + self.spare > marks.remove_limit) return false;
        if (self.collecting + marks.remove_limit > marks.capacity) return false;
        const counts = self.*;
        self.* = .of(marks);
        self.kept = counts.kept;
        self.spare = counts.spare;
        self.collecting = counts.collecting;
        self.refusing = counts.refusing;
        self.drained = counts.drained;
        self.settle();
        return true;
    }

    fn excess(self: Model) u128 {
        return if (self.drained or self.kept <= self.resume_at) 0 else self.kept - self.resume_at;
    }

    fn owed(self: Model) u128 {
        const filled = self.kept + self.spare;
        return if (filled <= self.soft) 0 else @min(self.spare, filled - self.soft);
    }

    fn agrees(self: Model, limiter: Limiter) !void {
        try expectEqual(self.resume_at, limiter.marks.resume_at);
        try expectEqual(self.soft, limiter.marks.soft);
        try expectEqual(self.hard, limiter.marks.hard);
        try expectEqual(self.remove_limit, limiter.marks.remove_limit);
        try expectEqual(self.capacity, limiter.marks.capacity);
        try expectEqual(self.kept, limiter.kept);
        try expectEqual(self.spare, limiter.spare);
        try expectEqual(self.collecting, limiter.collecting);
        try expectEqual(self.refusing, limiter.refusing);
        try expectEqual(self.drained, limiter.drained);
        try expectEqual(self.kept + self.spare + self.collecting, limiter.total());
        try expectEqual(self.excess(), limiter.excess());
        try expectEqual(self.owed(), limiter.owed());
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
            if (bytes <= from.spare) {
                limiter = from;
                wide = model;
                try expectEqual(wide.pin(purpose, bytes), limiter.pin(purpose, bytes));
                try wide.agrees(limiter);
            }
        }
        var limiter = from;
        var wide = model;
        try expectEqual(wide.admitCollecting(bytes), limiter.admitCollecting(bytes));
        try wide.agrees(limiter);

        limiter = from;
        wide = model;
        try expectEqual(wide.admitSpare(bytes), limiter.admitSpare(bytes));
        try wide.agrees(limiter);

        if (bytes <= from.kept) {
            limiter = from;
            wide = model;
            limiter.release(bytes);
            wide.kept -= bytes;
            wide.settle();
            try wide.agrees(limiter);

            limiter = from;
            wide = model;
            limiter.unpin(bytes);
            wide.kept -= bytes;
            wide.spare += bytes;
            wide.settle();
            try wide.agrees(limiter);
        }
        if (bytes <= from.spare) {
            limiter = from;
            wide = model;
            limiter.releaseSpare(bytes);
            wide.spare -= bytes;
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

    var limiter = from;
    var wide = model;
    limiter.reportDrained();
    wide.drained = true;
    wide.settle();
    try wide.agrees(limiter);

    limiter = from;
    wide = model;
    limiter.reportFreeable();
    wide.drained = false;
    try wide.agrees(limiter);

    for (all_marks) |marks| {
        limiter = from;
        wide = model;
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
    var marks_buffer: [values.len * values.len * values.len * values.len * values.len]Marks = undefined;
    var marks_count: usize = 0;
    for (values) |resume_at| for (values) |soft| for (values) |hard| for (values) |remove_limit| for (values) |capacity| {
        const wanted = Model.ordered(resume_at, soft, hard, remove_limit, capacity);
        if (Marks.init(resume_at, soft, hard, remove_limit, capacity)) |marks| {
            try std.testing.expect(wanted);
            marks_buffer[marks_count] = marks;
            marks_count += 1;
        } else |err| {
            try expectEqual(error.MarksOutOfOrder, err);
            try std.testing.expect(!wanted);
        }
    };
    const all_marks = marks_buffer[0..marks_count];
    try std.testing.expect(marks_count > 50);

    var calls: u64 = 0;
    var refusing_below_soft = false;
    var at_top = false;
    var collecting_near_top = false;
    for (all_marks) |marks| {
        for (values) |opened| {
            const start = Limiter.initHolding(marks, opened) catch |err| {
                try expectEqual(error.KeptAboveRemoveLimit, err);
                try std.testing.expect(opened > marks.remove_limit);
                continue;
            };
            try std.testing.expect(opened <= marks.remove_limit);
            var start_model: Model = .of(marks);
            start_model.kept = opened;
            start_model.settle();
            try start_model.agrees(start);

            // Every split of the opened bytes into spare, released and kept,
            // with every amount a collection can borrow, drained or not.
            for (values) |spare| {
                if (spare > opened) continue;
                for (values) |released| {
                    if (released > opened - spare) continue;
                    for (values) |borrowed| {
                        if (borrowed > marks.capacity - marks.remove_limit) continue;
                        for ([_]bool{ false, true }) |drained| {
                            var limiter = start;
                            var model = start_model;
                            limiter.unpin(spare);
                            model.kept -= spare;
                            model.spare += spare;
                            model.settle();
                            limiter.release(released);
                            model.kept -= released;
                            model.settle();
                            try expectEqual(Answer.yes, limiter.admitCollecting(borrowed));
                            model.collecting = borrowed;
                            if (drained) {
                                limiter.reportDrained();
                                model.drained = true;
                                model.settle();
                            }
                            try model.agrees(limiter);
                            refusing_below_soft = refusing_below_soft or (limiter.refusing and limiter.kept < marks.soft);
                            at_top = at_top or limiter.kept == top or limiter.spare == top;
                            collecting_near_top = collecting_near_top or limiter.collecting == top - 2;
                            try sweepCalls(all_marks, limiter, model, &calls);
                        }
                    }
                }
            }
        }
    }
    // The sweep reached the states it is for.
    try std.testing.expect(refusing_below_soft and at_top and collecting_near_top);
    try std.testing.expect(calls > 10_000);
}
