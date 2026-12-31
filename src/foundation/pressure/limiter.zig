//! The pressure limiter and the marks, purposes and answers it speaks in.
//! `../pressure.zig` describes the model.

const std = @import("std");

/// The four marks of one limit, in bytes.
pub const Marks = struct {
    /// New work starts only while kept bytes are below this limit.
    soft: u64,
    /// New and started work never bring kept bytes past this limit. The band
    /// below it is the most one request for new work can ask. Whatever the
    /// owner's largest request leaves of it holds the growth of started work.
    hard: u64,
    /// Work that removes data never brings kept bytes past this limit. The
    /// room between `hard` and it holds the largest single removal the owner
    /// makes, and the owner splits a larger one. Equal to `hard`, it leaves
    /// such work no room of its own.
    remove_limit: u64,
    /// Nothing passes this. The room below it is a collection's own and
    /// holds the most a collection borrows at once. Equal to `remove_limit`,
    /// it leaves no room and no collection can be counted.
    capacity: u64,

    pub fn init(soft: u64, hard: u64, remove_limit: u64, capacity: u64) error{MarksOutOfOrder}!Marks {
        const marks: Marks = .{ .soft = soft, .hard = hard, .remove_limit = remove_limit, .capacity = capacity };
        return if (marks.ordered()) marks else error.MarksOutOfOrder;
    }

    fn ordered(self: Marks) bool {
        return self.soft != 0 and self.soft < self.hard and
            self.hard <= self.remove_limit and self.remove_limit <= self.capacity;
    }

    pub fn band(self: Marks) u64 {
        return self.hard - self.soft;
    }

    pub fn collectionRoom(self: Marks) u64 {
        return self.capacity - self.remove_limit;
    }
};

/// Why kept bytes are asked for. The purpose picks their limit.
pub const Purpose = enum {
    /// Work that has not started. It waits while the limiter is refusing,
    /// whatever its size, and is otherwise counted as growth. Work no larger
    /// than the band fits from anywhere below the soft limit, so the soft
    /// limit alone turns it away. An owner that learns the size of new work
    /// only as it grows reads `Limiter.refusing` and counts the growth.
    new,
    /// Growth of work already started that could not be asked for ahead,
    /// with any record its later removal must keep. When growth waits and
    /// only started work could release bytes, the owner ends one piece of
    /// it.
    grow,
    /// Work that removes data, such as a delete or a revoke. It asks only
    /// for bytes its work did not ask for when it started, and for all of
    /// them at once before it begins, so a removal under way never waits
    /// on another. What it leaves behind is kept until a collection frees
    /// it, so an owner that is told to wait runs a collection.
    remove,

    fn ceiling(self: Purpose, marks: Marks) u64 {
        return switch (self) {
            .new, .grow => marks.hard,
            .remove => marks.remove_limit,
        };
    }
};

/// What the limiter says to a request. Every answer but `yes` counts nothing,
/// and each is told from the limiter as it stands: a waiter asks again after
/// any change.
pub const Answer = union(enum) {
    /// The bytes are counted.
    yes,
    /// The request waits for this many bytes of its own kind to be given
    /// back. New marks can end any wait sooner.
    wait: u64,
    /// The request is larger than its room and fits under these marks at no
    /// time.
    never,
};

pub const Limiter = struct {
    marks: Marks,
    kept: u64 = 0,
    collecting: u64 = 0,

    pub fn init(marks: Marks) Limiter {
        std.debug.assert(marks.ordered());
        return .{ .marks = marks };
    }

    pub fn total(self: Limiter) u64 {
        return self.kept + self.collecting;
    }

    /// New work waits: kept bytes are at the soft limit or past it.
    pub fn refusing(self: Limiter) bool {
        return self.kept >= self.marks.soft;
    }

    /// Count `bytes` as kept for `purpose`, or say why not.
    pub fn admit(self: *Limiter, purpose: Purpose, bytes: u64) Answer {
        // New work waits on the soft limit before its size is looked at.
        if (purpose == .new and self.refusing()) return .{ .wait = self.kept - (self.marks.soft - 1) };
        // A request for nothing counts nothing and otherwise always fits.
        if (bytes == 0) return .yes;
        const ceiling = purpose.ceiling(self.marks);
        if (bytes > ceiling) return .never;
        const over = self.kept -| (ceiling - bytes);
        if (over != 0) return .{ .wait = over };
        self.kept += bytes;
        return .yes;
    }

    /// `admit` for work its owner allows less room than its purpose has:
    /// kept bytes stay at or under `ceiling`. More bytes than `ceiling` are
    /// `never`, and bytes that do not fit under it now are `wait`.
    pub fn admitUnder(self: *Limiter, purpose: Purpose, bytes: u64, ceiling: u64) Answer {
        // A request for nothing fits under any ceiling, as in `admit`.
        if (bytes != 0) {
            if (bytes > ceiling) return .never;
            const over = self.kept -| (ceiling - bytes);
            if (over != 0) return .{ .wait = over };
        }
        return self.admit(purpose, bytes);
    }

    /// Take `marks` and count `kept` bytes as the owner measured them, when
    /// that is not what was counted, as a store finds when it opens. The
    /// count includes bytes promised to later removals. What a collection
    /// borrowed stays as it was. Kept bytes past the `remove_limit` of
    /// `marks` refuse `error.KeptAboveRemoveLimit`, and the errors of
    /// `setMarks` refuse too, with nothing changed.
    ///
    /// Bytes past the hard limit are accepted, because work that frees room
    /// must be able to go on. Those that are not garbage take the room
    /// removals need. An owner that keeps more than `hard` passes a
    /// `remove_limit` no lower than what it keeps and its largest single
    /// removal, and lowers it as room is freed. The room above must still
    /// hold what a collection borrows at once. When the three do not fit
    /// under `capacity`, the owner has no room to free in and needs a
    /// larger limit.
    pub fn recount(self: *Limiter, marks: Marks, kept: u64) error{ KeptAboveRemoveLimit, MarksBelowUse }!void {
        std.debug.assert(marks.ordered());
        if (kept > marks.remove_limit) return error.KeptAboveRemoveLimit;
        if (self.collecting > marks.collectionRoom()) return error.MarksBelowUse;
        self.marks = marks;
        self.kept = kept;
    }

    /// Give back `bytes` of kept.
    pub fn release(self: *Limiter, bytes: u64) void {
        std.debug.assert(bytes <= self.kept);
        self.kept -= bytes;
    }

    /// Count `bytes` a collection borrows, or say `wait` or `never`. They
    /// are counted in the collection's own room and nowhere else. Of the
    /// kept bytes a collection moves, the owner releases only those it
    /// freed.
    pub fn admitCollecting(self: *Limiter, bytes: u64) Answer {
        const room = self.marks.collectionRoom();
        if (bytes > room) return .never;
        const over = self.collecting -| (room - bytes);
        if (over != 0) return .{ .wait = over };
        self.collecting += bytes;
        return .yes;
    }

    /// Give back `bytes` a collection borrowed.
    pub fn releaseCollecting(self: *Limiter, bytes: u64) void {
        std.debug.assert(bytes <= self.collecting);
        self.collecting -= bytes;
    }

    /// Replace the marks. Marks that leave kept bytes past the new
    /// `remove_limit`, or a running collection more than its new room, are
    /// refused and change nothing. To lower a limit below the bytes in use,
    /// lower the soft and hard limits first, free room, then lower the rest.
    /// A `hard` lowered below kept bytes that are not garbage leaves
    /// removals only the room above those bytes, as `recount` says.
    pub fn setMarks(self: *Limiter, marks: Marks) error{MarksBelowUse}!void {
        std.debug.assert(marks.ordered());
        if (self.kept > marks.remove_limit) return error.MarksBelowUse;
        if (self.collecting > marks.collectionRoom()) return error.MarksBelowUse;
        self.marks = marks;
    }
};
