//! The one monotonic elapsed-time source for glowcap's adapters.
//!
//! Deadlines and timeouts are elapsed-time questions, so they read a monotonic
//! clock. An NTP step moves the wall clock and would make a wall-clock
//! deadline fire early or starve. Only the difference between two readings is
//! meaningful.
//!
//! A component reads time through the same path it reads I/O through, which is
//! why there are two readers. `nowMs(io)` and `nowNs(io)` go through the host
//! `std.Io`, so a virtual `Io` controls a caller's clock exactly as it controls
//! its sockets.
//! `nowMonotonicMs()` reads the kernel directly for the completion loop, whose
//! backends do not consume `std.Io` (ADR-0019).
//!
//! The two are the same clock on Linux, where `.awake` maps to
//! `CLOCK_MONOTONIC`. On macOS `.awake` is `CLOCK_UPTIME_RAW` while
//! `nowMonotonicMs` is `CLOCK_MONOTONIC`. That divergence is immaterial because
//! a reading from one function is never subtracted from a reading of the other:
//! each caller uses one function throughout.
const std = @import("std");

/// Monotonic milliseconds through the host `std.Io`, so a virtual `Io`
/// controls it. Only differences are meaningful.
pub fn nowMs(io: std.Io) i64 {
    return milliseconds(std.Io.Timestamp.now(io, .awake));
}

fn milliseconds(timestamp: std.Io.Timestamp) i64 {
    // Ordinary monotonic readings fit in i64 nanoseconds. Keep the standard
    // conversion for a wider virtual clock reading.
    if (std.math.cast(i64, timestamp.toNanoseconds())) |ns| {
        return @divTrunc(ns, std.time.ns_per_ms);
    }
    return timestamp.toMilliseconds();
}

test "monotonic milliseconds preserve the standard conversion at signed and wide values" {
    const unit = std.time.ns_per_ms;
    const min_ns: i96 = std.math.minInt(i64);
    const max_ns: i96 = std.math.maxInt(i64);
    for ([_]i96{ -unit - 1, -unit + 1, 0, unit - 1, unit + 1, min_ns - 1, min_ns, max_ns, max_ns + 1 }) |ns| {
        const timestamp = std.Io.Timestamp.fromNanoseconds(ns);
        try std.testing.expectEqual(timestamp.toMilliseconds(), milliseconds(timestamp));
    }
}

/// Monotonic nanoseconds through the host `std.Io`, for a window too short to
/// count in milliseconds, such as a runtime's spin before it parks. Only
/// differences are meaningful.
pub fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

/// Monotonic milliseconds read straight from the kernel for the completion
/// loop, whose backends do not consume `std.Io`. Only differences are
/// meaningful.
pub fn nowMonotonicMs() i64 {
    return @divFloor(nowMonotonicNs(), std.time.ns_per_ms);
}

/// Monotonic nanoseconds from the kernel clock `nowMonotonicMs` reads.
fn nowMonotonicNs() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    switch (std.posix.errno(std.posix.system.clock_gettime(std.posix.CLOCK.MONOTONIC, &ts))) {
        // The monotonic clock with a valid out-pointer cannot fail; a zero
        // "epoch" fallback would silently poison every deadline downstream.
        .SUCCESS => {},
        else => unreachable,
    }
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}
