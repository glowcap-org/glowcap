//! A promise the Host projected onto two sessions settles to data, and one
//! recipient can take neither the data nor a break, so its session ends while
//! the settlement is still running. Ending it breaks a vow the Host held there,
//! and that vow's listener sends to the promise and listens on it again through
//! the other session. The promise still accepts work at that moment, so the
//! settlement owes both operations an answer before the row counts as settled.

const std = @import("std");
const glowcap = @import("glowcap");
const capture = @import("../../support/capture.zig");
const trio = @import("../vow_capability/trio.zig");

const actors = glowcap.actors;
const driver = glowcap.driver;
const Trio = trio.Trio;

/// Defers every answer on `c`, so a question `a` asks there stays open until
/// the session ends.
const Holder = struct {
    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        _ = try ht.deferAnswer();
        return .{ .void = {} };
    }
};

/// Hears the break of the question held on `c`, and uses the promise again on
/// the session to `b` from inside that callback.
const Requeue = struct {
    t: *Trio,
    cap: driver.Capability,
    fired: usize = 0,
    state_when_fired: ?[]const u8 = null,
    operations_queued: usize = 0,
    refusal: ?anyerror = null,
    sent: capture.CapturedString = .{},
    listened: capture.CapturedString = .{},

    fn hear(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const self: *Requeue = @ptrCast(@alignCast(ctx.?));
        self.fired += 1;
        if (resolution != .broken) return;
        self.queue() catch |err| {
            self.refusal = err;
        };
    }

    fn queue(self: *Requeue) !void {
        const host = &self.t.a;
        const session = self.t.ab.a;
        const id = host.capabilities.resolve(self.cap).?.deferred;
        self.state_when_fired = @tagName(host.capability_promises.getPtr(id).?.state);
        const sent = try host.queueSendValues(session, self.cap, "late", &.{}, self.t.arena.allocator());
        try trio.listenOn(host, sent, &self.sent);
        const listened = try host.queueListenToCapability(session, self.cap);
        try trio.listenOn(host, listened, &self.listened);
        self.operations_queued = host.capability_promises.getPtr(id).?.operationCount();
    }
};

test "core host: operations a listener queues while a settlement ends a recipient are still answered" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();

    // `a` holds one open question on `c`. Its answer never comes, so its vow
    // breaks only when the session ends.
    _ = try t.ac.b.served.publish(&t.c.vat, "holder", driver.core.Hosting(Holder), .{ .inner = .{} });
    const holder = try t.fetchHeldOn(&t.a, t.ac.a, "holder");
    const held = try t.a.sendValues(t.ac.a, holder, "hold", &.{}, t.arena.allocator());
    try t.pump();

    // The pending promise is projected to `b` and then to `c`. A settlement
    // takes the newest projection first, so `c` is refused before `b` hears.
    const cap = try t.a.vowCapability(try t.ask());
    try t.passToB(cap);
    var b_listened: capture.CapturedString = .{};
    try trio.listenOn(&t.b, trio.ReaderB.listen_vow, &b_listened);
    try t.passToC(cap);
    try t.expectState(cap, .pending);
    const id = t.a.capabilities.resolve(cap).?.deferred;
    try std.testing.expectEqual(@as(usize, 2), t.a.capability_promises.getPtr(id).?.projections.items.len);

    var requeue: Requeue = .{ .t = &t, .cap = cap };
    try t.a.vowOn(held, .{ .ctx = &requeue, .func = Requeue.hear });

    // The session to `c` can store no further answer, so it refuses the data
    // and the break that would replace it.
    t.ac.a.served.port.peer.session_state.limits.max_retained_sent_answer_bytes = 0;
    try t.fulfill("hello");

    // The listener ran once, inside the settlement, and both operations were
    // admitted onto the row.
    try std.testing.expectEqual(@as(usize, 1), requeue.fired);
    try std.testing.expectEqual(@as(?anyerror, null), requeue.refusal);
    try std.testing.expectEqualStrings("settling_data", requeue.state_when_fired orelse return error.NeverQueued);
    try std.testing.expectEqual(@as(usize, 2), requeue.operations_queued);

    // Only the session to `c` ended, with the refusal as its cause.
    try std.testing.expect(t.ac.a.isTerminating());
    const cause = t.ac.a.lastAbort() orelse return error.NoCauseRecorded;
    try std.testing.expectEqualStrings("RetainedAnswerCapExceeded", cause.error_name);
    try std.testing.expect(t.ab.a.sessionOpen());
    try std.testing.expect(t.ab.a.lastAbort() == null);
    try std.testing.expectEqualStrings("hello", b_listened.text());

    // The late listen hears the data, and the late send hears that data takes
    // no message.
    try std.testing.expect(requeue.listened.fired and !requeue.listened.broken);
    try std.testing.expectEqualStrings("hello", requeue.listened.text());
    try std.testing.expect(requeue.sent.fired and requeue.sent.broken);
    try std.testing.expectEqualStrings("UncallableTarget", requeue.sent.text());

    // The promise settled with nothing left waiting on it, and leaves with its
    // last retain.
    try t.expectState(cap, .fulfilled_data);
    try std.testing.expectEqual(@as(usize, 0), t.a.pendingVowCount());
    try std.testing.expectEqual(@as(usize, 0), t.a.node.actions.promise_settlements);
    try t.a.releaseCapability(cap, 1);
    try std.testing.expectEqual(@as(usize, 0), t.a.capability_promises.count());
}
