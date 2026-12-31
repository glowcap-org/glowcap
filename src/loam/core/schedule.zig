//! When a store's scheduled collection takes its next step.
//!
//! A cycle is due when the records have grown by `growth` since the last one
//! finished, and also when a write to the store was refused for room: a full
//! store cannot grow, and a cycle is how its unreachable records give their
//! room back. A cycle is due too while the engine says the store is near its
//! soft limit, so room comes back before a write is refused. Refusals and a
//! near full store start no cycle while nothing since the last trace began
//! could have left a record unreachable, so a store full of records in use
//! traces once and then waits for one to be let go. A near full store whose
//! cycle freed nothing waits for twice as many such events before the next,
//! so a full store that still takes writes does not trace for each. A cycle
//! that frees a record, or a write refused for room, ends that wait.
//!
//! A step refused for room is tried again at once at half the size. The
//! smallest step waits for a commit or a capacity change. Other failures
//! wait for a commit or a write refused for room. Only a halved step is tried
//! again before the store's facts move, and halving ends at one, so a schedule
//! never spins.
//!
//! A halved step lasts until its cycle ends, because a whole step that is
//! refused starts the trace over. Only a refused smallest step is tried whole
//! again, once a commit has left fewer record bytes: no trace is running
//! then to lose.

pub const Schedule = struct {
    growth: u64,
    work: usize,
    /// The work limit of the next step, from one to `work`.
    step: usize,
    /// The record bytes and refusals when the last cycle finished.
    finished: struct { record_bytes: u64, refused_for_room: u64 },
    /// `Facts.could_orphan` when the last trace began.
    traced: ?u64 = null,
    /// How many cycles in a row finished and freed nothing, up to
    /// `most_fruitless`. A near full store starts its next cycle after two
    /// to this power events that could have left a record unreachable.
    fruitless: u6 = 0,
    /// What the last failed step waits for before it is tried again.
    waits: enum { nothing, room, write } = .nothing,
    /// The facts the last failed step left.
    failed: struct { revision: u64 = 0, record_bytes: u64 = 0, refused_for_room: u64 = 0 } = .{},
    /// The store started this schedule for a store near full, and no
    /// embedder chose its growth or step.
    own: bool = false,
    /// The attachment that runs the schedule, as a token only the hosting
    /// layer gives and reads. One attachment runs a schedule, and a verb
    /// from any other leaves it alone.
    holder: usize = 0,

    /// The schedule a store starts for itself: it counts no growth, so only
    /// a near full store or a refused write makes a cycle due.
    pub fn forRoom(work_limit: usize, now: Facts) Schedule {
        return .{
            .growth = ~@as(u64, 0),
            .work = work_limit,
            .step = work_limit,
            .finished = .{ .record_bytes = now.record_bytes, .refused_for_room = now.refused_for_room },
            .own = true,
        };
    }

    /// What a schedule reads from its store.
    pub const Facts = struct {
        revision: u64,
        record_bytes: u64,
        /// Writes other than collection steps that the engine refused for room.
        refused_for_room: u64,
        capacity_changed: bool = false,
        /// The engine's last answer said the store is near its soft limit.
        near_full: bool = false,
        /// Events that could have left a record unreachable.
        could_orphan: u64,
        /// A cycle is under way.
        running: bool,
        /// Records the cycle under way, or the last one, has freed.
        reclaimed: u64 = 0,
        /// The next step starts a trace: no cycle is under way, or the step
        /// erases the marks of one that starts over.
        traces: bool,
    };

    /// A capacity refusal carries the step the worker actually tried. An
    /// embedder can replace an automatic schedule while that step is out.
    pub const Cause = union(enum) { room: usize, other };

    /// The longest a near full store waits between cycles is two to this
    /// power events.
    pub const most_fruitless = 10;

    pub fn init(baseline_bytes: u64, growth_bytes: u64, work_limit: usize, now: Facts) error{InvalidLimits}!Schedule {
        if (baseline_bytes > now.record_bytes or growth_bytes == 0 or work_limit == 0) return error.InvalidLimits;
        return .{
            .growth = growth_bytes,
            .work = work_limit,
            .step = work_limit,
            .finished = .{ .record_bytes = baseline_bytes, .refused_for_room = now.refused_for_room },
        };
    }

    pub fn due(self: Schedule, now: Facts) bool {
        const committed = now.revision != self.failed.revision;
        switch (self.waits) {
            .nothing => {},
            .room => if (!committed and !now.capacity_changed) return false,
            .write => if (!committed and now.refused_for_room == self.failed.refused_for_room) return false,
        }
        // Events since the last trace began that could have left a record
        // unreachable.
        const since = if (self.traced) |traced| now.could_orphan -% traced else ~@as(u64, 0);
        return now.running or
            (now.refused_for_room != self.finished.refused_for_room and since != 0) or
            (now.near_full and since >> self.fruitless != 0) or
            now.record_bytes -| self.finished.record_bytes >= self.growth;
    }

    /// The work limit of the step a due schedule takes now.
    pub fn nextStep(self: Schedule, now: Facts) usize {
        return if (self.waits == .room and now.record_bytes < self.failed.record_bytes) self.work else self.step;
    }

    /// A step of `step` was prepared from `now`.
    pub fn began(self: *Schedule, now: Facts, step: usize) void {
        self.step = step;
        self.waits = .nothing;
        if (now.traces) self.traced = now.could_orphan;
    }

    /// The step that began committed and left `now`.
    pub fn finishedStep(self: *Schedule, now: Facts) void {
        if (now.running) return;
        self.fruitless = if (now.reclaimed != 0) 0 else @min(most_fruitless, self.fruitless + 1);
        self.finished = .{ .record_bytes = now.record_bytes, .refused_for_room = now.refused_for_room };
        self.step = self.work;
    }

    /// The step that began did not commit and left `now`.
    pub fn failedStep(self: *Schedule, now: Facts, cause: Cause) void {
        // A cycle that never began traced nothing.
        if (!now.running) self.traced = null;
        switch (cause) {
            .room => |attempted| {
                self.waitFor(if (attempted > 1) .nothing else .room, now);
                self.step = @min(self.work, @max(1, attempted / 2));
            },
            .other => self.waitFor(.write, now),
        }
    }

    /// No step could be prepared from `now`.
    pub fn failedPrepare(self: *Schedule, now: Facts) void {
        // The step it was to take stays the next one.
        self.step = self.nextStep(now);
        self.waitFor(.write, now);
    }

    fn waitFor(self: *Schedule, waits: @FieldType(Schedule, "waits"), now: Facts) void {
        self.waits = waits;
        self.failed = .{ .revision = now.revision, .record_bytes = now.record_bytes, .refused_for_room = now.refused_for_room };
    }
};
