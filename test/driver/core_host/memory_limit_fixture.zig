//! The limits the Host memory limit tests share, sized for the harness frame cap.
const glowcap = @import("glowcap");
const harness = @import("harness.zig");
const Host = glowcap.driver.core.Host;

/// The least room the Host keeps between two limits for the frame cap.
pub const band = Host.memoryBandFor(harness.frame_cap);
/// Limits far above anything a test allocates.
pub const roomy = Host.memoryLimitsUnder(1 << 30, harness.frame_cap) catch unreachable;

/// Limits that refuse new work from `soft` bytes, with the least room.
pub fn refusingFrom(soft: u64) glowcap.foundation.pressure.Allocator.Limits {
    return .{ .soft = soft, .hard = soft + band, .limit = soft + 2 * band };
}

/// Drain `host`, resuming `session`'s held input at each flush as an
/// embedder that owns the drive does.
pub fn drainResuming(host: *Host, session: anytype) !void {
    var drains: usize = 0;
    while (try host.nextAction()) |action| : (drains += 1) {
        if (drains == 64) return error.DrainDidNotEnd;
        if (action == .flush and action.flush == session.peer_handle) session.resumeAtDrain();
    }
}
