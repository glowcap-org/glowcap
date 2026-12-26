//! A C Host belongs to the thread that first drives it: a verb from another
//! thread is refused `WrongThread` before it touches Host state.
const std = @import("std");
const c = @import("c_abi");
const host = @import("c_abi_host");
const harness = @import("harness.zig");

const Foreign = struct {
    target: ?*host.GlowcapHost,
    code: i32 = undefined,
    last_error: [128]u8 = undefined,
    last_error_len: usize = 0,

    fn run(self: *Foreign) void {
        var action: host.GlowcapHostAction = undefined;
        self.code = host.glowcap_host_next_action(self.target, &action);
        self.last_error_len = host.glowcap_host_last_error(&self.last_error, self.last_error.len);
    }

    fn popTrace(self: *Foreign) void {
        var event: host.GlowcapTraceEvent = undefined;
        self.code = host.glowcap_host_next_trace(self.target, &event);
        self.last_error_len = host.glowcap_host_last_error(&self.last_error, self.last_error.len);
    }

    fn provideGift(self: *Foreign) void {
        const gift_id: [32]u8 = @splat(0x5a);
        self.code = host.glowcap_host_provide_gift_id(self.target, 1, &gift_id, gift_id.len);
        self.last_error_len = host.glowcap_host_last_error(&self.last_error, self.last_error.len);
    }

    fn failGift(self: *Foreign) void {
        self.code = host.glowcap_host_gift_id_failed(self.target, 1);
        self.last_error_len = host.glowcap_host_last_error(&self.last_error, self.last_error.len);
    }

    fn expectWrongThread(self: *const Foreign) !void {
        try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, self.code);
        const text = self.last_error[0..@min(self.last_error_len, self.last_error.len)];
        try std.testing.expect(std.mem.find(u8, text, "WrongThread") != null);
    }
};

test "libglowcap_host: a verb off the owning thread is refused WrongThread" {
    const owned = try harness.newHost(0x93);
    defer _ = host.glowcap_host_release(owned);
    var action: host.GlowcapHostAction = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, host.glowcap_host_next_action(owned, &action));

    var foreign: Foreign = .{ .target = owned };
    const thread = try std.Thread.spawn(.{}, Foreign.run, .{&foreign});
    thread.join();
    try foreign.expectWrongThread();

    // The trace ring is filled on the owning thread, so its pop is held to it too.
    var trace: Foreign = .{ .target = owned };
    const tracer = try std.Thread.spawn(.{}, Foreign.popTrace, .{&trace});
    tracer.join();
    try trace.expectWrongThread();

    // A stale ticket is a success on the owning thread, and still refused here.
    inline for (.{ Foreign.provideGift, Foreign.failGift }) |verb| {
        var gift: Foreign = .{ .target = owned };
        const giver = try std.Thread.spawn(.{}, verb, .{&gift});
        giver.join();
        try gift.expectWrongThread();
    }

    // The owner keeps driving after the refusal.
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, host.glowcap_host_next_action(owned, &action));
}
