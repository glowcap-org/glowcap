//! A view depends only on source evidence, local order and elapsed time.
const std = @import("std");
const Observer = @import("glowcap").actors.Observer;
const expect = std.testing.expect;
const stable: Observer.Evidence = .{ .available = true, .changed = false, .resync = false };

test "observer only publishes an uninterrupted authorized read" {
    for ([_]bool{ false, true }) |available| {
        for ([_]bool{ false, true }) |changed| {
            for ([_]bool{ false, true }) |resync| {
                var observer: Observer = .{};
                try expect(observer.state(0, 10) == .waiting);
                const ticket = observer.begin(5).?;
                const expected: Observer.State = if (!available) .unavailable else if (changed or resync) .stale else .current;
                try expect(observer.finish(ticket, .{ .available = available, .changed = changed, .resync = resync }) == expected);
                try expect(observer.state(14, 10) == expected);
                try expect(observer.finish(ticket, stable) == .stale);
                try expect(observer.state(15, 10) != .current);
                try expect(observer.state(4, 10) != .current);
                try expect(observer.state(5, 0) != .current);
            }
        }
    }
}

test "observer fences delayed replies across replacement, interruption and retirement" {
    var observer: Observer = .{};
    const old = observer.begin(0).?;
    const latest = observer.begin(1).?;
    try expect(observer.finish(old, stable) == .stale);
    try expect(observer.finish(latest, stable) == .current);
    const denial: Observer.Evidence = .{ .available = false, .changed = true, .resync = false };
    try expect(observer.finish(old, denial) == .stale);
    try expect(observer.state(1, 1) == .current);
    const interrupted = observer.begin(2).?;
    observer.invalidate();
    try expect(observer.finish(interrupted, stable) == .stale);
    try expect(observer.state(2, 1) == .stale);
    const last = observer.begin(3).?;
    observer.close();
    observer.invalidate();
    try expect(observer.finish(last, stable) == .stale);
    try expect(observer.begin(4) == null);
    try expect(observer.state(4, 1) == .closed);
    var exhausted: Observer = .{ .generation = std.math.maxInt(u64) };
    try expect(exhausted.begin(5) == null);
}
