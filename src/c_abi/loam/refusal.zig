//! Refusal projection for the Loam C boundary: an error's C return code, with
//! its name recorded for the last-error slot.

const shared = @import("c_abi_shared");

pub fn code(err: anyerror) i32 {
    shared.setLastError("loam: {s}", .{@errorName(err)});
    return codeOf(err);
}

/// The C return code for `err` alone, without recording it, so a comptime
/// check can read the mapping.
pub fn codeOf(err: anyerror) i32 {
    return switch (err) {
        error.NullPointer => shared.GLOWCAP_ERR_NULL_POINTER,
        error.Busy, error.CustodyUnavailable, error.RecordUnloaded, error.PendingRead, error.ReaderCapacity, error.StartupPending, error.WriteWouldBlock => shared.GLOWCAP_ERR_WOULD_BLOCK,
        error.OutOfMemory, error.Overflow => shared.GLOWCAP_ERR_INTERNAL,
        // The engine stopped admitting work, so close and reopen it.
        error.StorageFailure, error.OpenOutcomeUnknown, error.ReopenRequired, error.Closed => shared.GLOWCAP_ERR_IO,
        // The engine is full until it grows.
        error.StorageCapacity, error.TransactionCapacity => shared.GLOWCAP_ERR_IO,
        error.Corrupt => @import("mod.zig").GLOWCAP_LOAM_ERR_CORRUPT,
        error.Gone, error.MissingStore, error.FileNotFound => shared.GLOWCAP_ERR_NOT_FOUND,
        error.RecoveryRequired, error.OutcomeUnknown => @import("mod.zig").GLOWCAP_LOAM_ERR_RECOVERY_REQUIRED,
        error.StaleCompletion, error.WorkerNotRetired => @import("mod.zig").GLOWCAP_LOAM_ERR_STALE_COMPLETION,
        error.Denied, error.Paused, error.Revoked, error.OutOfScope, error.CeilingExceeded, error.DelegationDenied => @import("mod.zig").GLOWCAP_LOAM_ERR_DENIED,
        // A batch written against a revision or incarnation the store has left changed nothing.
        error.WriteNotCommitted, error.RevisionConflict, error.StaleWriter => @import("mod.zig").GLOWCAP_LOAM_ERR_UNCHANGED,
        error.ApplicationRefused, error.MissingReply => @import("mod.zig").GLOWCAP_LOAM_ERR_APPLICATION,
        // A staged batch, record, name, or size the store's schemas and the engine's limits refuse.
        error.DanglingReference, error.DuplicateMutation, error.ForeignObject, error.InvalidBatch, error.InvalidLimits, error.InvalidRecord, error.KeyTooLong, error.NameChanged, error.NameCollision, error.NameTooLong, error.RecordTooLarge, error.Rooted, error.UnsupportedSchema, error.ValueTooLarge => shared.GLOWCAP_ERR_INVALID_ARGUMENT,
        // The file a disk engine reopened is not a store this build reads.
        error.ForeignDatabase, error.UnsupportedVersion => shared.GLOWCAP_ERR_INVALID_ARGUMENT,
        else => shared.GLOWCAP_ERR_INVALID_ARGUMENT,
    };
}
