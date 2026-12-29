//! Taking outbound frames runs no behavior. A call held behind the outbound
//! high-water mark runs from the action drain that follows the take which made
//! room.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const harness = @import("harness.zig");
const SealedPair = @import("sealed_pair.zig").SealedPair;
const CountingHost = @import("../../support/c_abi_counting_alloc.zig").CountingHost;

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
    /// The server's allocator, which a test can make refuse.
    memory: CountingHost = .{},
    context: ?*c.GlowcapContext = null,

    fn init(self: *Scene) !void {
        self.* = .{ .client = try harness.newHost(0xa1), .server = null, .pair = undefined };
        errdefer _ = cd.glowcap_host_release(self.client);
        const spec = self.memory.spec();
        try harness.expectOk(c.glowcap_context_new_with_allocator(&spec, &self.context));
        errdefer c.glowcap_context_release(self.context);
        const seed = harness.hostSeed(0xa2);
        try harness.expectOk(cd.glowcap_host_new_in(self.context, &seed, seed.len, harness.frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &self.server));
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
        c.glowcap_context_release(self.context);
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

/// The two C drains, each run until the queue is dry, counting what they hand
/// out about `session`.
const Drain = struct {
    verb: Verb,
    session: ?*cd.GlowcapHostSession,
    closes: usize = 0,
    others: usize = 0,

    const Verb = enum { next_action, pump_drain };

    fn run(self: *Drain, host: ?*cd.GlowcapHost) i32 {
        switch (self.verb) {
            .next_action => while (true) {
                var action: cd.GlowcapHostAction = undefined;
                const rc = cd.glowcap_host_next_action(host, &action);
                if (rc == c.GLOWCAP_ERR_WOULD_BLOCK) return c.GLOWCAP_OK;
                if (rc != c.GLOWCAP_OK) return rc;
                if (action.kind == cd.GLOWCAP_HOST_ACTION_CLOSE) self.close(action.session);
            },
            .pump_drain => {
                const hooks: cd.GlowcapHostPumpHooks = .{
                    .ctx = self,
                    .flush = null,
                    .close = closeArm,
                    .need_gift_id = null,
                    .complete = null,
                    .dial = null,
                };
                return cd.glowcap_host_pump_drain(host, &hooks, null, null);
            },
        }
    }

    fn close(self: *Drain, session: ?*cd.GlowcapHostSession) void {
        if (session == self.session) self.closes += 1 else self.others += 1;
    }

    fn closeArm(ctx: ?*anyopaque, _: ?*cd.GlowcapHost, action: *const cd.GlowcapHostAction, _: ?*u32) callconv(.c) i32 {
        const self: *Drain = @ptrCast(@alignCast(ctx.?));
        self.close(action.session);
        return c.GLOWCAP_OK;
    }
};

test "held input a drain cannot resume for memory ends its own session and no other" {
    for (std.enums.values(Drain.Verb)) |verb| {
        var scene: Scene = undefined;
        try scene.init();
        defer scene.deinit();
        const other = try harness.newHost(0xa3);
        defer _ = cd.glowcap_host_release(other);
        const hosts = [_]?*cd.GlowcapHost{ other, scene.server };
        var dials = harness.Dials{};
        var watches = harness.Watches{};
        const second = try harness.openPair(&hosts, other, scene.server, "127.0.0.1:7102", &dials, &watches);
        var local: c.GlowcapReference = .{ .id = 0 };
        try harness.expectOk(cd.glowcap_host_session_publish(second.b, "echo", 4, Recorder.behavior, &scene.recorder, null, &local));

        try scene.takeAll();
        const fed = scene.recorder.total();
        const refused = scene.memory.refused;
        var drain: Drain = .{ .verb = verb, .session = scene.pair.b };
        scene.memory.fail_allocations = true;
        const rc = drain.run(scene.server);
        scene.memory.fail_allocations = false;
        try harness.expectOk(rc);
        try std.testing.expect(scene.memory.refused > refused);
        try std.testing.expectEqual(@as(usize, 1), drain.closes);
        try std.testing.expectEqual(@as(usize, 0), drain.others);
        try std.testing.expectEqual(fed, scene.recorder.total());
        var cause: c.GlowcapLastAbort = undefined;
        try harness.expectOk(cd.glowcap_host_session_last_abort(scene.pair.b, &cause));
        try std.testing.expectEqualStrings("OutOfMemory", cause.error_name.?[0..cause.error_name_len]);

        // The second session on the same Host still answers a call.
        var vow: u64 = 0;
        var fetched = harness.CapturedSettle{};
        try harness.expectOk(cd.glowcap_host_session_fetch(second.a, "echo", 4, &vow));
        watches.add(other, vow, &fetched);
        try harness.pump(&hosts, &.{second}, &dials, &watches);
        const echo = try fetched.requireRef();
        try harness.expectOk(cd.glowcap_host_session_send(second.a, &echo, "ping", 4, null, 0, &vow));
        try harness.pump(&hosts, &.{second}, &dials, &watches);
        try std.testing.expectEqual(fed + 1, scene.recorder.total());
    }
}

test "a take with no memory for a sealed handshake message keeps it for the next take" {
    const sealed = try SealedPair.create();
    defer sealed.destroy();
    try sealed.takeWithoutMemory();
    // No last-abort is what tells the caller to take again.
    var info: c.GlowcapLastAbort = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_session_last_abort(sealed.pair.a, &info));
    try sealed.pump();
    try std.testing.expect(cd.glowcap_host_session_is_open(sealed.pair.a) != 0);
    try std.testing.expect(cd.glowcap_host_session_is_open(sealed.pair.b) != 0);
}
