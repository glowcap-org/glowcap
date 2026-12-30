//! The size account of a store whose storage the embedding supplies. An
//! engine measures its own file. This storage is measured by its embedding,
//! which reports the bytes held and the most the storage allows. Between
//! reports the account adds every byte a write puts, and credits no byte a
//! write removes, so it never counts less than the last report plus what was
//! written since.
const std = @import("std");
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
/// The key and value bytes the write being evaluated has put.
written: u64 = 0,
/// Even an unmetered plan must finish before accepting its first report.
state: enum { evaluating, planned, refused } = .evaluating,

fn lock(self: *SuppliedSize) void {
    while (!self.guard.tryLock()) std.atomic.spinLoopHint();
}

/// The storage holds `used_bytes` and allows `max_bytes`. The embedding is
/// the authority for both, so a store that holds more than the limits allow
/// takes them and refuses adds until it has freed enough. Limits out of
/// order refuse `error.InvalidLimits`, and a collection that has borrowed
/// more than they give one refuses `error.Busy`. Neither changes anything.
pub fn report(self: *SuppliedSize, used_bytes: u64, max_bytes: u64) error{ InvalidLimits, Busy }!void {
    self.lock();
    defer self.guard.unlock();
    if (self.state == .planned) return error.Busy;
    const limits: core.size.Limits = .under(max_bytes);
    // A store over its limits has room above what it holds and above what
    // a collection borrows, and a quarter of the range for each figure
    // keeps every such sum one the account can count.
    if (used_bytes > most_bytes or max_bytes > most_bytes) return error.InvalidLimits;
    if (self.account) |*account| {
        try account.resize(limits);
        account.observe(used_bytes);
        return;
    }
    var account: core.size.Account = try .init(limits);
    account.observe(used_bytes);
    self.account = account;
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

pub fn outcomeFor(self: *const SuppliedSize, outcome: u32) u32 {
    return if (self.state == .refused and outcome == 1) 3 else outcome;
}

/// Finish only after the caller's outcome has been validated. An aborted
/// recovery keeps the proposal for the next read of the receipt.
pub fn finish(self: *SuppliedSize, result: core.Outcome) void {
    self.written = 0;
    if (result != .unknown) self.resolve(result == .committed);
}

pub fn resolve(self: *SuppliedSize, committed: bool) void {
    self.lock();
    defer self.guard.unlock();
    self.state = .evaluating;
    if (self.account) |*account| account.settle(committed);
}
