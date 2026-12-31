//! The size account of a store whose storage the embedding supplies. An
//! engine measures its own file. This storage is measured by its embedding,
//! which reports the bytes held and the most the storage allows. Between
//! reports the account adds every byte a write puts, and credits no byte a
//! write removes, so it never counts less than the last report plus what was
//! written since.
const std = @import("std");

/// The most a reported figure can be.
pub const most_bytes: u64 = std.math.maxInt(u64) / 4;
const core = @import("loam_core");

pub const SuppliedSize = @This();

/// Null until the embedding reports a size. A store with none has no limit.
account: ?core.size.Account = null,
/// The key and value bytes the write being evaluated has put.
written: u64 = 0,
/// The write being evaluated was refused for room.
refused: bool = false,

/// The storage holds `used_bytes` and allows `max_bytes`. The embedding is
/// the authority for both, so a store that holds more than the limits allow
/// takes them and refuses adds until it has freed enough. Limits out of
/// order refuse `error.InvalidLimits`, and a collection that has borrowed
/// more than they give one refuses `error.Busy`. Neither changes anything.
pub fn report(self: *SuppliedSize, used_bytes: u64, max_bytes: u64) error{ InvalidLimits, Busy }!void {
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
pub fn standing(self: *const SuppliedSize) ?core.size.Standing {
    return if (self.account) |*account| account.standing() else null;
}

/// Count the batch the evaluation finished, of `kind`, leaving `next`. A
/// refusal counts nothing, and `settle` turns the abort that follows into
/// the refusal for room.
pub fn admit(self: *SuppliedSize, kind: core.size.Kind, next: core.Metadata) error{StorageCapacity}!?core.size.Standing {
    const account = if (self.account) |*held| held else return null;
    return core.backend.admitApplied(account, kind, next, account.used() +| self.written) catch |err| {
        self.refused = true;
        return err;
    };
}

/// The outcome to settle a write with, given the one its transaction
/// reported. It ends the write's count.
pub fn settle(self: *SuppliedSize, outcome: u32) u32 {
    defer self.* = .{ .account = self.account };
    return if (self.refused and outcome == 1) 3 else outcome;
}
