//! The limits the Host memory limit tests share, sized for the harness frame cap.
const std = @import("std");
const glowcap = @import("glowcap");
const harness = @import("../harness.zig");
const Host = glowcap.driver.core.Host;

/// The least room the Host keeps between two limits for the frame cap.
pub const band = Host.memoryBandFor(harness.frame_cap);
/// A frame cap whose two frames need a pool each, so its limits keep more
/// room than `harness.frame_cap`'s.
pub const wide_cap = 40_000;
/// Limits far above anything a test allocates.
pub const roomy = Host.memoryLimitsUnder(1 << 30, harness.frame_cap) catch unreachable;

/// Limits that refuse new work from `soft` bytes, with the least room.
pub fn refusingFrom(soft: u64) glowcap.foundation.pressure.Allocator.Limits {
    return .{ .soft = soft, .hard = soft + band, .limit = soft + 2 * band };
}

/// Pass the time between two offers of input `host` holds, as an embedder's
/// clock does, starting at `now_ms`. The offer is then due.
pub fn offerDue(host: *Host, now_ms: i64) !void {
    const retry_ms: i64 = glowcap.driver.core.memory_retry_ms;
    try std.testing.expect(!host.hasRunnableWork());
    try std.testing.expectEqual(retry_ms, host.progressMemory(now_ms));
    try std.testing.expect(!host.hasRunnableWork());
    try std.testing.expectEqual(0, host.progressMemory(now_ms + retry_ms));
    try std.testing.expect(host.hasRunnableWork());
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
