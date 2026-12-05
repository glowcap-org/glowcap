//! The blocking enliven's deadline holds across every decision it makes,
//! including a wait that ends at once because the probe's own decision was
//! refused.

const std = @import("std");
const glowcap = @import("glowcap");
const fx = @import("open_fixture.zig");

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const Fixture = fx.Fixture;

/// Refuses every `period`th allocation attempt once armed. Each attempt is
/// counted, armed or not, so a test can measure what one step allocates.
const Periodic = struct {
    child: std.mem.Allocator,
    period: usize = 0,
    attempts: usize = 0,

    fn allocator(self: *Periodic) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Periodic = @ptrCast(@alignCast(ctx));
        const attempt = self.attempts;
        self.attempts += 1;
        if (self.period != 0 and attempt % self.period == self.period - 1) return null;
        return self.child.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Periodic = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Periodic = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Periodic = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

test "blocking enliven times out while every probe decision is refused for memory" {
    var periodic: Periodic = .{ .child = std.testing.allocator };
    var f: Fixture = undefined;
    try f.startUsing(periodic.allocator(), .{ .blocking = true }, .{ .ms = 10_000 }, .{ .max_attempts = 1 });
    defer f.stop();
    // A held dial under a two-route plan serves the peer, so every decision
    // for the bare locator conflicts with it and blocks on that dial.
    f.resident.hold_connect = true;
    var direct: [1]model.HintEntry = undefined;
    var alternative_peer = Fixture.locator();
    alternative_peer.hints = model.Hints.forDirectAddresses("alt.test:1", &direct);
    const alternative = try model.uri.writePeer(std.testing.allocator, alternative_peer);
    defer std.testing.allocator.free(alternative);
    const hints = [_]model.HintEntry{.{ .name = model.transport.hint_alt_locators, .value = .{ .string = alternative } }};
    var planned = Fixture.locator();
    planned.hints = .{ .entries = &hints };
    const first = try f.runtime.core.enlivenCapability(std.testing.allocator, .{ .peer = planned, .swissnum = "first-publication" });
    defer first.deinit();
    _ = try f.runtime.stepAny(0);
    const sturdy: model.SturdyRef = .{ .peer = Fixture.locator(), .swissnum = "first-publication" };

    // Measure one blocked decision, then let the loop's decisions pass and
    // refuse the first allocation of each probe decision after them.
    const before = periodic.attempts;
    {
        var decision = try f.runtime.core.prepareEnlivenCapability(std.testing.allocator, sturdy);
        defer decision.deinit();
        try std.testing.expect((decision.blocker() orelse return error.MissingBlocker) == .dial);
    }
    const per_decision = periodic.attempts - before;
    try std.testing.expect(per_decision > 0);
    periodic.attempts = 0;
    periodic.period = per_decision + 1;
    f.runtime.opts.settle = .{ .ms = 1 };

    try std.testing.expectError(driver.Error.WaitTimedOut, f.runtime.enliven(sturdy));
    periodic.period = 0;
    // Only the first plan's waiter stays parked on its dial.
    try std.testing.expectEqual(@as(usize, 1), f.runtime.core.pending_enliven_count);
    try std.testing.expect(first.result() == .pending);
}
