//! Refusal projection for the Loam C boundary: an error's C return code, with
//! its name recorded for the last-error slot.

const shared = @import("c_abi_shared");
const Failure = @import("loam_core").backend.Failure;
const mod = @import("mod.zig");

pub fn code(err: anyerror) i32 {
    shared.setLastError("loam: {s}", .{@errorName(err)});
    return codeOf(err);
}

/// The C return code for `err` alone, without recording it, so a comptime
/// check can read the mapping. A storage contract name takes its code from
/// `failureCode`, and every other name from `otherCode`.
pub fn codeOf(err: anyerror) i32 {
    if (contract(err)) |failure| return failureCode(failure);
    return otherCode(err) orelse shared.GLOWCAP_ERR_INVALID_ARGUMENT;
}

/// `err` as a member of the storage contract, found by comparing error values.
fn contract(err: anyerror) ?Failure {
    inline for (@typeInfo(Failure).error_set.error_names.?) |name| {
        if (err == @field(Failure, name)) return @field(Failure, name);
    }
    return null;
}

/// Every contract name has a code, so a name added to `Failure` does not
/// compile until it has one here.
fn failureCode(failure: Failure) i32 {
    return switch (failure) {
        error.Busy, error.ReaderCapacity, error.WriteWouldBlock => shared.GLOWCAP_ERR_WOULD_BLOCK,
        error.OutOfMemory, error.Overflow => shared.GLOWCAP_ERR_INTERNAL,
        // The engine stopped admitting work, so close and reopen it.
        error.StorageFailure, error.ReopenRequired, error.Closed => shared.GLOWCAP_ERR_IO,
        // The store has no room for this write. Nothing is broken.
        error.StorageCapacity => mod.GLOWCAP_LOAM_ERR_FULL,
        // One transaction is larger than the engine takes.
        error.TransactionCapacity => shared.GLOWCAP_ERR_IO,
        error.Corrupt => mod.GLOWCAP_LOAM_ERR_CORRUPT,
        error.Gone, error.MissingStore => shared.GLOWCAP_ERR_NOT_FOUND,
        error.RecoveryRequired => mod.GLOWCAP_LOAM_ERR_RECOVERY_REQUIRED,
        error.StaleCompletion => mod.GLOWCAP_LOAM_ERR_STALE_COMPLETION,
        // A batch written against a revision or incarnation the store has left changed nothing.
        error.RevisionConflict, error.StaleWriter => mod.GLOWCAP_LOAM_ERR_UNCHANGED,
        // A staged batch, record, name, or size the store's schemas and the engine's limits refuse.
        error.DanglingReference, error.DuplicateMutation, error.ForeignObject, error.InvalidBatch, error.InvalidLimits, error.InvalidRecord, error.KeyTooLong, error.NameChanged, error.NameCollision, error.NameTooLong, error.RecordTooLarge, error.Rooted, error.UnsupportedSchema, error.ValueTooLarge => shared.GLOWCAP_ERR_INVALID_ARGUMENT,
        // The file a disk engine reopened is not a store this build reads.
        error.ForeignDatabase, error.UnsupportedVersion => shared.GLOWCAP_ERR_INVALID_ARGUMENT,
    };
}

/// Names outside the storage contract that have their own code, or null.
fn otherCode(err: anyerror) ?i32 {
    return switch (err) {
        error.NullPointer => shared.GLOWCAP_ERR_NULL_POINTER,
        // Each clears at its own event: another process releases the directory,
        // the adapter loads the row, the read lands, a lease or read in flight
        // is released (the caller's own leases can fill the cache), or startup finishes.
        error.CustodyUnavailable, error.RecordUnloaded, error.PendingRead, error.ResidentCapacity, error.StartupPending => shared.GLOWCAP_ERR_WOULD_BLOCK,
        error.OpenOutcomeUnknown => shared.GLOWCAP_ERR_IO,
        error.FileNotFound => shared.GLOWCAP_ERR_NOT_FOUND,
        error.OutcomeUnknown => mod.GLOWCAP_LOAM_ERR_RECOVERY_REQUIRED,
        error.WorkerNotRetired => mod.GLOWCAP_LOAM_ERR_STALE_COMPLETION,
        error.Denied, error.Paused, error.Revoked, error.OutOfScope, error.CeilingExceeded, error.DelegationDenied => mod.GLOWCAP_LOAM_ERR_DENIED,
        error.WriteNotCommitted => mod.GLOWCAP_LOAM_ERR_UNCHANGED,
        error.ApplicationRefused, error.MissingReply => mod.GLOWCAP_LOAM_ERR_APPLICATION,
        else => null,
    };
}

// Each name has one code: no contract name reaches `otherCode`.
comptime {
    @setEvalBranchQuota(20_000);
    for (@typeInfo(Failure).error_set.error_names.?) |name| {
        if (otherCode(@field(Failure, name)) != null) @compileError("loam refusal maps " ++ name ++ " outside failureCode");
    }
}
