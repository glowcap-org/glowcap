//! Ownership of promise operations across commit, rollback and reentry.

const std = @import("std");
const glowcap = @import("glowcap");
const actors = glowcap.actors;
const core = glowcap.driver.core;
const fixture = @import("pending_fixture.zig");
const Fixture = fixture.Fixture;
const spawn = fixture.spawn;
const a = std.testing.allocator;

/// Queues on `target` over `session` from inside a turn that then fails.
const FailingSessionRelay = struct {
    host: *core.Host,
    session: *core.HostSession,
    target: core.Capability,
    sent: *u64,

    pub fn handle(self: *FailingSessionRelay, turn: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        self.sent.* = try self.host.queueSendValues(self.session, self.target, "failed send", &.{}, arena.allocator());
        try self.host.tellValues(self.session, self.target, "failed tell", &.{}, arena.allocator());
        return error.TurnFailed;
    }
};

test "core host pending target: a failed turn withdraws what it queued over a session" {
    var f: Fixture = undefined;
    try f.init(0x7c, "127.0.0.1:7943");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
    const resting = f.pair.a.pendingOperations();
    var sent: u64 = 0;
    const relay = try spawn(&f.host, FailingSessionRelay, .{ .host = &f.host, .session = f.pair.a, .target = promise, .sent = &sent });
    defer f.host.releaseCapabilityTerminal(relay);

    const asked = try f.host.sendApplicationValues(relay, "go", &.{}, f.arena.allocator());
    try f.pump();
    try std.testing.expect(sent != 0);
    try std.testing.expect(f.host.vows.get(asked).?.completion == .failed);
    // The send's waiter hears the turn's failure, and the session owes nothing.
    try std.testing.expect(f.host.vows.get(sent).?.completion == .failed);
    try std.testing.expectEqual(resting, f.pair.a.pendingOperations());

    try f.settle(resolver, f.target);
    try f.expectLog(&.{});
    try f.host.vowRelease(sent);
    try f.host.vowRelease(asked);
}

test "a nested failed turn cannot claim the outer turn's promise notifications" {
    const Broken = glowcap.ocapn.engine.Broken;
    const State = struct {
        f: *Fixture,
        target: core.Capability,
        actor: actors.Ref = undefined,
        outer: u64 = 0,
        inner: u64 = 0,
    };
    const Reenter = struct {
        state: *State,

        fn commit(_: *anyopaque, _: *actors.Vat) void {
            unreachable;
        }
        fn abort(_: *anyopaque, _: *actors.Vat, _: Broken) void {}
        fn notify(ctx: *anyopaque, vat: *actors.Vat, _: Broken) void {
            const self: *State = @ptrCast(@alignCast(ctx));
            std.testing.expectError(error.Inner, vat.near(self.actor, .{ .verb = "inner" })) catch unreachable;
            _ = vat.near(self.actor, .{ .verb = "commit" }) catch unreachable;
        }
        pub fn handle(self: *@This(), turn: *actors.Turn, msg: actors.Delivery) !glowcap.ocapn.model.Argument {
            const f = self.state.f;
            if (msg.is("commit")) {
                try f.host.tellValues(f.pair.a, self.state.target, "committed", &.{}, f.arena.allocator());
                return .{ .void = {} };
            }
            const sent = try f.host.queueSendValues(f.pair.a, self.state.target, "held", &.{}, f.arena.allocator());
            if (msg.is("inner")) {
                self.state.inner = sent;
                return error.Inner;
            }
            self.state.outer = sent;
            try turn.vat.enrollTurn(.{ .ctx = self.state, .commit = commit, .abort = abort, .abort_notify = notify });
            return error.Outer;
        }
    };
    var f: Fixture = undefined;
    try f.init(0x6a, "127.0.0.1:7944");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
    var state = State{ .f = &f, .target = promise };
    state.actor = try f.host.vat.spawn(Reenter, .{ .state = &state });
    // Reuse a committed batch, then commit again inside the failure notification.
    _ = try f.host.vat.near(state.actor, .{ .verb = "commit" });
    try std.testing.expectError(error.Outer, f.host.vat.near(state.actor, .{ .verb = "outer" }));
    try f.pump();
    try std.testing.expect(f.host.vows.get(state.inner).?.completion == .failed);
    try std.testing.expect(f.host.vows.get(state.outer).?.completion == .failed);
    try std.testing.expectEqualStrings("Inner", f.host.vows.get(state.inner).?.completion.failed.message.bytes());
    try std.testing.expectEqualStrings("Outer", f.host.vows.get(state.outer).?.completion.failed.message.bytes());
    try f.host.vowRelease(state.inner);
    try f.host.vowRelease(state.outer);
    try f.settle(resolver, f.target);
    try f.expectLog(&.{ "committed", "committed" });
}

test "a retired actor can queue a promise operation before the next turn resets scratch" {
    const Probe = struct {
        f: *Fixture,
        target: core.Capability,
        retire: bool,

        pub fn deinit(self: *@This(), _: std.mem.Allocator) void {
            if (self.retire) self.f.host.tellValues(self.f.pair.a, self.target, "retired", &.{}, self.f.arena.allocator()) catch unreachable;
        }

        pub fn handle(_: *@This(), turn: *actors.Turn, _: actors.Delivery) !glowcap.ocapn.model.Argument {
            @memset(try turn.arena.alloc(u8, 2048), 0xcc);
            return .{ .void = {} };
        }
    };
    var f: Fixture = undefined;
    try f.init(0x6b, "127.0.0.1:7945");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
    const vat = &f.host.vat;
    const next = try vat.spawn(Probe, .{ .f = &f, .target = promise, .retire = false });
    const retiring = try vat.spawn(Probe, .{ .f = &f, .target = promise, .retire = true });
    vat.releaseActor(retiring.local);
    _ = try vat.near(next, .{ .verb = "overwrite" });
    try f.settle(resolver, f.target);
    try f.expectLog(&.{"retired"});
}

test "session accounting: a turn wakes a settling target once on commit and never on abort" {
    const Relay = struct {
        f: *Fixture,
        target: core.Capability,

        pub fn handle(self: *@This(), _: *actors.Turn, msg: actors.Delivery) !glowcap.ocapn.model.Argument {
            const before = self.f.host.node.actions.promise_settlements;
            for (0..3) |_| try self.f.host.tellValues(self.f.pair.a, self.target, "held", &.{}, self.f.arena.allocator());
            try std.testing.expectEqual(before + 1, self.f.host.node.actions.promise_settlements);
            if (msg.is("abort")) return error.TurnFailed;
            return .{ .void = {} };
        }
    };
    var f: Fixture = undefined;
    try f.init(0x68, "127.0.0.1:7945");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
    const relay = try f.host.vat.spawn(Relay, .{ .f = &f, .target = promise });
    {
        const quantum = f.host.opts.host_work_quantum;
        defer f.host.opts.host_work_quantum = quantum;
        f.host.opts.host_work_quantum = 0;
        try f.host.resolverFulfillValue(resolver, .{ .capability = f.target }, f.arena.allocator());
        const before = f.host.node.queuedActions().len;
        const reserved = f.host.node.actions.promise_settlements;
        try std.testing.expectError(error.TurnFailed, f.host.vat.near(relay, .{ .verb = "abort" }));
        try std.testing.expectEqual(before, f.host.node.queuedActions().len);
        try std.testing.expectEqual(reserved, f.host.node.actions.promise_settlements);
        _ = try f.host.vat.near(relay, .{ .verb = "commit" });
        try std.testing.expectEqual(before + 1, f.host.node.queuedActions().len);
        try std.testing.expectEqual(reserved, f.host.node.actions.promise_settlements);
    }
    try f.pump();
    try f.expectLog(&.{ "held", "held", "held" });
}
