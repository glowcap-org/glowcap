//! The shutdown a closing runtime asks of the residents it leases.
//!
//! A provider package's release joins whatever its resident still runs: a
//! foreign runtime's close, writers sending their last bytes. The close asks
//! each leased resident to end that work first and waits for its record, so
//! the release that follows returns at once. A release that arrives while a
//! shutdown is still pending joins the work as it always did.

const net = @import("net");

const runtime = @import("../host_runtime.zig");
const failures = @import("failures.zig");

const HostRuntime = runtime.HostRuntime;

/// Whether the close has retired every connection, dial, and pending listener
/// the residents carried.
pub fn carriersRetired(self: *const HostRuntime) bool {
    return self.core.lifecyclePhase() == .closed and
        self.pending_opens.items.len == 0 and self.pending_listeners.items.len == 0 and
        self.open_wire_count == 0 and self.closing_claims.count() == 0;
}

/// Whether the close still waits on a resident's shutdown. A terminal failure
/// ends resident service, so no record could settle one and the package
/// release joins it.
pub fn owed(self: *const HostRuntime) bool {
    if (self.terminal_failure != null) return false;
    for (self.residents.items) |registered| switch (registered.shutdown) {
        .owed, .pending => return true,
        .none, .settled => {},
    };
    return false;
}

/// Whether a leased resident can be asked now: the close has retired its
/// carriers and the listeners the runtime owns. A listener whose stop is
/// still pending holds the ask until its record removes it.
pub fn due(self: *const HostRuntime) bool {
    if (self.terminal_failure != null or !carriersRetired(self) or self.active_listeners.count() != 0) return false;
    for (self.residents.items) |registered| if (registered.shutdown == .owed) return true;
    return false;
}

/// Ask every leased resident that has not been asked. A resident that breaks
/// its contract ends the asking, because a failed runtime calls no resident.
pub fn begin(self: *HostRuntime) void {
    if (!due(self)) return;
    for (0..self.residents.items.len) |index| {
        if (self.terminal_failure != null) return;
        if (self.residents.items[index].shutdown == .owed) settle(self, index);
    }
}

/// The resident published its shutdown record.
pub fn claim(self: *HostRuntime, index: usize) void {
    if (self.terminal_failure != null) return;
    if (self.residents.items[index].shutdown == .pending) settle(self, index);
}

fn settle(self: *HostRuntime, index: usize) void {
    const registered = &self.residents.items[index];
    // Only a resident that declares the verb is ever marked owed.
    const outcome: net.multiplexed_resident.TeardownOutcome = registered.resident.shutdownOutcome().?;
    registered.shutdown = if (outcome == .pending) .pending else .settled;
    if (outcome == .failed) failures.reportResidentTeardown(self, outcome.failed);
}
