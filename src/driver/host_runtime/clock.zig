//! The runtime's monotonic clock: one reading per turn, and the absolute
//! deadline a caller's `Budget` sets from it.

const net = @import("net");
const driver_core = @import("driver_core");

const HostRuntime = @import("../host_runtime.zig").HostRuntime;
const Budget = driver_core.Budget;

/// Monotonic milliseconds: the turn's one reading inside a turn, and a
/// fresh reading outside one.
pub fn nowMs(self: *const HostRuntime) i64 {
    return self.turn_ms orelse net.clock.nowMs(self.io);
}

/// Open a turn, or move a turn past its park, on a fresh reading.
pub fn readTurnClock(self: *HostRuntime) void {
    self.turn_ms = net.clock.nowMs(self.io);
}

/// The absolute deadline `budget` sets from now, or null when unbounded.
pub fn budgetDeadline(self: *const HostRuntime, budget: Budget) ?i64 {
    return switch (budget) {
        .unbounded => null,
        .ms => |v| nowMs(self) + v,
    };
}
