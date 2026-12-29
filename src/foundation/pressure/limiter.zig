//! The pressure limiter and the marks, purposes and answers it speaks in.
//! `../pressure.zig` describes the model.

const std = @import("std");

/// The five marks of one limit, in bytes.
pub const Marks = struct {
    /// New work starts again when kept bytes fall to this point. It sits
    /// above what the owner keeps at rest, or refusing ends only by the
    /// owner's report.
    resume_at: u64,
    /// New work stops starting when kept bytes reach this limit, and spare
    /// bytes fill no room past it.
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

    pub fn init(resume_at: u64, soft: u64, hard: u64, remove_limit: u64, capacity: u64) error{MarksOutOfOrder}!Marks {
        const marks: Marks = .{
            .resume_at = resume_at,
            .soft = soft,
            .hard = hard,
            .remove_limit = remove_limit,
            .capacity = capacity,
        };
        return if (marks.ordered()) marks else error.MarksOutOfOrder;
    }

    /// Marks for an owner whose kept bytes take no work to free, so new work
    /// resumes as soon as they are under `soft`.
    pub fn resumingBelowSoft(soft: u64, hard: u64, remove_limit: u64, capacity: u64) error{MarksOutOfOrder}!Marks {
        if (soft == 0) return error.MarksOutOfOrder;
        return .init(soft - 1, soft, hard, remove_limit, capacity);
    }

    fn ordered(self: Marks) bool {
        return self.resume_at < self.soft and self.soft < self.hard and
            self.hard <= self.remove_limit and self.remove_limit <= self.capacity;
    }

    pub fn band(self: Marks) u64 {
        return self.hard - self.soft;
    }

    fn collectionRoom(self: Marks) u64 {
        return self.capacity - self.remove_limit;
    }
};

/// Why kept bytes are asked for. The purpose picks their limit.
pub const Purpose = enum {
    /// Work that has not started. It waits while the limiter is refusing,
    /// whatever its size, and is otherwise counted as growth. Work no larger
    /// than the band fits from anywhere below the soft limit, so the latch
    /// alone turns it away. An owner that learns the size of new work only
    /// as it grows reads `Limiter.refusing` and counts the growth.
    new,
    /// Growth of work already started that could not be asked for ahead,
    /// with any record its later removal must keep. When growth waits and
    /// only started work could release bytes, the owner ends one piece of
    /// it.
    grow,
    /// Work that removes data, such as a delete or a revoke. It asks only
    /// for bytes its work did not ask for when it started, and for all of
    /// them at once before it begins, so a removal under way never waits
    /// on another. What it leaves
    /// behind is kept until a collection frees it, so an owner that is told
    /// to wait runs a collection.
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
    /// The request fits once the owner drops this many spare bytes and asks
    /// again.
    make_room: u64,
    /// The request waits for this many bytes of its own kind to be given
    /// back. New marks can end any wait sooner, and `Limiter.reportDrained` can end
    /// one for new work.
    wait: u64,
    /// The request is larger than its room and fits under these marks at no
    /// time.
    never,
};

pub const Limiter = struct {
    marks: Marks,
    kept: u64 = 0,
    collecting: u64 = 0,
    spare: u64 = 0,
    /// Set when kept bytes reach the soft limit. Cleared when they fall to
    /// the resume point, or below the soft limit once the owner is drained.
    /// New work waits while it is set, so a limiter near the line does not
    /// switch on every request.
    refusing: bool = false,
    /// The owner said that freeing what it can would not bring kept bytes
    /// to the resume point, and has not said since that more can be freed.
    drained: bool = false,

    pub fn init(marks: Marks) Limiter {
        std.debug.assert(marks.ordered());
        return .{ .marks = marks };
    }

    /// A limiter for an owner that already keeps `kept` bytes, as a store does
    /// when it opens. The count includes bytes promised to later removals.
    /// Bytes past the hard limit are accepted, because work that frees room
    /// must be able to go on. What a collection had borrowed is not kept:
    /// the owner asks for it again when the collection goes on.
    ///
    /// Bytes past the hard limit that are not garbage take the room removals
    /// need. An owner that keeps more than `hard` opens with `remove_limit`
    /// no lower than what it keeps and its largest single removal, and
    /// lowers it as room is freed. The room above must still hold what a
    /// collection borrows at once. When the three do not fit under
    /// `capacity`, the owner has no room to free in and needs a larger
    /// limit before it opens.
    pub fn initHolding(marks: Marks, kept: u64) error{KeptAboveRemoveLimit}!Limiter {
        std.debug.assert(marks.ordered());
        if (kept > marks.remove_limit) return error.KeptAboveRemoveLimit;
        return .{ .marks = marks, .kept = kept, .refusing = kept >= marks.soft };
    }

    pub fn total(self: Limiter) u64 {
        return self.kept + self.spare + self.collecting;
    }

    /// Count `bytes` as kept for `purpose`, or say why not.
    pub fn admit(self: *Limiter, purpose: Purpose, bytes: u64) Answer {
        const decided = self.decide(purpose, bytes);
        if (decided != .yes) return decided;
        const ceiling = purpose.ceiling(self.marks);
        const filled = self.kept + self.spare;
        const room = ceiling -| filled;
        // Kept bytes fit their ceiling here, so the excess is all spare.
        if (bytes > room) return .{ .make_room = (bytes - room) + (filled -| ceiling) };
        self.kept += bytes;
        self.settle();
        return .yes;
    }

    /// `admit` for work its owner allows less room than its purpose has:
    /// kept and spare bytes stay at or under `ceiling`. More bytes than
    /// `ceiling` are `never`, and bytes that do not fit under it now are
    /// `wait`.
    pub fn admitUnder(self: *Limiter, purpose: Purpose, bytes: u64, ceiling: u64) Answer {
        // A request for nothing fits under any ceiling, as in `admit`.
        if (bytes != 0) {
            if (bytes > ceiling) return .never;
            const over = (self.kept + self.spare) -| (ceiling - bytes);
            if (over != 0) return .{ .wait = over };
        }
        return self.admit(purpose, bytes);
    }

    /// Take `marks` and count `kept` bytes as the owner measured them, when
    /// that is not what was counted, as a store finds when it opens. Bytes
    /// past the hard limit are accepted as `initHolding` accepts them. What a
    /// collection borrowed and what the owner reported stay as they were.
    /// The errors of `initHolding` and `setMarks` refuse with nothing
    /// changed.
    pub fn recount(self: *Limiter, marks: Marks, kept: u64) error{ KeptAboveRemoveLimit, MarksBelowUse }!void {
        std.debug.assert(marks.ordered());
        if (kept + self.spare > marks.remove_limit) return error.KeptAboveRemoveLimit;
        if (self.collecting > marks.collectionRoom()) return error.MarksBelowUse;
        self.marks = marks;
        self.kept = kept;
        self.settle();
    }

    /// Give back `bytes` of kept.
    pub fn release(self: *Limiter, bytes: u64) void {
        std.debug.assert(bytes <= self.kept);
        self.kept -= bytes;
        self.settle();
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

    /// Count `bytes` as spare when they fit below the soft limit, and say
    /// whether they were counted. A full cache drops an entry of its own
    /// first, or does not keep the new one. No spare fits while kept bytes
    /// are at the soft limit, so a cache the owner cannot work without is
    /// counted as kept.
    pub fn admitSpare(self: *Limiter, bytes: u64) bool {
        if (bytes > self.marks.soft -| (self.kept + self.spare)) return false;
        self.spare += bytes;
        return true;
    }

    /// Give back `bytes` of spare.
    pub fn releaseSpare(self: *Limiter, bytes: u64) void {
        std.debug.assert(bytes <= self.spare);
        self.spare -= bytes;
    }

    /// Turn `bytes` of spare into kept, as when work pins a cached copy. The
    /// bytes are already counted, so the answer is never `make_room`. The
    /// purpose's limit and the latch still apply, so the answer can be
    /// `wait` or `never`. A pinned copy is kept like any other byte.
    pub fn pin(self: *Limiter, purpose: Purpose, bytes: u64) Answer {
        std.debug.assert(bytes <= self.spare);
        const decided = self.decide(purpose, bytes);
        if (decided != .yes) return decided;
        self.spare -= bytes;
        self.kept += bytes;
        self.settle();
        return .yes;
    }

    /// Turn `bytes` of kept into spare, as when a pinned copy is let go.
    pub fn unpin(self: *Limiter, bytes: u64) void {
        std.debug.assert(bytes <= self.kept);
        self.kept -= bytes;
        self.spare += bytes;
        self.settle();
    }

    /// Spare bytes the owner drops now, without being asked by a request:
    /// those past the soft limit.
    pub fn owed(self: Limiter) u64 {
        return @min(self.spare, (self.kept + self.spare) -| self.marks.soft);
    }

    /// Kept bytes the owner works to free: those above the resume point,
    /// and none once it has reported that it is drained. While the limiter is
    /// not refusing, that work is the kind that loses nothing, such as a
    /// collection, and the owner may pace it. While the limiter is refusing
    /// the owner does it without delay, because only reaching the resume
    /// point or `reportDrained` ends refusing.
    pub fn excess(self: Limiter) u64 {
        return if (self.drained) 0 else self.kept -| self.marks.resume_at;
    }

    /// The owner is drained: what it expects to free without loss, within
    /// a time it sets, would not bring kept bytes to the resume point. Waiting for that point would
    /// then never end, so refusing ends as soon as kept bytes are below the
    /// soft limit. A store says so when a collection runs to its end, and
    /// calls `reportFreeable` after it if anything became freeable while it
    /// ran. A Host says so when the started work it expects to finish
    /// within that time keeps fewer bytes than kept bytes are above the
    /// resume point. Work that has run longer is bytes held at rest, so a
    /// peer that answers slowly or not at all holds new work back no longer
    /// than that. The limiter cannot see kept bytes become freeable, so this holds
    /// until the owner calls `reportFreeable`.
    ///
    /// A limiter that still refuses after this waits for kept bytes to fall
    /// below the soft limit, which started work that finishes may bring.
    /// Only when what the owner expects to free, counted the same way, would
    /// leave them at or above the soft limit does it take a loss: a Host
    /// ends a session, and a store tells its writer to delete.
    pub fn reportDrained(self: *Limiter) void {
        self.drained = true;
        self.settle();
    }

    /// The owner's last `reportDrained` may no longer be true. The owner
    /// says so whenever more may have become freeable, without having to
    /// know that it did. A store says so after every write it commits
    /// other than a collection's own, because a write can leave a record
    /// nothing reaches, and when a
    /// retention, a lease or a pending read ends. A Host says so when it
    /// starts work, because finishing that work gives bytes back, and when
    /// bytes it held at rest go back. Saying so too often costs only the
    /// work `excess` then names, and the next `reportDrained` ends it. A
    /// limiter that is refusing goes back to waiting for the resume point.
    pub fn reportFreeable(self: *Limiter) void {
        self.drained = false;
    }

    /// Replace the marks. Marks that leave kept and spare bytes past the new
    /// `remove_limit`, or a running collection more than its new room, are
    /// refused and change nothing. To lower a limit below the bytes in use,
    /// lower the soft and hard limits first, free room, then lower the rest.
    /// A `hard` lowered below kept bytes that are not garbage leaves
    /// removals only the room above those bytes, as `initHolding` says.
    ///
    /// The latch follows the new marks by its ordinary rule: refusing starts
    /// at the new soft limit, ends at the new resume point, or below the
    /// new soft limit once the owner is drained, and is otherwise as it was.
    pub fn setMarks(self: *Limiter, marks: Marks) error{MarksBelowUse}!void {
        std.debug.assert(marks.ordered());
        if (self.kept + self.spare > marks.remove_limit) return error.MarksBelowUse;
        if (self.collecting > marks.collectionRoom()) return error.MarksBelowUse;
        self.marks = marks;
        self.settle();
    }

    /// The answer kept bytes alone decide, before spare is looked at.
    fn decide(self: Limiter, purpose: Purpose, bytes: u64) Answer {
        // New work waits on the latch before its size is looked at.
        if (purpose == .new and self.refusing) return .{ .wait = self.kept - self.resumeLevel() };
        // A request for nothing counts nothing and otherwise always fits.
        if (bytes == 0) return .yes;
        const ceiling = purpose.ceiling(self.marks);
        if (bytes > ceiling) return .never;
        const over = self.kept -| (ceiling - bytes);
        return if (over != 0) .{ .wait = over } else .yes;
    }

    /// The most kept bytes at which refusing ends. A refusing limiter keeps
    /// more than this.
    fn resumeLevel(self: Limiter) u64 {
        return if (self.drained) self.marks.soft - 1 else self.marks.resume_at;
    }

    fn settle(self: *Limiter) void {
        if (self.kept >= self.marks.soft) {
            self.refusing = true;
        } else if (self.kept <= self.resumeLevel()) {
            self.refusing = false;
        }
    }
};
