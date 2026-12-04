//! Monotonic conversion through the same Std Io clock the runtime uses.

const std = @import("std");
const clock = @import("glowcap").net.clock;

fn now(ctx: ?*anyopaque, kind: std.Io.Clock) std.Io.Timestamp {
    std.debug.assert(kind == .awake);
    const timestamp: *const std.Io.Timestamp = @ptrCast(@alignCast(ctx.?));
    return timestamp.*;
}

test "monotonic milliseconds preserve the standard conversion at signed and wide values" {
    const unit = std.time.ns_per_ms;
    const min_ns: i96 = std.math.minInt(i64);
    const max_ns: i96 = std.math.maxInt(i64);
    var table = std.testing.io.vtable.*;
    table.now = now;
    var timestamp: std.Io.Timestamp = undefined;
    const io: std.Io = .{ .userdata = &timestamp, .vtable = &table };

    for ([_]i96{ -unit - 1, -unit + 1, 0, unit - 1, unit + 1, min_ns - 1, min_ns, max_ns, max_ns + 1 }) |ns| {
        timestamp = .fromNanoseconds(ns);
        try std.testing.expectEqual(timestamp.toMilliseconds(), clock.nowMs(io));
    }
}
