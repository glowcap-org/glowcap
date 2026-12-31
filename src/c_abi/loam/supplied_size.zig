//! The size account of a store whose storage the embedding supplies. An
//! engine measures its own file. This storage is measured by its embedding,
//! which reports the bytes held and the most the storage allows. Between
//! reports the account adds every byte a write puts, and credits no byte a
//! write removes, so it never counts less than the last report plus what was
//! written since.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("loam_core");

/// The most a reported figure can be.
pub const most_bytes: u64 = std.math.maxInt(u64) / 4;

pub const SuppliedSize = @This();

/// A portable worker plans and settles its write off the Host thread.
/// Guard just the in-memory account against concurrent queries and
/// reports. No callback, allocation or I/O runs under this lock.
guard: std.atomic.Mutex = .unlocked,
/// Null until the embedding reports a size. A store with none has no limit.
account: ?core.size.Account = null,
/// The medium can have more room than the application allows the store.
quota: u64 = 0,
/// The embedding's last accepted measurement. Counted writes are compared
/// with it to decide when the medium needs to be measured again.
reported: u64 = 0,
/// The worker can have a confirmed receipt while the Host still has the
/// previous metadata. An origin estimate cannot undo that receipt.
record_bytes: u64 = 0,
/// Only the Store's one writer touches this total. The executor counts
/// puts across suspensions and clears it on finish. A Host settling an
/// abandoned write takes over only after joining that executor.
written: u64 = 0,
/// Only that writer changes the phase, under the guard for concurrent
/// reports and queries. Even an unmetered plan must finish before its
/// first report.
state: enum { evaluating, planned, refused } = .evaluating,

fn lock(self: *SuppliedSize) void {
    if (self.guard.tryLock()) return;
    // The portable single-threaded build cannot contend. On a threaded
    // target give a preempted worker a chance to finish the update.
    if (builtin.single_threaded) unreachable;
    for (0..64) |_| {
        std.atomic.spinLoopHint();
        if (self.guard.tryLock()) return;
    }
    while (!self.guard.tryLock()) std.Thread.yield() catch std.atomic.spinLoopHint();
}

/// Set the store limit within the storage quota. A store already over
/// its limit refuses adds until it has freed enough. Invalid limits or
/// a collection loan that no longer fits leave the account unchanged.
/// Return true when a collection step has more room to run.
pub fn report(self: *SuppliedSize, measured: u64, max_bytes: u64, quota_bytes: u64) error{ InvalidLimits, Busy }!bool {
    self.lock();
    defer self.guard.unlock();
    const used_bytes = @max(measured, self.record_bytes);
    if (self.state == .planned) return error.Busy;
    const limits: core.size.Limits = .under(max_bytes);
    // A store over its limits has room above what it holds and above what
    // a collection borrows, and a quarter of the range for each figure
    // keeps every such sum one the account can count.
    const quota = if (quota_bytes == 0) max_bytes else quota_bytes;
    if (used_bytes > most_bytes or max_bytes > quota or quota > most_bytes) return error.InvalidLimits;
    if (self.account) |*account| {
        // A transaction can fit the reserve and still hit the medium's
        // quota. Above soft, freeing space on the medium need not change
        // the reserve. Either kind of relief merits one more attempt.
        const used = account.used();
        const previous_quota = self.quota;
        const before = account.collectionRoom();
        try account.resize(limits);
        account.observe(used_bytes);
        self.quota = quota;
        self.reported = measured;
        // Compare signed headroom even when usage exceeds the quota.
        return account.collectionRoom() > before or quota + used > previous_quota + account.used();
    }
    var account: core.size.Account = try .init(limits);
    account.observe(used_bytes);
    self.account = account;
    self.quota = quota;
    self.reported = measured;
    return true;
}

/// After a write retires, ask the embedding to measure its medium again
/// on a storage refusal, at the soft limit, or after the count has moved
/// a sixty-fourth of capacity from the last accepted report. No I/O or
/// state change occurs here. A failed measurement leaves counted drift due.
pub fn needsMeasurement(self: *SuppliedSize, refused: bool) bool {
    self.lock();
    defer self.guard.unlock();
    if (refused) return true;
    const account = if (self.account) |*held| held else return false;
    const standing_now = account.standing();
    const moved = @max(standing_now.used, self.reported) - @min(standing_now.used, self.reported);
    return standing_now.addsRefused() or moved >= standing_now.limits.limit / 64;
}

/// The smallest capacity the embedding can report, even for its first report.
pub fn leastCapacity(self: *SuppliedSize) error{Busy}!u64 {
    self.lock();
    defer self.guard.unlock();
    if (self.state == .planned) return error.Busy;
    return if (self.account) |*account| account.leastCapacity() else core.size.Limits.least_capacity;
}

/// Where the store stands, or null before the first report.
pub fn standing(self: *SuppliedSize) ?core.size.Standing {
    self.lock();
    defer self.guard.unlock();
    return if (self.account) |*account| account.standing() else null;
}

/// Count the batch the evaluation finished, of `kind`, leaving `next`. A
/// refusal counts nothing, and `outcomeFor` turns the abort that follows into
/// the refusal for room.
pub fn admit(self: *SuppliedSize, ticket: core.Ticket, kind: core.size.Kind, next: core.Metadata) error{StorageCapacity}!?core.size.Standing {
    self.lock();
    defer self.guard.unlock();
    self.state = .planned;
    const account = if (self.account) |*held| held else return null;
    return account.prepare(ticket, kind, account.used() +| self.written, next.collection.phase == .idle) catch |err| {
        self.state = .refused;
        return err;
    };
}

pub fn proposed(self: *SuppliedSize) ?core.size.Standing {
    self.lock();
    defer self.guard.unlock();
    return if (self.account) |*account| account.proposed() else null;
}

/// The executor reads its own admission result before settlement.
/// Concurrent observers can read the phase but never write it.
pub fn outcomeFor(self: *const SuppliedSize, outcome: u32) u32 {
    return if (self.state == .refused and outcome == 1) 3 else outcome;
}

/// Finish only after the caller's outcome has been validated. An aborted
/// recovery keeps the proposal for the next read of the receipt.
pub fn finish(self: *SuppliedSize, result: core.Outcome) void {
    self.written = 0;
    switch (result) {
        .committed => |receipt| self.resolve(.{ .committed = receipt }),
        .unchanged => self.resolve(.unchanged),
        .unknown => {},
    }
}

pub fn resolve(self: *SuppliedSize, resolution: core.Resolution) void {
    self.lock();
    defer self.guard.unlock();
    self.state = .evaluating;
    if (resolution == .committed) self.record_bytes = resolution.committed.metadata.record_bytes;
    if (self.account) |*account| account.settle(resolution == .committed);
}
