//! The shutdown a closing runtime asks of the residents it leases.
//!
//! A provider package's release joins whatever its resident still runs: a
//! foreign runtime's close, writers sending their last bytes. The close asks
//! each leased resident to end that work first and waits for its record, so
//! a release that follows finds it done. A resident that stood aside for
//! another holder, or one whose shutdown is still pending, leaves the work
//! for the release to join as it always did.

const net = @import("net");

const runtime = @import("../host_runtime.zig");
const failures = @import("failures.zig");

const HostRuntime = runtime.HostRuntime;

/// Whether the close has retired every connection and pending listener the
/// residents carried, and finished or canceled every dial.
pub fn carriersRetired(self: *const HostRuntime) bool {
    return self.core.lifecyclePhase() == .closed and
        self.pending_opens.items.len == 0 and self.pending_listeners.items.len == 0 and
        self.pending_resident_dials.count() == 0 and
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

/// Whether a leased resident can be asked now.
pub fn due(self: *const HostRuntime) bool {
    if (self.terminal_failure != null or !carriersRetired(self)) return false;
    for (0..self.residents.items.len) |index| if (askable(self, index)) return true;
    return false;
}

/// Ask every leased resident that can be asked. A resident that breaks its
/// contract ends the asking, because a failed runtime calls no resident.
pub fn begin(self: *HostRuntime) void {
    if (!carriersRetired(self)) return;
    for (0..self.residents.items.len) |index| {
        if (self.terminal_failure != null) return;
        if (askable(self, index)) settle(self, index);
    }
}

/// Whether the resident is owed its ask and has no listener of the
/// runtime's still stopping. A pending stop holds only its own resident's
/// ask, until its record removes the listener.
fn askable(self: *const HostRuntime, index: usize) bool {
    if (self.residents.items[index].shutdown != .owed) return false;
    var listeners = self.active_listeners.valueIterator();
    while (listeners.next()) |listener| if (listener.transport.resident == index) return false;
    return true;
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
