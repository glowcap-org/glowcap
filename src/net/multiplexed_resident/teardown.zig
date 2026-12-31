//! Nonblocking teardown result shared by resident connections and listeners.

const foundation = @import("foundation");
const carrier_failure = @import("../carrier_failure.zig");

/// Who receives the provider's close result. `awaited` names a caller that
/// re-asks until the outcome is `complete` or `failed`, so a resident may keep
/// the provider's handle open and publish `ev_closed` when a later call can
/// claim the result. `no_wait` names no waiting caller. The resident may
/// consume the result itself or leave it to the runtime's diagnostic sink.
/// A close may answer `pending` while admitted bytes drain. The caller asks
/// again after the resident's next record.
/// `after_abort` is an awaited close of a terminal frame. A stream that
/// supports ending writes may discard input to EOF under the same deadline.
pub const CloseMode = enum { no_wait, awaited, after_abort };

/// One teardown attempt. `pending` means the resident retained the subject and
/// will publish its existing readiness identity when a later call can claim
/// the terminal outcome.
pub const Outcome = union(enum) {
    complete,
    pending,
    failed: carrier_failure.Report,

    /// Project a teardown at a seam that wants only the cause chain, or
    /// cannot retain a readiness owner. Pending there is a provider-contract
    /// failure, never successful cleanup.
    pub fn requireComplete(self: Outcome) ?foundation.FailureChain {
        return switch (self) {
            .complete => null,
            .pending => foundation.FailureChain.init(error.ProviderContract),
            .failed => |reported| reported.chain,
        };
    }
};
