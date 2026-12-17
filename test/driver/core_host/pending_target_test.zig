//! A promise still pending is a target like any other. A send, a tell, a
//! call, and a forward each wait on it and reach what it settles to, in the
//! order they were made, and each answer is the settled target's own. A
//! promise that settles to another pending promise hands its waiting
//! operations on, behind what that promise already holds. Releasing a
//! waiting call or vow withdraws exactly its own operation.

const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("harness.zig");
const test_host = @import("../../support/core_host.zig");

const core = glowcap.driver.core;
const a = std.testing.allocator;

/// Records each verb in arrival order and answers with its own name.
const Target = struct {
    log: *std.ArrayList([]const u8),

    pub fn handle(self: *Target, turn: *core.HostTurn, verb: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        try self.log.append(a, try a.dupe(u8, verb orelse ""));
        return .{ .string = "from the target" };
    }
};

/// Holds its answer until the test settles it through `resolver`.
const Holder = struct {
    resolver: *u64,

    pub fn handle(self: *Holder, turn: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        self.resolver.* = try turn.deferAnswer();
        return .{ .void = {} };
    }
};

/// Forwards every call to `target`, so its caller's answer is the target's.
const Forwarder = struct {
    target: core.Capability,
    refused: *?anyerror,

    pub fn handle(self: *Forwarder, turn: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        return turn.forward(self.target, "forwarded", &.{}) catch |err| {
            self.refused.* = err;
            return err;
        };
    }
};

fn spawn(host: *core.Host, comptime B: type, initial: B) !core.Capability {
    const reservation = try host.reserveFreshCapability(null);
    const actor = try host.vat.spawn(core.Hosting(B), .{ .inner = initial });
    return host.adoptReservedLocalCapability(reservation, actor);
}

/// Two Hosts, a target on the first, and promises there that stay pending
/// until the test settles them.
const Fixture = struct {
    host: core.Host,
    partner: core.Host,
    pair: h.Pair,
    dials: std.ArrayList(h.ParkedDial) = .empty,
    arena: std.heap.ArenaAllocator,
    log: std.ArrayList([]const u8) = .empty,
    target: core.Capability,

    fn init(self: *Fixture, seed: u8, address: []const u8) !void {
        return self.initLimits(seed, address, .{});
    }

    fn initLimits(self: *Fixture, seed: u8, address: []const u8, limits: glowcap.ocapn.engine.SessionLimits) !void {
        self.* = .{
            .host = test_host.init(a, @splat(seed), .{ .thread_policy = .unchecked, .limits = limits }),
            .partner = test_host.init(a, @splat(seed + 1), .{ .thread_policy = .unchecked }),
            .pair = undefined,
            .arena = std.heap.ArenaAllocator.init(a),
            .target = undefined,
        };
        self.pair = try h.host_pair.openPair(&self.host, &self.partner, address);
        self.target = try spawn(&self.host, Target, .{ .log = &self.log });
    }

    fn deinit(self: *Fixture) void {
        self.host.releaseCapabilityTerminal(self.target, null);
        for (self.log.items) |verb| a.free(verb);
        self.log.deinit(a);
        self.arena.deinit();
        h.deinitParked(a, &self.dials);
        self.partner.deinit();
        self.host.deinit();
    }

    fn pump(self: *Fixture) !void {
        try h.pumpToQuiescence(a, &.{ &self.host, &self.partner }, &.{self.pair}, &self.dials);
    }

    /// A promise for an answer nobody has given yet. `resolver` settles it.
    fn pendingPromise(self: *Fixture, resolver: *u64) !core.Capability {
        const holder = try spawn(&self.host, Holder, .{ .resolver = resolver });
        defer self.host.releaseCapabilityTerminal(holder, null);
        const vow = try self.host.sendValues(self.pair.a, holder, "hold", &.{}, self.arena.allocator());
        const promise = try self.host.vowCapability(vow);
        try self.pump();
        try std.testing.expect(resolver.* != 0);
        return promise;
    }

    fn settle(self: *Fixture, resolver: u64, to: core.Capability) !void {
        try self.host.resolverFulfillValue(resolver, .{ .capability = to }, self.arena.allocator());
        try self.pump();
    }

    fn expectLog(self: *Fixture, expected: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, self.log.items.len);
        for (expected, self.log.items) |want, got| try std.testing.expectEqualStrings(want, got);
    }
};

fn expectTargetReply(call: *core.Host.Call) !void {
    try std.testing.expect(call.result() == .ready);
    try std.testing.expectEqualStrings("from the target", call.result().ready.string);
}

test "core host pending target: a call waits on the promise and hears the settled target" {
    var f: Fixture = undefined;
    try f.init(0x70, "127.0.0.1:7931");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise, null);

    const over_session = try f.host.callCapability(a, f.pair.a, promise, "session call", &.{}, 512);
    defer over_session.deinit();
    var lease = try f.host.admitPendingWork();
    const sessionless = try lease.call(a, promise, "sessionless call", &.{}, 512, null);
    lease.complete();
    defer sessionless.deinit();
    const withdrawn = try f.host.callCapability(a, f.pair.a, promise, "withdrawn call", &.{}, 512);
    try f.pump();
    try std.testing.expect(over_session.result() == .pending and sessionless.result() == .pending);
    try f.expectLog(&.{});
    // Releasing a waiting call takes its own operation out of the queue.
    withdrawn.deinit();

    try f.settle(resolver, f.target);
    try f.expectLog(&.{ "session call", "sessionless call" });
    try expectTargetReply(over_session);
    try expectTargetReply(sessionless);
}

test "core host pending target: a forward waits on the promise and answers its caller" {
    var f: Fixture = undefined;
    try f.init(0x72, "127.0.0.1:7932");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise, null);
    var refused: ?anyerror = null;
    const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
    defer f.host.releaseCapabilityTerminal(forwarder, null);

    // A turn with no session of its own.
    const local = try f.host.callLocalCapability(a, forwarder, "go", &.{}, 512);
    defer local.deinit();
    // A turn that arrived over the wire from the partner.
    const swiss = try f.host.publishDurableCapability(@splat(0x46), forwarder);
    var fetched: h.CapturedRef = .{};
    try f.partner.vowOn(try f.partner.fetch(f.pair.b, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try f.pump();
    const remote = try f.partner.liftCapability(f.pair.b, try fetched.require());
    defer f.partner.releaseCapabilityTerminal(remote, null);
    const wire = try f.partner.callCapability(a, f.pair.b, remote, "go", &.{}, 512);
    defer wire.deinit();
    try f.pump();
    try std.testing.expectEqual(@as(?anyerror, null), refused);
    try std.testing.expect(local.result() == .pending and wire.result() == .pending);
    try f.expectLog(&.{});

    try f.settle(resolver, f.target);
    try f.expectLog(&.{ "forwarded", "forwarded" });
    try expectTargetReply(local);
    try expectTargetReply(wire);
}

test "core host pending target: a promise settled to a pending promise hands its operations on in order" {
    var f: Fixture = undefined;
    try f.init(0x74, "127.0.0.1:7933");
    defer f.deinit();
    var first_resolver: u64 = 0;
    const first = try f.pendingPromise(&first_resolver);
    defer f.host.releaseCapabilityTerminal(first, null);
    var second_resolver: u64 = 0;
    const second = try f.pendingPromise(&second_resolver);
    defer f.host.releaseCapabilityTerminal(second, null);
    const arena = f.arena.allocator();

    _ = try f.host.sendValues(f.pair.a, second, "held by the second", &.{}, arena);
    const moved = try f.host.callCapability(a, f.pair.a, first, "moved call", &.{}, 512);
    defer moved.deinit();
    try f.host.tellValues(f.pair.a, first, "moved tell", &.{}, arena);
    const released = try f.host.sendValues(f.pair.a, first, "released after the move", &.{}, arena);

    try f.settle(first_resolver, second);
    try f.expectLog(&.{});
    try std.testing.expect(moved.result() == .pending);
    // The moved vow still withdraws its own operation, now from the second.
    try f.host.vowRelease(released);
    // A send to the first promise now waits behind what moved.
    _ = try f.host.sendValues(f.pair.a, first, "sent after the move", &.{}, arena);

    try f.settle(second_resolver, f.target);
    try f.expectLog(&.{ "held by the second", "moved call", "moved tell", "sent after the move" });
    try expectTargetReply(moved);
}

/// Answers with a capability of its own, which only the session it arrived
/// on can read.
const Minter = struct {
    minted: core.Capability,

    pub fn handle(self: *Minter, turn: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        return .{ .capability = self.minted };
    }
};

test "core host pending target: a waiting call reads its answer on the session the promise settled to" {
    var f: Fixture = undefined;
    try f.init(0x76, "127.0.0.1:7934");
    defer f.deinit();
    var bystander = test_host.init(a, @splat(0x78), .{ .thread_policy = .unchecked });
    defer bystander.deinit();
    const far = try h.host_pair.openPair(&f.host, &bystander, "127.0.0.1:7935");
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer h.deinitParked(a, &dials);

    var log: std.ArrayList([]const u8) = .empty;
    defer log.deinit(a);
    const minted = try spawn(&bystander, Target, .{ .log = &log });
    defer bystander.releaseCapabilityTerminal(minted, null);
    const minter = try spawn(&bystander, Minter, .{ .minted = minted });
    defer bystander.releaseCapabilityTerminal(minter, null);
    const swiss = try bystander.publishDurableCapability(@splat(0x47), minter);
    var fetched: h.CapturedRef = .{};
    try f.host.vowOn(try f.host.fetch(far.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &.{ &f.host, &bystander }, &.{far}, &dials);
    const remote = try f.host.liftCapability(far.a, try fetched.require());
    defer f.host.releaseCapabilityTerminal(remote, null);

    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise, null);
    // The call waits on the promise's own session, not the bystander's.
    const call = try f.host.callCapability(a, f.pair.a, promise, "mint", &.{}, 512);
    defer call.deinit();
    try f.host.resolverFulfillValue(resolver, .{ .capability = remote }, f.arena.allocator());
    try h.pumpToQuiescence(a, &.{ &f.host, &f.partner, &bystander }, &.{ f.pair, far }, &dials);

    try std.testing.expect(call.result() == .ready);
    const answer = call.result().ready.capability;
    try std.testing.expectEqual(far.a, (try f.host.capabilitySession(answer)).?);
}

test "core host pending target: closing the promise's session fails what waits on it" {
    var f: Fixture = undefined;
    try f.init(0x7a, "127.0.0.1:7936");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise, null);
    var refused: ?anyerror = null;
    const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
    defer f.host.releaseCapabilityTerminal(forwarder, null);

    const call = try f.host.callCapability(a, f.pair.a, promise, "call", &.{}, 512);
    defer call.deinit();
    const forwarded = try f.host.callLocalCapability(a, forwarder, "go", &.{}, 512);
    defer forwarded.deinit();
    try f.pump();
    try std.testing.expect(call.result() == .pending and forwarded.result() == .pending);

    try f.host.releaseSession(f.pair.a);
    try f.host.vat.drive();
    try std.testing.expect(call.result() == .failed);
    try std.testing.expect(forwarded.result() == .failed);
    try f.expectLog(&.{});
}

test "core host pending target: a released vow a promise still watches hears a far target's answer" {
    var f: Fixture = undefined;
    try f.init(0x7c, "127.0.0.1:7937");
    defer f.deinit();
    var bystander = test_host.init(a, @splat(0x6a), .{ .thread_policy = .unchecked });
    defer bystander.deinit();
    const far = try h.host_pair.openPair(&f.host, &bystander, "127.0.0.1:7939");
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer h.deinitParked(a, &dials);

    var log: std.ArrayList([]const u8) = .empty;
    defer {
        for (log.items) |line| a.free(line);
        log.deinit(a);
    }
    const minted = try spawn(&bystander, Target, .{ .log = &log });
    defer bystander.releaseCapabilityTerminal(minted, null);
    const swiss = try bystander.publishDurableCapability(@splat(0x48), minted);
    var fetched: h.CapturedRef = .{};
    try f.host.vowOn(try f.host.fetch(far.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &.{ &f.host, &bystander }, &.{far}, &dials);
    const remote = try f.host.liftCapability(far.a, try fetched.require());
    defer f.host.releaseCapabilityTerminal(remote, null);

    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise, null);
    const vow = try f.host.sendValues(f.pair.a, promise, "watched send", &.{}, f.arena.allocator());
    const watching = try f.host.vowCapability(vow);
    defer f.host.releaseCapabilityTerminal(watching, null);
    try f.host.vowRelease(vow);

    try f.host.resolverFulfillValue(resolver, .{ .capability = remote }, f.arena.allocator());
    try h.pumpToQuiescence(a, &.{ &f.host, &f.partner, &bystander }, &.{ f.pair, far }, &dials);
    try std.testing.expectEqual(@as(usize, 1), log.items.len);
    try std.testing.expectEqualStrings("watched send", log.items[0]);
}

test "core host pending target: Host teardown fails a forward still waiting" {
    var f: Fixture = undefined;
    try f.init(0x7e, "127.0.0.1:7938");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    var refused: ?anyerror = null;
    const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
    const forwarded = try f.host.callLocalCapability(a, forwarder, "go", &.{}, 512);
    defer forwarded.deinit();
    try f.pump();
    try std.testing.expect(forwarded.result() == .pending);
    // The fixture's teardown destroys the Host with the forward queued. The
    // testing allocator reports a completion box nothing released.
}

test "core host pending target: a promise that breaks or settles to data fails what waits on it" {
    var f: Fixture = undefined;
    try f.init(0x62, "127.0.0.1:7940");
    defer f.deinit();
    inline for (.{ "broken", "data" }) |outcome| {
        var resolver: u64 = 0;
        const promise = try f.pendingPromise(&resolver);
        defer f.host.releaseCapabilityTerminal(promise, null);
        var refused: ?anyerror = null;
        const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
        defer f.host.releaseCapabilityTerminal(forwarder, null);

        const call = try f.host.callCapability(a, f.pair.a, promise, "call", &.{}, 512);
        defer call.deinit();
        const forwarded = try f.host.callLocalCapability(a, forwarder, "go", &.{}, 512);
        defer forwarded.deinit();
        try f.pump();
        try std.testing.expect(call.result() == .pending and forwarded.result() == .pending);

        if (comptime std.mem.eql(u8, outcome, "broken")) {
            try f.host.resolverBreak(resolver, glowcap.ocapn.engine.Broken.unnamed("no answer"));
        } else {
            try f.host.resolverFulfillValue(resolver, .{ .string = "not callable" }, f.arena.allocator());
        }
        try f.pump();
        try std.testing.expect(call.result() == .failed);
        try std.testing.expect(forwarded.result() == .failed);
    }
    try f.expectLog(&.{});
}

test "core host pending target: closing a caller's session fails its call and leaves the others waiting" {
    var f: Fixture = undefined;
    try f.init(0x64, "127.0.0.1:7941");
    defer f.deinit();
    var bystander = test_host.init(a, @splat(0x66), .{ .thread_policy = .unchecked });
    defer bystander.deinit();
    const far = try h.host_pair.openPair(&f.host, &bystander, "127.0.0.1:7942");
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise, null);

    // The promise belongs to the fixture's pair. One call waits under the
    // bystander's session, one under the promise's own.
    const from_far = try f.host.callCapability(a, far.a, promise, "from far", &.{}, 512);
    defer from_far.deinit();
    const from_home = try f.host.callCapability(a, f.pair.a, promise, "from home", &.{}, 512);
    defer from_home.deinit();

    try f.host.releaseSession(far.a);
    try f.host.vat.drive();
    try std.testing.expect(from_far.result() == .failed);
    try std.testing.expect(from_home.result() == .pending);

    try f.settle(resolver, f.target);
    try expectTargetReply(from_home);
    try f.expectLog(&.{"from home"});
}

test "core host pending target: a forward from another session's turn waits and answers that session" {
    var f: Fixture = undefined;
    try f.init(0x68, "127.0.0.1:7943");
    defer f.deinit();
    var bystander = test_host.init(a, @splat(0x6c), .{ .thread_policy = .unchecked });
    defer bystander.deinit();
    const far = try h.host_pair.openPair(&f.host, &bystander, "127.0.0.1:7944");
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer h.deinitParked(a, &dials);
    const everyone: []const *core.Host = &.{ &f.host, &f.partner, &bystander };
    const pairs: []const h.Pair = &.{ f.pair, far };

    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise, null);
    var refused: ?anyerror = null;
    const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
    defer f.host.releaseCapabilityTerminal(forwarder, null);

    // The bystander calls the forwarder, so the turn runs on its session
    // while the promise belongs to the fixture's pair.
    const swiss = try f.host.publishDurableCapability(@splat(0x49), forwarder);
    var fetched: h.CapturedRef = .{};
    try bystander.vowOn(try bystander.fetch(far.b, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, everyone, pairs, &dials);
    const remote = try bystander.liftCapability(far.b, try fetched.require());
    defer bystander.releaseCapabilityTerminal(remote, null);
    const wire = try bystander.callCapability(a, far.b, remote, "go", &.{}, 512);
    defer wire.deinit();
    try h.pumpToQuiescence(a, everyone, pairs, &dials);
    try std.testing.expectEqual(@as(?anyerror, null), refused);
    try std.testing.expect(wire.result() == .pending);

    try f.host.resolverFulfillValue(resolver, .{ .capability = f.target }, f.arena.allocator());
    try h.pumpToQuiescence(a, everyone, pairs, &dials);
    try f.expectLog(&.{"forwarded"});
    try expectTargetReply(wire);
}

test "core host pending target: a hand-on fails nothing past the queue bound, and the row then admits no more" {
    var f: Fixture = undefined;
    try f.initLimits(0x5e, "127.0.0.1:7945", .{ .queue_cap = 2 });
    defer f.deinit();
    var first_resolver: u64 = 0;
    const first = try f.pendingPromise(&first_resolver);
    defer f.host.releaseCapabilityTerminal(first, null);
    var second_resolver: u64 = 0;
    const second = try f.pendingPromise(&second_resolver);
    defer f.host.releaseCapabilityTerminal(second, null);
    const arena = f.arena.allocator();

    const call = try f.host.callCapability(a, f.pair.a, first, "moved call", &.{}, 512);
    defer call.deinit();
    try f.host.tellValues(f.pair.a, first, "moved tell", &.{}, arena);
    try std.testing.expectError(error.QueueCapExceeded, f.host.callCapability(a, f.pair.a, first, "refused", &.{}, 512));
    const held = try f.host.callCapability(a, f.pair.a, second, "held", &.{}, 512);
    defer held.deinit();

    // The second promise now holds three against a bound of two. Nothing
    // admitted fails, and nothing more is admitted.
    try f.settle(first_resolver, second);
    try std.testing.expect(call.result() == .pending and held.result() == .pending);
    try std.testing.expectError(error.QueueCapExceeded, f.host.tellValues(f.pair.a, second, "refused", &.{}, arena));
    try std.testing.expectError(error.QueueCapExceeded, f.host.tellValues(f.pair.a, first, "refused", &.{}, arena));

    try f.settle(second_resolver, f.target);
    try f.expectLog(&.{ "held", "moved call", "moved tell" });
    try expectTargetReply(call);
    try expectTargetReply(held);
}
