//! The limits the Host memory limit tests share, sized for the harness frame cap.
const std = @import("std");
const glowcap = @import("glowcap");
const harness = @import("../harness.zig");
const Host = glowcap.driver.core.Host;
const HostSession = glowcap.driver.core.HostSession;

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
pub fn drainResuming(host: *Host, session: *HostSession) !void {
    var drains: usize = 0;
    while (try host.nextAction()) |action| : (drains += 1) {
        if (drains == 64) return error.DrainDidNotEnd;
        if (action == .flush and action.flush == session.peer_handle) session.resumeAtDrain();
    }
}

/// An allocator that records the most bytes it has had allocated at once,
/// counted apart from the limit under test.
pub const Peak = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    most: usize = 0,
    allocations: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    pub fn allocator(self: *Peak) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn moved(self: *Peak, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.most = @max(self.most, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.moved(0, len);
        self.allocations += 1;
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Peak = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, len, ra)) return false;
        self.moved(memory.len, len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const next = self.child.rawRemap(memory, alignment, len, ra) orelse return null;
        self.moved(memory.len, len);
        return next;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Peak = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ra);
        self.moved(memory.len, 0);
    }
};

/// Feed `calls` calls from the client to the server and take nothing the
/// server answers, so the server's session holds every answer.
pub fn flood(opened: @import("../vow/widget_pair.zig").Opened, calls: usize) !void {
    const client = opened.pair.ah;
    const server = opened.pair.bh;
    for (0..calls) |_| {
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        while (try client.nextAction()) |_| {}
        while (try opened.pair.a.takeOutbound()) |taken| {
            var call = taken;
            defer call.deinit();
            try server.feed(opened.pair.b, call.view());
        }
    }
}

/// Drain sealed records into one transport read.
pub fn takeStream(allocator: std.mem.Allocator, session: *HostSession, into: *std.ArrayList(u8)) !void {
    while (try session.takeOutbound()) |taken| {
        var frame = taken;
        defer frame.deinit();
        try into.appendSlice(allocator, frame.bytes());
    }
}
