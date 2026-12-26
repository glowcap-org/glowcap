//! A send between two actors of one Host rides no session, and its vow is
//! still a promise the application can pass on. The Host owns that promise:
//! no session's close ends it, and it settles when the local answer does.

const std = @import("std");
const glowcap = @import("glowcap");
const fixture = @import("pending_fixture.zig");
const h = @import("harness.zig");
const test_host = @import("../../support/core_host.zig");

const core = glowcap.driver.core;
const a = std.testing.allocator;
const Fixture = fixture.Fixture;

/// A vow for a local answer nobody has given yet. `resolver` settles it.
fn localVow(f: *Fixture, resolver: *u64) !u64 {
    const holder = try fixture.spawn(&f.host, fixture.Holder, .{ .resolver = resolver });
    defer f.host.releaseCapabilityTerminal(holder);
    const vow = try f.host.sendApplicationValues(holder, "hold", &.{}, f.arena.allocator());
    try f.pump();
    try std.testing.expect(resolver.* != 0);
    return vow;
}

test "core host owned promise: a local send's vow is a promise a session call waits on" {
    var f: Fixture = undefined;
    try f.init(0x90, "127.0.0.1:7951");
    defer f.deinit();
    var resolver: u64 = 0;
    const vow = try localVow(&f, &resolver);
    const promise = try f.host.vowCapability(vow);
    defer f.host.releaseCapabilityTerminal(promise);
    // The same vow asked twice is one promise.
    const again = try f.host.vowCapability(vow);
    try std.testing.expectEqual(promise, again);
    f.host.releaseCapabilityTerminal(again);

    const call = try f.host.callCapability(a, f.pair.a, promise, "session call", &.{}, 512);
    defer call.deinit();
    try f.pump();
    try std.testing.expect(call.result() == .pending);
    try f.expectLog(&.{});

    try f.settle(resolver, f.target);
    try f.expectLog(&.{"session call"});
    try fixture.expectTargetReply(call);
    try f.host.vowRelease(vow);
}

/// The first Host's handle on `home`, an actor of the partner's.
fn carry(f: *Fixture, home: core.Capability, seed: u8) !core.Capability {
    const swiss = try f.partner.publishDurableCapability(@splat(seed), home);
    var fetched: h.CapturedRef = .{};
    try f.host.vowOn(try f.host.fetch(f.pair.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try f.pump();
    return f.host.liftCapability(f.pair.a, try fetched.require());
}

/// Sends and tells from inside a turn that rides no session.
const Relay = struct {
    target: core.Capability,
    sent: *u64,

    pub fn handle(self: *Relay, turn: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        self.sent.* = try turn.send(self.target, "turn send", &.{});
        try turn.tell(self.target, "turn tell", &.{});
        return .{ .void = {} };
    }
};

/// Every way to reach a capability with no session, each made once against
/// `promise` in a fixed order, so one log line order proves the queue's.
const Waiting = struct {
    sent: u64,
    turn_sent: u64 = 0,
    relayed: u64,
    call: *core.Host.Call,
    forwarded: *core.Host.Call,
    forwarder: core.Capability,
    relay: core.Capability,
    refused: ?anyerror = null,

    const order: []const []const u8 = &.{ "send", "tell", "call", "forwarded", "turn send", "turn tell" };

    fn begin(self: *Waiting, f: *Fixture, promise: core.Capability) !void {
        const arena = f.arena.allocator();
        self.refused = null;
        self.turn_sent = 0;
        self.forwarder = try fixture.spawn(&f.host, fixture.Forwarder, .{ .target = promise, .refused = &self.refused });
        self.relay = try fixture.spawn(&f.host, Relay, .{ .target = promise, .sent = &self.turn_sent });
        self.sent = try f.host.sendApplicationValues(promise, "send", &.{}, arena);
        try f.host.tellApplicationValues(promise, "tell", &.{}, arena);
        var lease = try f.host.admitPendingWork();
        defer lease.complete();
        self.call = try lease.call(a, promise, "call", &.{}, 512, null);
        self.forwarded = try f.host.callLocalCapability(a, self.forwarder, "go", &.{}, 512);
        self.relayed = try f.host.sendApplicationValues(self.relay, "go", &.{}, arena);
        try f.pump();
        try std.testing.expectEqual(@as(?anyerror, null), self.refused);
        try std.testing.expect(self.turn_sent != 0);
        try std.testing.expect(self.call.result() == .pending and self.forwarded.result() == .pending);
    }

    fn end(self: *Waiting, f: *Fixture) void {
        self.call.deinit();
        self.forwarded.deinit();
        f.host.releaseCapabilityTerminal(self.forwarder);
        f.host.releaseCapabilityTerminal(self.relay);
    }

    fn expectAnswered(self: *Waiting, f: *Fixture) !void {
        try fixture.expectTargetReply(self.call);
        try fixture.expectTargetReply(self.forwarded);
        for ([_]u64{ self.sent, self.turn_sent }) |vow| {
            const kept = f.host.vows.get(vow).?.completion;
            try std.testing.expect(kept == .fulfilled);
            try std.testing.expectEqualStrings("from the target", kept.fulfilled.value.string);
        }
    }

    fn expectFailed(self: *Waiting, f: *Fixture) !void {
        try std.testing.expect(self.call.result() == .failed and self.forwarded.result() == .failed);
        for ([_]u64{ self.sent, self.turn_sent }) |vow|
            try std.testing.expect(f.host.vows.get(vow).?.completion == .failed);
    }
};

const Promise = struct {
    vow: u64,
    resolver: u64 = 0,
    capability: core.Capability,

    fn init(self: *Promise, f: *Fixture) !void {
        self.resolver = 0;
        self.vow = try localVow(f, &self.resolver);
        self.capability = try f.host.vowCapability(self.vow);
    }

    fn deinit(self: *Promise, f: *Fixture) void {
        f.host.releaseCapabilityTerminal(self.capability);
    }
};

test "core host owned promise: a send, tell, call, and forward with no session wait on it in order" {
    var f: Fixture = undefined;
    try f.init(0x92, "127.0.0.1:7953");
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var waiting: Waiting = undefined;
    try waiting.begin(&f, promise.capability);
    defer waiting.end(&f);
    try f.expectLog(&.{});

    try f.settle(promise.resolver, f.target);
    try f.expectLog(Waiting.order);
    try waiting.expectAnswered(&f);
}

test "core host owned promise: what waited with no session reaches a capability another Host carries" {
    try expectReachesFar(false);
    // The home begins to finish once the promise has settled to it.
    try expectReachesFar(true);
}

fn expectReachesFar(finishing: bool) !void {
    var f: Fixture = undefined;
    try f.init(0x94, "127.0.0.1:7955");
    defer f.deinit();
    var far_log: std.ArrayList([]const u8) = .empty;
    defer {
        for (far_log.items) |verb| a.free(verb);
        far_log.deinit(a);
    }
    const home = try fixture.spawn(&f.partner, fixture.Target, .{ .log = &far_log });
    defer f.partner.releaseCapabilityTerminal(home);
    const far = try carry(&f, home, 0x47);
    defer f.host.releaseCapabilityTerminal(far);

    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var waiting: Waiting = undefined;
    try waiting.begin(&f, promise.capability);
    defer waiting.end(&f);

    if (finishing) {
        const quantum = f.host.opts.host_work_quantum;
        f.host.opts.host_work_quantum = 0;
        try f.host.resolverFulfillValue(promise.resolver, .{ .capability = far }, f.arena.allocator());
        const id = f.host.capabilities.resolve(promise.capability).?.deferred;
        try std.testing.expect(f.host.capability_promises.get(id).?.state == .settling);
        try f.host.beginSessionClose(f.pair.a, .{ .finish = .unbounded }, 0);
        f.host.opts.host_work_quantum = quantum;
        f.host.next_work_lane = .session;
        try f.pump();
        try std.testing.expect(f.pair.a.isTerminating());
    } else try f.settle(promise.resolver, far);
    try std.testing.expectEqual(Waiting.order.len, far_log.items.len);
    for (Waiting.order, far_log.items) |want, got| try std.testing.expectEqualStrings(want, got);
    try f.expectLog(&.{});
    try waiting.expectAnswered(&f);
}

test "core host owned promise: a break, or a settlement to data, fails what waited with no session" {
    var f: Fixture = undefined;
    try f.init(0x96, "127.0.0.1:7957");
    defer f.deinit();
    {
        var promise: Promise = undefined;
        try promise.init(&f);
        defer promise.deinit(&f);
        var waiting: Waiting = undefined;
        try waiting.begin(&f, promise.capability);
        defer waiting.end(&f);
        try f.host.resolverBreak(promise.resolver, glowcap.ocapn.engine.Broken.unnamed("no answer"));
        try f.pump();
        try waiting.expectFailed(&f);
    }
    {
        var promise: Promise = undefined;
        try promise.init(&f);
        defer promise.deinit(&f);
        var waiting: Waiting = undefined;
        try waiting.begin(&f, promise.capability);
        defer waiting.end(&f);
        try f.host.resolverFulfillValue(promise.resolver, .{ .string = "data" }, f.arena.allocator());
        try f.pump();
        try waiting.expectFailed(&f);
    }
    try f.expectLog(&.{});
}

test "core host owned promise: a promise settled to another hands on what waited with no session" {
    var f: Fixture = undefined;
    try f.init(0x98, "127.0.0.1:7959");
    defer f.deinit();
    var first: Promise = undefined;
    try first.init(&f);
    defer first.deinit(&f);
    var second: Promise = undefined;
    try second.init(&f);
    defer second.deinit(&f);
    var waiting: Waiting = undefined;
    try waiting.begin(&f, first.capability);
    defer waiting.end(&f);

    try f.settle(first.resolver, second.capability);
    try f.expectLog(&.{});
    try std.testing.expect(waiting.call.result() == .pending);
    try f.settle(second.resolver, f.target);
    try f.expectLog(Waiting.order);
    try waiting.expectAnswered(&f);
}

test "core host owned promise: releasing a waiting send's vow withdraws it, unless a promise watches that vow" {
    var f: Fixture = undefined;
    try f.init(0x9a, "127.0.0.1:7961");
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    const arena = f.arena.allocator();

    const withdrawn = try f.host.sendApplicationValues(promise.capability, "withdrawn", &.{}, arena);
    const watched = try f.host.sendApplicationValues(promise.capability, "watched", &.{}, arena);
    const onward = try f.host.vowCapability(watched);
    defer f.host.releaseCapabilityTerminal(onward);
    const kept = try f.host.sendApplicationValues(promise.capability, "kept", &.{}, arena);

    try f.host.vowRelease(withdrawn);
    try std.testing.expect(f.host.vows.get(withdrawn) == null);
    try f.host.vowRelease(watched);
    try std.testing.expect(f.host.vows.get(watched) != null);

    try f.settle(promise.resolver, f.target);
    try f.expectLog(&.{ "watched", "kept" });
    try std.testing.expect(f.host.vows.get(watched) == null);
    try std.testing.expect(f.host.vows.get(kept).?.completion == .fulfilled);
}

test "core host owned promise: a released send that already left over a session stops hearing its answer" {
    var f: Fixture = undefined;
    try f.init(0x9c, "127.0.0.1:7963");
    defer f.deinit();
    var far_resolver: u64 = 0;
    const home = try fixture.spawn(&f.partner, fixture.Holder, .{ .resolver = &far_resolver });
    defer f.partner.releaseCapabilityTerminal(home);
    const swiss = try f.partner.publishDurableCapability(@splat(0x48), home);
    var fetched: h.CapturedRef = .{};
    try f.host.vowOn(try f.host.fetch(f.pair.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try f.pump();
    const far = try f.host.liftCapability(f.pair.a, try fetched.require());
    defer f.host.releaseCapabilityTerminal(far);

    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    const sent = try f.host.sendApplicationValues(promise.capability, "hold", &.{}, f.arena.allocator());
    try f.settle(promise.resolver, far);
    try std.testing.expect(far_resolver != 0);
    try std.testing.expect(f.host.vows.get(sent).?.completion == .none);

    const rows = f.host.vows.count();
    try f.host.vowRelease(sent);
    try std.testing.expectEqual(rows - 2, f.host.vows.count());
    try f.partner.resolverFulfillValue(far_resolver, .{ .string = "late" }, f.arena.allocator());
    try f.pump();
}

test "core host owned promise: the Host's queue bound admits what waits with no session" {
    var f: Fixture = undefined;
    try f.initLimits(0x9e, "127.0.0.1:7965", .{ .queue_cap = 2 });
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    const arena = f.arena.allocator();

    _ = try f.host.sendApplicationValues(promise.capability, "first", &.{}, arena);
    try f.host.tellApplicationValues(promise.capability, "second", &.{}, arena);
    const rows = f.host.vows.count();
    try std.testing.expectError(error.QueueCapExceeded, f.host.sendApplicationValues(promise.capability, "third", &.{}, arena));
    try std.testing.expectError(error.QueueCapExceeded, f.host.tellApplicationValues(promise.capability, "third", &.{}, arena));
    try std.testing.expectEqual(rows, f.host.vows.count());

    try f.settle(promise.resolver, f.target);
    try f.expectLog(&.{ "first", "second" });
}

test "core host owned promise: a full actor queue holds what waited until its turns run" {
    var f: Fixture = undefined;
    // Six operations wait and the actor queue admits two at a time.
    try f.initWith(0xac, "127.0.0.1:7979", .{ .queue = .{ .max_pending_turns = 2 } });
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var waiting: Waiting = undefined;
    try waiting.begin(&f, promise.capability);
    defer waiting.end(&f);

    try f.settle(promise.resolver, f.target);
    try f.expectLog(Waiting.order);
    try waiting.expectAnswered(&f);
}

test "core host owned promise: what an empty actor queue refuses fails with that cause" {
    var f: Fixture = undefined;
    try f.initWith(0xad, "127.0.0.1:7980", .{ .queue = .{ .max_chunk_bytes = 1024 } });
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    // No queue takes this message, so waiting on turns could never deliver it.
    const large: [2048]u8 = @splat('x');
    const arena = f.arena.allocator();
    const sent = try f.host.sendApplicationValues(promise.capability, "large", &.{.{ .string = &large }}, arena);
    try f.host.tellApplicationValues(promise.capability, "tell", &.{}, arena);

    try f.settle(promise.resolver, f.target);
    try f.expectLog(&.{"tell"});
    try std.testing.expectEqualStrings("ResourceExhausted", f.host.vows.get(sent).?.completion.failed.message.bytes());
    try f.host.vowRelease(sent);
}

test "core host owned promise: Host teardown frees what still waits with no session" {
    var f: Fixture = undefined;
    try f.init(0xa0, "127.0.0.1:7967");
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var waiting: Waiting = undefined;
    try waiting.begin(&f, promise.capability);
    defer waiting.end(&f);
}

/// Queues on `target` from inside a turn that then fails.
const FailingRelay = struct {
    target: core.Capability,
    sent: *u64,

    pub fn handle(self: *FailingRelay, turn: *core.HostTurn, verb: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        if (std.mem.eql(u8, verb.?, "forward")) {
            _ = try turn.forward(self.target, "failed forward", &.{});
        } else {
            self.sent.* = try turn.send(self.target, "failed send", &.{});
            try turn.tell(self.target, "failed tell", &.{});
        }
        return error.TurnFailed;
    }
};

test "core host owned promise: a failed turn withdraws what it queued with no session" {
    var f: Fixture = undefined;
    try f.init(0xa2, "127.0.0.1:7969");
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var sent: u64 = 0;
    const relay = try fixture.spawn(&f.host, FailingRelay, .{ .target = promise.capability, .sent = &sent });
    defer f.host.releaseCapabilityTerminal(relay);

    const asked = try f.host.sendApplicationValues(relay, "send", &.{}, f.arena.allocator());
    const forwarded = try f.host.callLocalCapability(a, relay, "forward", &.{}, 512);
    defer forwarded.deinit();
    try f.pump();
    try std.testing.expect(sent != 0);
    try std.testing.expect(f.host.vows.get(asked).?.completion == .failed);
    try std.testing.expect(f.host.vows.get(sent).?.completion == .failed);
    try std.testing.expect(forwarded.result() == .failed);

    try f.settle(promise.resolver, f.target);
    try f.expectLog(&.{});
}

test "core host owned promise: dropping a call that waits with no session withdraws it" {
    var f: Fixture = undefined;
    try f.init(0xa4, "127.0.0.1:7971");
    defer f.deinit();
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var lease = try f.host.admitPendingWork();
    defer lease.complete();

    const pending = f.host.pendingVowCount();
    const call = try lease.call(a, promise.capability, "dropped", &.{}, 512, null);
    try std.testing.expectEqual(pending + 1, f.host.pendingVowCount());
    call.deinit();
    try std.testing.expectEqual(pending, f.host.pendingVowCount());

    try f.settle(promise.resolver, f.target);
    try f.expectLog(&.{});
}

test "core host owned promise: Host teardown frees what was delivered and never answered" {
    var f: Fixture = undefined;
    try f.init(0xa6, "127.0.0.1:7973");
    defer f.deinit();
    var held: u64 = 0;
    const holder = try fixture.spawn(&f.host, fixture.Holder, .{ .resolver = &held });
    defer f.host.releaseCapabilityTerminal(holder);
    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var waiting: Waiting = undefined;
    try waiting.begin(&f, promise.capability);
    defer waiting.end(&f);

    try f.settle(promise.resolver, holder);
    try std.testing.expect(held != 0);
    try std.testing.expect(waiting.call.result() == .pending and waiting.forwarded.result() == .pending);
}

test "core host owned promise: the session ending fails what it carried for a send with no session" {
    var f: Fixture = undefined;
    try f.init(0xa8, "127.0.0.1:7975");
    defer f.deinit();
    var far_resolver: u64 = 0;
    const home = try fixture.spawn(&f.partner, fixture.Holder, .{ .resolver = &far_resolver });
    defer f.partner.releaseCapabilityTerminal(home);
    const swiss = try f.partner.publishDurableCapability(@splat(0x49), home);
    var fetched: h.CapturedRef = .{};
    try f.host.vowOn(try f.host.fetch(f.pair.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try f.pump();
    const far = try f.host.liftCapability(f.pair.a, try fetched.require());
    defer f.host.releaseCapabilityTerminal(far);

    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var waiting: Waiting = undefined;
    try waiting.begin(&f, promise.capability);
    defer waiting.end(&f);
    try f.settle(promise.resolver, far);
    try std.testing.expect(far_resolver != 0);
    try std.testing.expect(waiting.call.result() == .pending and waiting.forwarded.result() == .pending);

    try f.host.releaseSession(f.pair.a);
    // The pair is gone with its session, so only this Host is driven.
    try h.pumpToQuiescence(a, &.{&f.host}, &.{}, &f.dials);
    try waiting.expectFailed(&f);
}

/// Wait every way on a promise no session owns, settle it, and deliver, with
/// the Host refusing every allocation from `offset` allocations in. `far`
/// settles to a capability the partner carries. `recover` lets memory return
/// and drives to rest. Without it the Host is torn down where the refusal
/// left it. Returns whether a refusal was induced.
fn refusedAt(offset: usize, far: bool, recover: bool) !bool {
    var failing = std.testing.FailingAllocator.init(a, .{});
    var f: Fixture = undefined;
    try f.initWith(0xaa, "127.0.0.1:7977", .{ .allocator = failing.allocator() });
    defer f.deinit();
    var far_log: std.ArrayList([]const u8) = .empty;
    defer {
        for (far_log.items) |verb| a.free(verb);
        far_log.deinit(a);
    }
    const home = try fixture.spawn(&f.partner, fixture.Target, .{ .log = &far_log });
    defer f.partner.releaseCapabilityTerminal(home);
    const carried = try carry(&f, home, 0x4a);
    defer f.host.releaseCapabilityTerminal(carried);

    var promise: Promise = undefined;
    try promise.init(&f);
    defer promise.deinit(&f);
    var refused: ?anyerror = null;
    const forwarder = try fixture.spawn(&f.host, fixture.Forwarder, .{ .target = promise.capability, .refused = &refused });
    defer f.host.releaseCapabilityTerminal(forwarder);
    var lease = try f.host.admitPendingWork();
    defer lease.complete();
    const arena = f.arena.allocator();

    failing.fail_index = failing.alloc_index + offset;
    // Each message names the carried capability, so the queue holds a retain.
    const named: []const core.Value = &.{.{ .capability = carried }};
    // tolerant: the refusal is the one this sweep induced. It commits nothing,
    // and the steps after it show what state it left.
    _ = f.host.sendApplicationValues(promise.capability, "send", named, arena) catch 0;
    // tolerant: the refusal is the one this sweep induced. It commits nothing,
    // and the steps after it show what state it left.
    f.host.tellApplicationValues(promise.capability, "tell", named, arena) catch {};
    // tolerant: the refusal is the one this sweep induced. It commits nothing,
    // and the steps after it show what state it left.
    const call: ?*core.Host.Call = lease.call(a, promise.capability, "call", named, 512, null) catch null;
    defer if (call) |held| held.deinit();
    // tolerant: the refusal is the one this sweep induced. It commits nothing,
    // and the steps after it show what state it left.
    const forwarded: ?*core.Host.Call = f.host.callLocalCapability(a, forwarder, "go", &.{}, 512) catch null;
    defer if (forwarded) |held| held.deinit();
    // tolerant: the refusal is the one this sweep induced. It commits nothing,
    // and the steps after it show what state it left.
    f.pump() catch {};
    // tolerant: the refusal is the one this sweep induced. It commits nothing,
    // and the steps after it show what state it left.
    const settled = if (f.host.resolverFulfillValue(promise.resolver, .{ .capability = if (far) carried else f.target }, arena)) true else |_| false;
    // tolerant: the refusal is the one this sweep induced. It commits nothing,
    // and the steps after it show what state it left.
    f.pump() catch {};
    const induced = failing.has_induced_failure;
    failing.fail_index = std.math.maxInt(usize);
    if (!recover) return induced;

    if (far) {
        // The pair drops a frame whose feed was refused, so the two sides no
        // longer agree and an answer may never arrive. Ending the session
        // must fail whatever it carried.
        try f.host.releaseSession(f.pair.a);
        try h.pumpToQuiescence(a, &.{&f.host}, &.{}, &f.dials);
    } else try f.pump();
    if (settled) for ([_]?*core.Host.Call{ call, forwarded }) |held| {
        if (held) |answered| try std.testing.expect(answered.result() != .pending);
    };
    return induced;
}

fn sweepRefusals(far: bool, recover: bool) !void {
    var offset: usize = 0;
    while (try refusedAt(offset, far, recover)) offset += 1;
    // The pass with no refusal ran every step, so the sweep covered each.
    try std.testing.expect(offset > 8);
}

test "core host owned promise: a refused allocation while waiting or delivering to an actor recovers" {
    try sweepRefusals(false, true);
}

test "core host owned promise: a refused allocation while delivering over a session recovers" {
    try sweepRefusals(true, true);
}

test "core host owned promise: Host teardown after a refused allocation frees every waiter" {
    try sweepRefusals(false, false);
    try sweepRefusals(true, false);
}

/// One Host with no session, a call and a send waiting on a promise it owns,
/// and a close begun over them.
fn closeOverWaiting(pending: core.PendingWork) !void {
    var host = test_host.init(a, @splat(0xb0), .{ .thread_policy = .unchecked });
    defer host.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var log: std.ArrayList([]const u8) = .empty;
    defer {
        for (log.items) |verb| a.free(verb);
        log.deinit(a);
    }
    const target = try fixture.spawn(&host, fixture.Target, .{ .log = &log });
    defer host.releaseCapabilityTerminal(target);
    var resolver: u64 = 0;
    const holder = try fixture.spawn(&host, fixture.Holder, .{ .resolver = &resolver });
    defer host.releaseCapabilityTerminal(holder);
    const vow = try host.sendApplicationValues(holder, "hold", &.{}, arena.allocator());
    try h.pumpToQuiescence(a, &.{&host}, &.{}, &dials);
    const promise = try host.vowCapability(vow);
    defer host.releaseCapabilityTerminal(promise);
    const sent = try host.sendApplicationValues(promise, "send", &.{}, arena.allocator());
    var lease = try host.admitPendingWork();
    const call = try lease.call(a, promise, "call", &.{}, 512, null);
    lease.complete();
    defer call.deinit();

    host.beginClose(pending, 0);
    try host.progressClose(0);
    if (pending == .cancel) {
        try std.testing.expect(call.result() == .failed);
        try std.testing.expectEqual(@as(usize, 0), log.items.len);
        while (try host.nextAction()) |_| {}
        try host.progressClose(0);
        try std.testing.expectEqual(core.Host.LifecyclePhase.closed, host.lifecyclePhase());
        return;
    }
    // A finishing Host keeps what it admitted, as it keeps a deferred answer.
    try std.testing.expect(call.result() == .pending);
    try std.testing.expectEqual(core.Host.LifecyclePhase.finishing, host.lifecyclePhase());
    try host.resolverFulfillValue(resolver, .{ .capability = target }, arena.allocator());
    try host.progressClose(0);
    try fixture.expectTargetReply(call);
    try std.testing.expectEqual(@as(usize, 2), log.items.len);
    try host.vowRelease(sent);
    try host.vowRelease(vow);
    while (try host.nextAction()) |_| {}
    try host.progressClose(0);
    try std.testing.expectEqual(core.Host.LifecyclePhase.closed, host.lifecyclePhase());
}

test "core host owned promise: a finishing Host delivers what waits with no session, then closes" {
    try closeOverWaiting(.{ .finish = .unbounded });
}

test "core host owned promise: a cancelled Host fails what waits with no session and closes" {
    try closeOverWaiting(.cancel);
}
