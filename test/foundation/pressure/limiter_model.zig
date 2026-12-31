const std = @import("std");
const pressure = @import("glowcap").foundation.pressure;
const Answer = pressure.Answer;
const Limiter = pressure.Limiter;
const Marks = pressure.Marks;
const Purpose = pressure.Purpose;
const expectEqual = std.testing.expectEqual;

/// The limiter's rules written with sums in a wider integer.
pub const Model = struct {
    soft: u128,
    hard: u128,
    remove_limit: u128,
    capacity: u128,
    kept: u128 = 0,
    collecting: u128 = 0,

    pub fn ordered(soft: u128, hard: u128, remove_limit: u128, capacity: u128) bool {
        return 1 <= soft and soft + 1 <= hard and hard <= remove_limit and remove_limit <= capacity;
    }

    pub fn of(marks: Marks) Model {
        return .{ .soft = marks.soft, .hard = marks.hard, .remove_limit = marks.remove_limit, .capacity = marks.capacity };
    }

    pub fn admit(self: *Model, purpose: Purpose, bytes: u128) Answer {
        if (purpose == .new and self.kept >= self.soft) return .{ .wait = @intCast(self.kept + 1 - self.soft) };
        if (bytes == 0) return .yes;
        const limit = if (purpose == .remove) self.remove_limit else self.hard;
        if (bytes > limit) return .never;
        if (self.kept + bytes > limit) return .{ .wait = @intCast(self.kept + bytes - limit) };
        self.kept += bytes;
        return .yes;
    }

    pub fn admitUnder(self: *Model, purpose: Purpose, bytes: u64, cap: u64) Answer {
        if (bytes > cap) return .never;
        if (bytes != 0 and self.kept + bytes > cap) return .{ .wait = @intCast(self.kept + bytes - cap) };
        return self.admit(purpose, bytes);
    }

    pub fn admitCollecting(self: *Model, bytes: u128) Answer {
        const room = self.capacity - self.remove_limit;
        if (bytes > room) return .never;
        if (self.collecting + bytes > room) return .{ .wait = @intCast(self.collecting + bytes - room) };
        self.collecting += bytes;
        return .yes;
    }

    pub fn setMarks(self: *Model, marks: Marks) bool {
        if (self.kept > marks.remove_limit) return false;
        if (self.collecting + marks.remove_limit > marks.capacity) return false;
        const counts = self.*;
        self.* = .of(marks);
        self.kept = counts.kept;
        self.collecting = counts.collecting;
        return true;
    }

    pub fn agrees(self: Model, limiter: Limiter) !void {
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
