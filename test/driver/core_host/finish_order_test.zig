//! A finish carries the work admitted before it began and takes no more. An
//! operation that waits on a promise learns only at the settlement which
//! session it goes to, so that session decides by which came first: the
//! operation, or its own finish.

const std = @import("std");
const glowcap = @import("glowcap");
const fixture = @import("pending_fixture.zig");
const h = @import("harness.zig");
const test_host = @import("../../support/core_host.zig");

const core = glowcap.driver.core;
const a = std.testing.allocator;

/// One of each operation a promise can hold, queued by a session and by none.
const Queued = struct {
    session_send: h.CapturedRef = .{},
    session_listen: h.CapturedRef = .{},
    local_send: u64 = 0,

    fn queue(self: *Queued, f: *fixture.Fixture, source: *core.HostSession, promise: core.Capability) !void {
        const arena = f.arena.allocator();
        try f.host.vowOn(try f.host.sendValues(source, promise, "session send", &.{}, arena), .{ .ctx = &self.session_send, .func = h.CapturedRef.record });
        try f.host.tellValues(source, promise, "session tell", &.{}, arena);
        const listen = (try f.host.resolveCapability(source, promise)).pending;
        try f.host.vowOn(listen, .{ .ctx = &self.session_listen, .func = h.CapturedRef.record });
        self.local_send = try f.host.sendApplicationValues(promise, "local send", &.{}, arena);
        try f.host.tellApplicationValues(promise, "local tell", &.{}, arena);
    }

    const verbs: []const []const u8 = &.{ "session send", "session tell", "local send", "local tell" };

    fn expectCarried(self: *const Queued, host: *core.Host) !void {
        try std.testing.expect(!self.session_send.broken);
        try std.testing.expect(host.vows.get(self.local_send).?.completion == .fulfilled);
        _ = try self.session_listen.require();
    }

    fn expectRefused(self: *const Queued, host: *core.Host) !void {
        for ([_]*const h.CapturedRef{ &self.session_send, &self.session_listen }) |heard| {
            try std.testing.expect(heard.broken);
            try std.testing.expectEqualStrings("SessionClosing", heard.brokenReason());
        }
        const local = host.vows.get(self.local_send).?.completion;
        try std.testing.expect(local == .failed);
        try std.testing.expectEqualStrings("SessionClosing", local.failed.message.bytes());
    }
};

test "a finishing session carries what queued on a promise before its finish, and refuses what queued after" {
    for ([_]core.PendingWork{ .{ .finish = .unbounded }, .{ .finish = .{ .ms = 1_000 } } }) |finish| {
        var f: fixture.Fixture = undefined;
        try f.init(0xa2, "127.0.0.1:7971");
        defer f.deinit();
        var undelivered: fixture.Undelivered = .{ .expected = error.SessionClosing };
        f.host.vat.told_failure_observer = &undelivered.observer;
        var third = test_host.init(a, @splat(0xa6), .{ .thread_policy = .unchecked });
        defer third.deinit();
        const source = try h.host_pair.openPair(&f.host, &third, "127.0.0.1:7972");
        const home = f.pair.a;

        var far_log: std.ArrayList([]const u8) = .empty;
        defer {
            for (far_log.items) |verb| a.free(verb);
            far_log.deinit(a);
        }
        // The partner's target, and an answer it holds that keeps the finish open.
        const target = try fixture.spawn(&f.partner, fixture.Target, .{ .log = &far_log });
        defer f.partner.releaseCapabilityTerminal(target);
        const far = try f.carry(target, 0x49);
        defer f.host.releaseCapabilityTerminal(far);
        var held_answer: u64 = 0;
        const holder = try fixture.spawn(&f.partner, fixture.Holder, .{ .resolver = &held_answer });
        defer f.partner.releaseCapabilityTerminal(holder);
        const far_holder = try f.carry(holder, 0x4a);
        defer f.host.releaseCapabilityTerminal(far_holder);
        _ = try f.host.sendValues(home, far_holder, "hold", &.{}, f.arena.allocator());
        try f.pump();
        try std.testing.expect(held_answer != 0);

        // A promise of this Host, pending until the test settles it.
        var resolver: u64 = 0;
        const asked = try fixture.spawn(&f.host, fixture.Holder, .{ .resolver = &resolver });
        defer f.host.releaseCapabilityTerminal(asked);
        const promise = try f.host.vowCapability(try f.host.sendApplicationValues(asked, "hold", &.{}, f.arena.allocator()));
        defer f.host.releaseCapabilityTerminal(promise);
        try f.pump();

        var early: Queued = .{};
        var late: Queued = .{};
        // A finish of another session changes nothing for this one.
        const bystander = try h.host_pair.openPair(&f.host, &third, "127.0.0.1:7973");
        try early.queue(&f, source.a, promise);
        try f.host.beginSessionClose(bystander.a, finish, 0);
        try f.host.beginSessionClose(home, finish, 0);
        try late.queue(&f, source.a, promise);
        try std.testing.expectError(error.SessionClosing, f.host.sendApplicationValues(far, "direct", &.{}, f.arena.allocator()));

        try f.settle(resolver, far);
        try std.testing.expectEqual(Queued.verbs.len, far_log.items.len);
        for (Queued.verbs, far_log.items) |want, got| try std.testing.expectEqualStrings(want, got);
        try early.expectCarried(&f.host);
        try late.expectRefused(&f.host);
        try std.testing.expectEqual(@as(usize, 2), undelivered.named);
        try std.testing.expectEqual(@as(usize, 0), undelivered.other);

        // The refused work holds nothing open once the held answer arrives.
        try std.testing.expectEqual(.finishing, home.lifecyclePhase());
        try f.partner.resolverFulfill(held_answer, .{ .string = "done" });
        try f.pump();
        try std.testing.expect(home.isTerminating());
        try std.testing.expect(source.a.lifecyclePhase() == .active);
        try std.testing.expectEqual(@as(u24, 0), source.a.pendingOperations());
    }
}

test "a finishing session reads the actions ahead of its own once, and ends when its own has run" {
    var f: fixture.Fixture = undefined;
    try f.init(0xb4, "127.0.0.1:7980");
    defer f.deinit();
    const arena = f.arena.allocator();
    var held: u64 = 0;
    const target = try fixture.spawn(&f.partner, fixture.Holder, .{ .resolver = &held });
    defer f.partner.releaseCapabilityTerminal(target);
    const far = try f.carry(target, 0x4c);
    defer f.host.releaseCapabilityTerminal(far);
    const near = try fixture.spawn(&f.host, fixture.Holder, .{ .resolver = &held });
    defer f.host.releaseCapabilityTerminal(near);

    // Settlements wait on the Node's queue, and the last one tells the partner.
    var resolvers: [16]u64 = @splat(0);
    for (&resolvers) |*resolver| {
        const asked = try fixture.spawn(&f.host, fixture.Holder, .{ .resolver = resolver });
        defer f.host.releaseCapabilityTerminal(asked);
        const promise = try f.host.vowCapability(try f.host.sendApplicationValues(asked, "hold", &.{}, arena));
        defer f.host.releaseCapabilityTerminal(promise);
        while (try f.host.nextAction()) |_| {}
        try f.host.tellApplicationValues(promise, "note", &.{}, arena);
    }
    f.host.opts.host_work_quantum = 0;
    for (resolvers, 0..) |resolver, i| {
        const settled = if (i + 1 == resolvers.len) far else near;
        try f.host.resolverFulfillValue(resolver, .{ .capability = settled }, arena);
    }
    const home = f.pair.a;
    try f.host.beginSessionClose(home, .{ .finish = .unbounded }, 0);
    const waiting = f.host.node.queuedActions().len;
    const taken = f.host.node.actions.taken;
    try std.testing.expect(waiting >= resolvers.len);

    // One unit of work at a time: the first visit finds the action, and every
    // visit until it runs keeps that answer.
    f.host.opts.host_work_quantum = 1;
    var visited = false;
    for (0..16 * waiting) |_| {
        _ = try f.host.nextAction();
        const finish = f.host.session_finishes.rows.get(home.peer_handle) orelse break;
        if (finish.awaits_taken == 0) continue;
        visited = true;
        try std.testing.expectEqual(taken + waiting, finish.awaits_taken);
        if (f.host.node.actions.taken < finish.awaits_taken) try std.testing.expectEqual(.finishing, home.lifecyclePhase());
    }
    try std.testing.expect(visited);
    try std.testing.expect(home.isTerminating());
    try std.testing.expect(home.owesOutput());
}
