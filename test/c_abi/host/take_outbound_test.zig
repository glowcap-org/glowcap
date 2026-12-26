//! Taking outbound frames runs no behavior. A call held behind the outbound
//! high-water mark runs from the action drain that follows the take which made
//! room, where a binding's delivery context is installed.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const harness = @import("harness.zig");

/// Enough calls that their answers cross `high_water` several times.
const calls = 64;
const high_water = 1024;

/// Which host verb is running, and how many behaviors ran inside each.
const Recorder = struct {
    enclosing: Verb = .none,
    ran: std.EnumArray(Verb, usize) = .initFill(0),

    const Verb = enum { none, feed, take, drain };

    fn total(self: *const Recorder) usize {
        var sum: usize = 0;
        for (std.enums.values(Verb)) |verb| sum += self.ran.get(verb);
        return sum;
    }

    fn behavior(
        ctx: ?*anyopaque,
        _: ?*cd.GlowcapHostTurn,
        _: ?[*]const u8,
        _: usize,
        _: ?[*]const c.GlowcapArgument,
        _: usize,
        out_reply: *c.GlowcapArgument,
    ) callconv(.c) i32 {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        self.ran.getPtr(self.enclosing).* += 1;
        out_reply.* = harness.argStr("an answer long enough to fill the queue");
        return c.GLOWCAP_OK;
    }
};

/// A server that holds a chunk of calls behind its high-water mark.
const Scene = struct {
    client: ?*cd.GlowcapHost,
    server: ?*cd.GlowcapHost,
    pair: harness.Pair,
    recorder: Recorder = .{},

    fn init(self: *Scene) !void {
        self.* = .{ .client = try harness.newHost(0xa1), .server = null, .pair = undefined };
        errdefer _ = cd.glowcap_host_release(self.client);
        self.server = try harness.newHost(0xa2);
        errdefer _ = cd.glowcap_host_release(self.server);
        var tight = harness.sessionLimitOptions(0, 0, high_water, 0);
        try harness.expectOk(cd.glowcap_host_set_session_limits(self.server, &tight));
        const hosts = [_]?*cd.GlowcapHost{ self.client, self.server };
        var dials = harness.Dials{};
        var watches = harness.Watches{};
        self.pair = try harness.openPair(&hosts, self.client, self.server, "127.0.0.1:7101", &dials, &watches);

        var local: c.GlowcapReference = .{ .id = 0 };
        try harness.expectOk(cd.glowcap_host_session_publish(self.pair.b, "echo", 4, Recorder.behavior, &self.recorder, null, &local));
        var fetched = harness.CapturedSettle{};
        var vow: u64 = 0;
        try harness.expectOk(cd.glowcap_host_session_fetch(self.pair.a, "echo", 4, &vow));
        watches.add(self.client, vow, &fetched);
        try harness.pump(&hosts, &.{self.pair}, &dials, &watches);
        const echo = try fetched.requireRef();

        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(std.testing.allocator);
        for (0..calls) |_| try harness.expectOk(cd.glowcap_host_session_send(self.pair.a, &echo, "ping", 4, null, 0, &vow));
        while (try takeOne(self.pair.a, &stream)) {}
        self.recorder.enclosing = .feed;
        try harness.expectOk(cd.glowcap_host_session_feed_bytes(self.pair.b, stream.items.ptr, stream.items.len));
        self.recorder.enclosing = .none;
        try std.testing.expect(self.recorder.ran.get(.feed) != 0);
        try std.testing.expect(self.recorder.ran.get(.feed) < calls);
    }

    fn deinit(self: *Scene) void {
        _ = cd.glowcap_host_release(self.server);
        _ = cd.glowcap_host_release(self.client);
    }

    /// Take one frame, prefix first, onto `sink`. False when none is queued.
    fn takeOne(session: ?*cd.GlowcapHostSession, sink: ?*std.ArrayList(u8)) !bool {
        var frame: c.GlowcapManagedFrame = undefined;
        var prefix: [cd.GLOWCAP_HOST_OUTBOUND_PREFIX_CAP]u8 = undefined;
        var prefix_len: usize = 0;
        const rc = cd.glowcap_host_session_take_outbound(session, &frame, &prefix, prefix.len, &prefix_len);
        if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return false;
        try harness.expectOk(rc);
        defer c.glowcap_managed_frame_release(&frame);
        if (sink) |bytes| {
            try bytes.appendSlice(std.testing.allocator, prefix[0..prefix_len]);
            try bytes.appendSlice(std.testing.allocator, frame.bytes.?[0..frame.len]);
        }
        return true;
    }

    fn takeAll(self: *Scene) !void {
        self.recorder.enclosing = .take;
        defer self.recorder.enclosing = .none;
        while (try takeOne(self.pair.b, null)) {}
    }

    /// Drain the server's actions. Returns how many of them were a FLUSH.
    fn drain(self: *Scene) !usize {
        self.recorder.enclosing = .drain;
        defer self.recorder.enclosing = .none;
        var flushes: usize = 0;
        for (0..calls) |_| {
            var action: cd.GlowcapHostAction = undefined;
            const rc = cd.glowcap_host_next_action(self.server, &action);
            if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return flushes;
            try harness.expectOk(rc);
            if (action.kind == cd.GLOWCAP_HOST_ACTION_FLUSH) flushes += 1;
        }
        return error.DrainNeverRanDry;
    }
};

test "a call held behind the high-water mark runs from the action drain and never from a take" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();

    // With no room made, a drain runs nothing.
    const fed = scene.recorder.total();
    _ = try scene.drain();
    try std.testing.expectEqual(fed, scene.recorder.total());

    // Each round takes every queued frame, then drains. Every take leaves a
    // FLUSH for the drain while calls are held.
    for (0..calls) |_| {
        try scene.takeAll();
        const before = scene.recorder.total();
        if (before == calls) break;
        try std.testing.expect(try scene.drain() != 0);
        try std.testing.expect(scene.recorder.total() > before);
    } else return error.HeldCallsNeverRan;
    try std.testing.expectEqual(@as(usize, 0), scene.recorder.ran.get(.take));
    try std.testing.expectEqual(calls - fed, scene.recorder.ran.get(.drain));
}

test "a drain bounds the calls it runs by the high-water mark" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    // One take-and-drain round queues what one feed does, not every held call.
    const fed = scene.recorder.total();
    try scene.takeAll();
    _ = try scene.drain();
    try std.testing.expect(scene.recorder.ran.get(.drain) != 0);
    try std.testing.expect(scene.recorder.ran.get(.drain) <= fed + 1);
}
