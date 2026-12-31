//! The size limit an engine holds its store to, and the rule every commit
//! passes. An engine measures the bytes it holds and keeps one `Account`.
//! The backend reads the measure when a write transaction begins and again
//! after the batch is applied, and the account says whether that growth is
//! allowed for the kind of batch it is.
//!
//! There are four kinds of batch, and each has room the kind before it
//! cannot use. A batch that adds data is refused once the store holds its
//! soft limit and never takes it past the hard limit. A removal its writer
//! declared, such as a revoke, writes more than it frees and may go halfway
//! into the room kept for removals. A batch that leaves the store no more
//! record bytes and no more records than it held, and takes no new name,
//! may use all of that room, because an engine can
//! need pages to delete. A collection uses the room free below the soft
//! limit and then room at the top which nothing else uses. So a store that
//! adds have filled still revokes, one that revokes have filled still
//! deletes, and one that deletes have filled still collects.
const std = @import("std");
const Ticket = @import("transaction.zig").Ticket;
const pressure = @import("foundation").pressure;

/// A store's size limit, in bytes of its engine's measure.
pub const Limits = struct {
    /// A batch that adds data is refused while the store holds this much.
    soft: u64,
    /// No batch that adds data takes the store past this.
    hard: u64,
    /// No batch but a collection takes the store past this. A declared
    /// removal stops halfway between `hard` and this.
    removal: u64,
    /// Nothing passes this. The room between `removal` and this is a
    /// collection's own, for a store whose other room is used.
    limit: u64,
    /// Bytes the store's medium holds back past `limit` for the pages a
    /// delete needs. One batch has `Account.held_back_share` of them.
    held_back: u64 = 0,

    const growth_divisor = 8;
    /// One byte for growth is enough to keep the soft and hard limits apart.
    pub const least_capacity = growth_divisor;

    /// The limits for a store of `max_bytes`. An eighth is kept for one
    /// batch's growth, a sixteenth for removals and a sixteenth for
    /// collection.
    pub fn under(max_bytes: u64) Limits {
        const eighth = max_bytes / growth_divisor;
        return .{
            .soft = max_bytes -| 2 * eighth,
            .hard = max_bytes - eighth,
            .removal = max_bytes - eighth / 2,
            .limit = max_bytes,
        };
    }

    /// `under`, for an engine that holds `reserve_bytes` of `max_bytes` back
    /// from every limit, as pages a delete needs to run. A small store holds
    /// back a quarter.
    pub fn underReserving(max_bytes: u64, reserve_bytes: u64) Limits {
        const held_back = @min(reserve_bytes, max_bytes / 4);
        var limits: Limits = .under(max_bytes - held_back);
        limits.held_back = held_back;
        return limits;
    }

    fn marks(self: Limits) error{InvalidLimits}!pressure.Marks {
        return pressure.Marks.init(self.soft, self.hard, self.removal, self.limit) catch error.InvalidLimits;
    }
};

/// The bytes a store held against its limits when its engine last measured.
pub const Standing = struct {
    used: u64,
    limits: Limits,
    /// The limiter tests kept bytes. Include the collection's loan to
    /// express that same threshold in total bytes, like `used`.
    soft: u64,

    /// The store holds enough that one more batch of the size the limits
    /// keep room for could reach the soft limit. A collection that starts
    /// here gives room back before an add is refused.
    pub fn nearFull(self: Standing) bool {
        return self.used >= self.soft -| (self.limits.hard - self.limits.soft);
    }

    /// A batch that adds data is refused.
    pub fn addsRefused(self: Standing) bool {
        return self.used >= self.soft;
    }
};

/// What a batch does to the size of the store. `Batch.Evaluation.kind`
/// decides it.
pub const Kind = enum {
    /// The batch leaves the store more records or more record bytes than
    /// it held, or takes a new name.
    adds,
    /// The same, and its writer declared it a removal, as a revoke is.
    removes,
    /// The batch leaves the store no more records and no more record bytes
    /// than it held, and takes no new name: it deletes records or replaces
    /// them with ones no larger.
    shrinks,
    /// The batch is a step of a collection.
    collects,
};

/// One engine's count of its store against its limits. The engine's measure
/// is the authority for the bytes held, and the account follows it.
pub const Account = struct {
    limits: Limits,
    limiter: pressure.Limiter,
    /// The last batch admitted was a collection step. An engine can count
    /// pages a batch freed until its transaction ends, and bytes found freed
    /// at the next measure are that batch's.
    collected: bool = false,
    /// The bytes the store's medium holds it to, as the room on its disk
    /// does, or null for limits that are the store's own. A store past its
    /// hard limit then has room only up to its limits, and a delete has what
    /// the medium holds past them.
    wall: ?u64 = null,
    // Only the count and the lifted marks can change in a transaction.
    // Keep the proposal separate until the writer knows what landed.
    pending: ?struct { ticket: Ticket, limiter: pressure.Limiter, collected: bool } = null,

    pub fn init(limits: Limits) error{InvalidLimits}!Account {
        return .{ .limits = limits, .limiter = .init(try limits.marks()) };
    }

    /// Prepare one writer's charge. Until the receipt is known a query
    /// still sees the committed measure, including any collection loan.
    pub fn prepare(self: *Account, ticket: Ticket, kind: Kind, measured: u64, finishes_cycle: bool) error{StorageCapacity}!Standing {
        std.debug.assert(self.pending == null);
        var next = self.*;
        try next.admit(kind, measured);
        if (kind == .collects and finishes_cycle) next.endCollection();
        self.pending = .{ .ticket = ticket, .limiter = next.limiter, .collected = next.collected };
        return next.standing();
    }

    /// A receipt from the preceding batch can still be on disk. Only
    /// recovery of the fenced writer may decide this charge.
    pub fn checkTicket(self: *const Account, ticket: Ticket) error{StaleCompletion}!void {
        const pending = self.pending orelse return;
        if (!std.meta.eql(ticket, pending.ticket)) return error.StaleCompletion;
    }

    /// A recovery read that finds a receipt also recovers its charge.
    pub fn proposed(self: *const Account) Standing {
        const pending = self.pending orelse return self.standing();
        return self.standingFor(&pending.limiter);
    }

    /// Settle before releasing the writer. An uncertain write leaves
    /// this decision to recovery under the same exclusive admission.
    pub fn settle(self: *Account, committed: bool) void {
        const pending = self.pending orelse return;
        if (committed) {
            self.limiter = pending.limiter;
            self.collected = pending.collected;
        }
        self.pending = null;
    }

    /// The smallest capacity `Limits.under` can divide while covering the
    /// collection's loan. One sixteenth goes to collection.
    pub fn leastCapacity(self: *const Account) u64 {
        return @max(Limits.least_capacity, self.limiter.collecting *| (2 * Limits.growth_divisor));
    }

    /// The first whole page capacity whose standard collection room
    /// covers today's loan, allowing for a reserve of at most a quarter.
    /// Saturate if a custom limit allowed a loan no standard capacity on
    /// this target can cover.
    pub fn collectionFloor(self: *const Account, reserve: usize, page: usize) usize {
        const need: usize = @intCast(@min(std.math.maxInt(usize), self.leastCapacity()));
        const bytes = need +| @min(reserve, (need -| 1) / 3);
        return bytes +| ((page - bytes % page) % page);
    }

    /// The bytes last measured.
    pub fn used(self: *const Account) u64 {
        return self.limiter.total();
    }

    /// Where the store stands now, for whoever reads it off the engine's
    /// thread.
    pub fn standing(self: *const Account) Standing {
        return self.standingFor(&self.limiter);
    }

    fn standingFor(self: *const Account, limiter: *const pressure.Limiter) Standing {
        return .{ .used = limiter.total(), .limits = self.limits, .soft = limiter.marks.soft +| limiter.collecting };
    }

    /// The store holds `measured` bytes as a write transaction begins. A
    /// store that holds more than was counted, as one does when it opens,
    /// is counted as it stands. One that holds more than its hard limit
    /// keeps the same room for deletes and collection above what it held
    /// then, until it is back under that limit. So a store opened over its
    /// limits can do the work that frees, all the way down.
    pub fn observe(self: *Account, measured: u64) void {
        const counted = self.used();
        if (measured > counted) return self.hold(measured - self.limiter.collecting);
        const freed = counted - measured;
        if (self.collected) self.giveBack(freed) else self.giveBackKept(freed);
    }

    /// Take new `limits`, as an engine does when its store is resized. A
    /// store that holds more than the new hard limit keeps room above what
    /// it holds, as `observe` gives it, and comes under the new limits as
    /// it frees. An engine refuses a size its rows or file cannot fit
    /// before it asks. Limits `takes` refuses change nothing.
    pub fn resize(self: *Account, limits: Limits) error{ InvalidLimits, Busy }!void {
        try self.takes(limits);
        // A store already held past its hard limit keeps the room it was
        // given there, measured from where it stood then. So limits that
        // change often give it no more room each time.
        const lifted = if (self.wall != null) 0 else self.limiter.marks.remove_limit - self.limits.removal;
        const kept = self.limiter.kept;
        const from = if (lifted == 0) kept else @min(kept, self.limits.hard + lifted);
        self.limits = limits;
        self.wall = null;
        self.holdFrom(kept, from);
    }

    /// Hold the store to `limits` when they differ from the ones it has,
    /// as a disk engine does before each write. Limits with a `wall` are
    /// the room its disk has left, and they hold at once, whatever a
    /// collection has borrowed. The wall is the bytes the engine itself
    /// refuses to pass, no less than the limits' own. Limits that are the
    /// store's own again are taken as `resize` takes them, once a running
    /// collection's cycle allows.
    pub fn follow(self: *Account, limits: Limits, wall: ?u64) error{InvalidLimits}!void {
        if (std.meta.eql(wall, self.wall) and std.meta.eql(limits, self.limits)) return;
        if (wall == null) return self.resize(limits) catch |err| switch (err) {
            error.Busy => {},
            error.InvalidLimits => error.InvalidLimits,
        };
        _ = try limits.marks();
        self.limits = limits;
        self.wall = @max(wall.?, limits.limit);
        self.hold(self.limiter.kept);
    }

    /// Whether `resize` takes `limits`. Limits out of order refuse
    /// `error.InvalidLimits`. A collection that has borrowed more than the
    /// limits give one refuses `error.Busy`, which clears when its cycle
    /// ends. An engine asks before it changes its own capacity.
    pub fn takes(self: *const Account, limits: Limits) error{ InvalidLimits, Busy }!void {
        const marks = try limits.marks();
        if (self.pending != null) return error.Busy;
        if (self.limiter.collecting > marks.collectionRoom()) return error.Busy;
    }

    /// Count `kept` bytes under the limits. Bytes past the hard limit move
    /// the removal limit and the collection's room up by as much.
    fn hold(self: *Account, kept: u64) void {
        self.holdFrom(kept, kept);
    }

    /// `hold`, for a store that went past its hard limit when it kept
    /// `from` bytes. Its room is measured from there, and the removal limit
    /// is never left below what the store keeps.
    fn holdFrom(self: *Account, kept: u64, from: u64) void {
        // The limits were checked when they were set.
        var marks = self.limits.marks() catch unreachable;
        if (self.wall) |wall| {
            // The marks hold `kept` and what the collection borrowed.
            return self.limiter.recount(walledMarks(marks, kept, self.limiter.collecting, wall), kept) catch unreachable;
        }
        const over = @max(from -| marks.hard, kept -| marks.remove_limit);
        // At the word limit the two lifted marks can saturate together.
        // Keep every byte already on loan in the collection's room.
        marks.remove_limit = @min(marks.remove_limit +| over, std.math.maxInt(u64) - self.limiter.collecting);
        marks.capacity +|= over;
        // The marks hold `kept` and leave the collection's room as it was.
        self.limiter.recount(marks, kept) catch unreachable;
    }

    /// `marks` for a store that keeps `kept` bytes and whose limit its
    /// medium cannot pass. Past its hard limit the store has the room up to
    /// that limit for deletes, less what a collection has borrowed, and a
    /// collection has no more. A delete also has the bytes the medium holds
    /// back past the limits, up to `wall`, since those are kept for the
    /// pages a delete needs. One batch has `held_back_share` of them. A
    /// medium gives the pages a batch freed to the batch after the next, so
    /// a batch that took them all would leave the next delete none, and no
    /// later commit to free any.
    /// One batch in so many has the bytes a medium holds back. A batch
    /// that writes no more than its share leaves the next one a share while
    /// at least two are free or about to be, and a store comes to those
    /// bytes with all of them free.
    pub const held_back_share = 4;

    fn walledMarks(marks: pressure.Marks, kept: u64, collecting: u64, wall: u64) pressure.Marks {
        var held = marks;
        const lifted = held.remove_limit +| (kept -| held.hard);
        // Both the ordinary room and the reserve share a disk with the
        // pages a running collection has already borrowed.
        const kept_back = @min(wall -| collecting, kept +| (wall - marks.capacity) / held_back_share);
        held.remove_limit = @max(@max(kept, 2), @min(lifted, held.capacity -| collecting), kept_back);
        // A medium that shrank under a running collection holds what the
        // store already keeps, and gives no room past it.
        held.capacity = @max(held.capacity, held.remove_limit +| collecting);
        held.hard = @min(held.hard, held.remove_limit);
        held.soft = @min(held.soft, held.hard - 1);
        return held;
    }

    /// The batch of `kind` would leave the store holding `measured` bytes.
    /// Growth the kind is not allowed refuses `error.StorageCapacity` and
    /// counts nothing.
    pub fn admit(self: *Account, kind: Kind, measured: u64) error{StorageCapacity}!void {
        const counted = self.used();
        const growth = measured -| counted;
        // The ceiling is the store's own, not one `hold` moved: a store
        // that holds more than it has room only for work that leaves it no
        // larger.
        const declared_ceiling = self.limits.removal - (self.limits.removal - self.limits.hard + 1) / 2;
        const answer: pressure.Answer = switch (kind) {
            // An add is new work: it waits from the soft limit until the
            // store is back under it. It waits
            // even when the engine has room for it in pages it already
            // holds, so a full store answers the same on every engine.
            .adds => self.limiter.admit(.new, growth),
            .removes => self.limiter.admitUnder(.remove, growth, declared_ceiling),
            .shrinks => self.limiter.admitUnder(.remove, growth, self.shrinkCeiling(counted)),
            .collects => self.admitCollection(growth),
        };
        if (answer != .yes) return error.StorageCapacity;
        self.collected = kind == .collects;
        if (measured >= counted) return;
        const freed = counted - measured;
        // A writer's batch frees bytes the store kept, and only what is
        // left over was a collection's.
        if (kind == .collects) self.giveBack(freed) else self.giveBackKept(freed);
    }

    /// The most a store that holds `counted` bytes keeps after a batch that
    /// shrinks it. The room a store past its hard limit is given can reach
    /// into the bytes its medium holds back, and one batch has a share of
    /// those, as under a wall.
    fn shrinkCeiling(self: *const Account, counted: u64) u64 {
        const held_back = self.limits.held_back;
        if (held_back == 0 or self.wall != null) return self.limiter.marks.remove_limit;
        const limit = self.limits.limit;
        return @min(limit +| held_back, @max(counted, limit) +| held_back / held_back_share);
    }

    fn sharedRoom(self: *const Account) u64 {
        return (self.limiter.marks.soft - 1) -| self.limiter.kept;
    }

    /// How much a collection step may add, even in a store over its limit.
    pub fn collectionRoom(self: *const Account) u64 {
        const reserved = self.limiter.marks.collectionRoom() - self.limiter.collecting;
        return self.sharedRoom() + reserved;
    }

    /// A collection step takes the room free below the soft limit first,
    /// and its own room for the rest. So a store with room collects however
    /// many records it marks, and a full one still has the collection's
    /// room. The step stops one byte short of the soft limit, so a
    /// collection alone never makes the store refuse an add, and it leaves
    /// the room above for the adds, revokes and deletes that room is for.
    fn admitCollection(self: *Account, growth: u64) pressure.Answer {
        const limiter = &self.limiter;
        const shared = @min(growth, self.sharedRoom());
        const answer = limiter.admitCollecting(growth - shared);
        if (answer != .yes) return answer;
        // The room below the soft limit holds the shared bytes.
        if (limiter.admit(.remove, shared) != .yes) unreachable;
        return .yes;
    }

    /// A collection cycle ended. What it borrowed and did not give back the
    /// store keeps, so the next cycle has all of the collection's room. The
    /// limits stay where they are when they hold it, so a cycle moves them
    /// only for a store its leftovers put past its removal limit.
    pub fn endCollection(self: *Account) void {
        const left = self.limiter.collecting;
        self.limiter.releaseCollecting(left);
        const kept = self.limiter.kept + left;
        if (self.wall != null) return self.hold(kept);
        self.limiter.recount(self.limiter.marks, kept) catch self.hold(kept);
    }

    /// Bytes a collection borrowed are the first given back, because the
    /// marks it wrote are the first rows a finished collection deletes.
    fn giveBack(self: *Account, bytes: u64) void {
        const borrowed = @min(bytes, self.limiter.collecting);
        self.limiter.releaseCollecting(borrowed);
        self.giveBackKept(bytes - borrowed);
    }

    fn giveBackKept(self: *Account, bytes: u64) void {
        const kept = @min(bytes, self.limiter.kept);
        self.limiter.release(kept);
        self.limiter.releaseCollecting(bytes - kept);
        if (self.wall != null) return self.hold(self.limiter.kept);
        // Marks that `hold` moved stay until the store is under its hard
        // limit. Its own limits hold what it keeps then, and the
        // collection's room is the same size.
        if (self.limiter.kept > self.limits.hard) return;
        self.limiter.setMarks(self.limits.marks() catch unreachable) catch unreachable;
    }
};
