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

const fixture = @import("pending_fixture.zig");
const Target = fixture.Target;
const Forwarder = fixture.Forwarder;
const Fixture = fixture.Fixture;
const spawn = fixture.spawn;
const expectTargetReply = fixture.expectTargetReply;

test "core host pending target: a call waits on the promise and hears the settled target" {
    var f: Fixture = undefined;
    try f.init(0x70, "127.0.0.1:7931");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);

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
    defer f.host.releaseCapabilityTerminal(promise);
    var refused: ?anyerror = null;
    const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
    defer f.host.releaseCapabilityTerminal(forwarder);

    // A turn with no session of its own.
    const local = try f.host.callLocalCapability(a, forwarder, "go", &.{}, 512);
    defer local.deinit();
    // A turn that arrived over the wire from the partner.
    const swiss = try f.host.publishDurableCapability(@splat(0x46), forwarder);
    var fetched: h.CapturedRef = .{};
    try f.partner.vowOn(try f.partner.fetch(f.pair.b, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try f.pump();
    const remote = try f.partner.liftCapability(f.pair.b, try fetched.require());
    defer f.partner.releaseCapabilityTerminal(remote);
    // The answer and the queued send share a session until the target
    // settles. With one slot free neither may be published.
    {
        const source = f.pair.a;
        const saved = source.pendingOperations();
        defer source.control.pending_operations = saved;
        source.control.pending_operations = std.math.maxInt(u24) - 1;
        const short = try f.partner.callCapability(a, f.pair.b, remote, "go", &.{}, 512);
        defer short.deinit();
        try f.pump();
        try std.testing.expectEqual(@as(?anyerror, error.SessionOperationLimitReached), refused);
        try std.testing.expectEqual(std.math.maxInt(u24) - 1, source.pendingOperations());
        try std.testing.expectEqual(0, source.pending_replies);
        try std.testing.expect(short.result() == .failed);
        refused = null;
    }
    const wire = try f.partner.callCapability(a, f.pair.b, remote, "go", &.{}, 512);
    defer wire.deinit();
    try f.pump();
    try std.testing.expectEqual(@as(?anyerror, null), refused);
    try std.testing.expect(local.result() == .pending and wire.result() == .pending);
    try std.testing.expectEqual(1, f.pair.a.pending_replies);
    try f.expectLog(&.{});

    try f.settle(resolver, f.target);
    try f.expectLog(&.{ "forwarded", "forwarded" });
    try expectTargetReply(local);
    try expectTargetReply(wire);
    try std.testing.expectEqual(0, f.pair.a.pending_replies);
}

test "core host pending target: a promise settled to a pending promise hands its operations on in order" {
    try expectHandoff(false);
    try expectHandoff(true);
}

fn expectHandoff(destination_busy: bool) !void {
    var f: Fixture = undefined;
    try f.init(0x74, "127.0.0.1:7933");
    defer f.deinit();
    var first_resolver: u64 = 0;
    const first = try f.pendingPromise(&first_resolver);
    defer f.host.releaseCapabilityTerminal(first);
    var second_resolver: u64 = 0;
    const second = try f.pendingPromise(&second_resolver);
    defer f.host.releaseCapabilityTerminal(second);
    const arena = f.arena.allocator();

    if (destination_busy) _ = try f.host.sendValues(f.pair.a, second, "held by the second", &.{}, arena);
    const cancelled = try f.host.sendValues(f.pair.a, first, "withdrawn before transfer", &.{}, arena);
    const moved = try f.host.callCapability(a, f.pair.a, first, "moved call", &.{}, 512);
    defer moved.deinit();
    try f.host.tellValues(f.pair.a, first, "moved tell", &.{}, arena);
    const retains = f.host.capabilities.retainCount(f.target).?;
    const released = try f.host.sendValues(f.pair.a, first, "released after the move", &.{
        .{ .capability = f.target },
        .{ .capability = f.target },
    }, arena);
    try std.testing.expectEqual(retains + 2, f.host.capabilities.retainCount(f.target).?);

    try f.host.vowRelease(cancelled);
    const source = f.host.capabilities.resolve(first).?.deferred;
    const destination = f.host.capabilities.resolve(second).?.deferred;
    const storage = @intFromPtr(f.host.capability_promises.getPtr(source).?.operations().unpopped().ptr);
    const queues = &f.host.promise_queues;
    const caller = f.pair.a.peer_handle;
    try f.settle(first_resolver, second);
    const counts = queues.owners.getPtr(caller).?;
    try std.testing.expectEqual(destination, counts.id);
    try std.testing.expectEqual(0, counts.others.count());
    try std.testing.expectEqual(@as(usize, if (destination_busy) 4 else 3), counts.count);
    if (!destination_busy) {
        const queue = f.host.capability_promises.getPtr(destination).?.operations().unpopped();
        try std.testing.expectEqual(storage, @intFromPtr(queue.ptr));
    }
    try f.expectLog(&.{});
    try std.testing.expect(moved.result() == .pending);
    // A new send takes the tail. Cancel the moved vow from the middle,
    // returning both retains without disturbing either neighbor.
    _ = try f.host.sendValues(f.pair.a, first, "sent after the move", &.{}, arena);
    try f.host.vowRelease(released);
    try std.testing.expectEqual(retains, f.host.capabilities.retainCount(f.target).?);

    try f.settle(second_resolver, f.target);
    try std.testing.expect(queues.first(caller) == null);
    const expected = [_][]const u8{ "held by the second", "moved call", "moved tell", "sent after the move" };
    try f.expectLog(if (destination_busy) &expected else expected[1..]);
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
    defer bystander.releaseCapabilityTerminal(minted);
    const minter = try spawn(&bystander, Minter, .{ .minted = minted });
    defer bystander.releaseCapabilityTerminal(minter);
    const swiss = try bystander.publishDurableCapability(@splat(0x47), minter);
    var fetched: h.CapturedRef = .{};
    try f.host.vowOn(try f.host.fetch(far.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &.{ &f.host, &bystander }, &.{far}, &dials);
    const remote = try f.host.liftCapability(far.a, try fetched.require());
    defer f.host.releaseCapabilityTerminal(remote);

    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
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
    defer f.host.releaseCapabilityTerminal(promise);
    var refused: ?anyerror = null;
    const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
    defer f.host.releaseCapabilityTerminal(forwarder);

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
    defer bystander.releaseCapabilityTerminal(minted);
    const swiss = try bystander.publishDurableCapability(@splat(0x48), minted);
    var fetched: h.CapturedRef = .{};
    try f.host.vowOn(try f.host.fetch(far.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, &.{ &f.host, &bystander }, &.{far}, &dials);
    const remote = try f.host.liftCapability(far.a, try fetched.require());
    defer f.host.releaseCapabilityTerminal(remote);

    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
    const vow = try f.host.sendValues(f.pair.a, promise, "watched send", &.{}, f.arena.allocator());
    const watching = try f.host.vowCapability(vow);
    defer f.host.releaseCapabilityTerminal(watching);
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
        defer f.host.releaseCapabilityTerminal(promise);
        var refused: ?anyerror = null;
        const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
        defer f.host.releaseCapabilityTerminal(forwarder);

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

test "core host pending target: promise handoff merges two callers' queues before one departs" {
    var f: Fixture = undefined;
    try f.init(0x64, "127.0.0.1:7941");
    defer f.deinit();
    var bystander = test_host.init(a, @splat(0x66), .{ .thread_policy = .unchecked });
    defer bystander.deinit();
    const far = try h.host_pair.openPair(&f.host, &bystander, "127.0.0.1:7942");
    var first_resolver: u64 = 0;
    const first = try f.pendingPromise(&first_resolver);
    defer f.host.releaseCapabilityTerminal(first);
    var second_resolver: u64 = 0;
    const second = try f.pendingPromise(&second_resolver);
    defer f.host.releaseCapabilityTerminal(second);

    // Each caller reached a different queue first. The move must combine
    // both callers' counts and preserve the destination's earlier work.
    const arena = f.arena.allocator();
    try f.host.tellValues(far.a, first, "withdraw moved", &.{}, arena);
    try f.host.tellValues(f.pair.a, second, "keep first", &.{}, arena);
    try f.host.tellValues(far.a, second, "withdraw original", &.{}, arena);
    try f.host.tellValues(f.pair.a, first, "keep second", &.{}, arena);
    try f.settle(first_resolver, second);
    try f.host.releaseSession(far.a);
    try f.settle(second_resolver, f.target);
    try f.expectLog(&.{ "keep first", "keep second" });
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
    defer f.host.releaseCapabilityTerminal(promise);

    // The departing caller has a private queue and shares another.
    // Closing must drain the first and preserve the other caller's work.
    var other_resolver: u64 = 0;
    const other = try f.pendingPromise(&other_resolver);
    defer f.host.releaseCapabilityTerminal(other);
    for (0..64) |_| try f.host.tellValues(far.a, other, "withdrawn", &.{}, f.arena.allocator());
    const id = f.host.capabilities.resolve(other).?.deferred;
    const burst = f.host.capability_promises.getPtr(id).?.operations().list;
    try std.testing.expect(burst.capacity * @sizeOf(@TypeOf(burst.items[0])) > glowcap.actors.steady_list_bytes);

    const Listener = struct {
        fixture: *Fixture,
        target: core.Capability,
        cancel: ?*core.Host.Call = null,
        failure: ?anyerror = null,

        fn onBreak(ctx: ?*anyopaque, resolution: glowcap.actors.Resolution) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (resolution != .broken) return;
            // Appending must preserve both sides of the interrupted scan.
            const env = self.fixture;
            env.host.tellValues(env.pair.a, self.target, "appended", &.{}, env.arena.allocator()) catch |err| {
                self.failure = err;
                return;
            };
            env.host.promise_queues.check(&env.host);
            self.cancel.?.deinit();
            self.cancel = null;
        }
    };
    var listener: Listener = .{ .fixture = &f, .target = promise };
    defer if (listener.cancel) |call| call.deinit();

    // A retained capability and a result vow both interrupt compaction.
    // Their releases must see a consistent queue, and the other caller's
    // deliveries must still run in order.
    const arena = f.arena.allocator();
    try f.host.tellValues(f.pair.a, promise, "first", &.{}, arena);
    try f.host.tellValues(far.a, promise, "withdraw", &.{}, arena);
    try f.host.tellValues(far.a, promise, "release argument", &.{.{ .capability = f.target }}, arena);
    try f.host.tellValues(far.a, promise, "withdraw again", &.{}, arena);
    try f.host.tellValues(f.pair.a, promise, "second", &.{}, arena);
    const watched = try f.host.sendValues(far.a, promise, "watched", &.{}, arena);
    listener.cancel = try f.host.callCapability(a, f.pair.a, promise, "cancelled", &.{}, 512);
    try f.host.vowOn(watched, .{ .ctx = &listener, .func = Listener.onBreak });
    const from_far = try f.host.callCapability(a, far.a, promise, "from far", &.{}, 512);
    defer from_far.deinit();
    const from_home = try f.host.callCapability(a, f.pair.a, promise, "from home", &.{}, 512);
    defer from_home.deinit();

    try f.host.tellValues(far.a, promise, "last withdrawn", &.{}, arena);
    try f.host.releaseSession(far.a);
    try f.host.vat.drive();
    if (listener.failure) |err| return err;
    try std.testing.expect(listener.cancel == null);
    try std.testing.expect(from_far.result() == .failed);
    try std.testing.expectEqual(0, f.host.capability_promises.getPtr(id).?.operations().list.capacity);
    try std.testing.expect(from_home.result() == .pending);

    try f.settle(other_resolver, f.target);
    try f.expectLog(&.{});
    try f.settle(resolver, f.target);
    try expectTargetReply(from_home);
    try f.expectLog(&.{ "first", "second", "from home", "appended" });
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
    defer f.host.releaseCapabilityTerminal(promise);
    var refused: ?anyerror = null;
    const forwarder = try spawn(&f.host, Forwarder, .{ .target = promise, .refused = &refused });
    defer f.host.releaseCapabilityTerminal(forwarder);

    // The bystander calls the forwarder, so the turn runs on its session
    // while the promise belongs to the fixture's pair.
    const swiss = try f.host.publishDurableCapability(@splat(0x49), forwarder);
    var fetched: h.CapturedRef = .{};
    try bystander.vowOn(try bystander.fetch(far.b, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, everyone, pairs, &dials);
    const remote = try bystander.liftCapability(far.b, try fetched.require());
    defer bystander.releaseCapabilityTerminal(remote);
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
    defer f.host.releaseCapabilityTerminal(first);
    var second_resolver: u64 = 0;
    const second = try f.pendingPromise(&second_resolver);
    defer f.host.releaseCapabilityTerminal(second);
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

test "session accounting: only committed projections schedule another settlement" {
    var f: Fixture = undefined;
    try f.init(0x65, "127.0.0.1:7942");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
    try f.host.resolverBreak(resolver, glowcap.ocapn.engine.Broken.unnamed("no answer"));
    try f.pump();

    const reserved = f.host.node.actions.promise_settlements;
    const before = f.host.node.queuedActions().len;
    const state = &f.pair.a.served.port.peer.session_state;
    {
        const limit = state.limits.max_inbound_answers;
        defer state.limits.max_inbound_answers = limit;
        state.limits.max_inbound_answers = state.inboundAnswerObligationCount();
        for (0..4) |_| try std.testing.expectError(error.InboundAnswerCapExceeded, f.host.lowerCapability(f.pair.a, promise));
    }
    try std.testing.expectEqual(before, f.host.node.queuedActions().len);
    var prepared = try f.host.prepareCapability(f.pair.a, promise);
    prepared.deinit();
    try std.testing.expectEqual(reserved, f.host.node.actions.promise_settlements);
    try std.testing.expectEqual(before, f.host.node.queuedActions().len);
    _ = try f.host.lowerCapability(f.pair.a, promise);
    try std.testing.expectEqual(before + 1, f.host.node.queuedActions().len);
}

test "session accounting: an invalid argument cannot wake a settling target" {
    var f: Fixture = undefined;
    try f.init(0x67, "127.0.0.1:7944");
    defer f.deinit();
    var resolver: u64 = 0;
    const promise = try f.pendingPromise(&resolver);
    defer f.host.releaseCapabilityTerminal(promise);
    const foreign = try spawn(&f.partner, Target, .{ .log = &f.log });
    defer f.partner.releaseCapabilityTerminal(foreign);

    const quantum = f.host.opts.host_work_quantum;
    defer f.host.opts.host_work_quantum = quantum;
    f.host.opts.host_work_quantum = 0;
    const arena = f.arena.allocator();
    try f.host.resolverFulfillValue(resolver, .{ .capability = f.target }, arena);
    const id = f.host.capabilities.resolve(promise).?.deferred;
    try std.testing.expect(f.host.capability_promises.get(id).?.state == .settling);
    const before = f.host.node.queuedActions().len;
    const reserved = f.host.node.actions.promise_settlements;
    try std.testing.expectError(error.UnknownCapability, f.host.sendValues(f.pair.a, promise, "refused", &.{.{ .capability = foreign }}, arena));
    try std.testing.expectEqual(before, f.host.node.queuedActions().len);
    try std.testing.expectEqual(reserved, f.host.node.actions.promise_settlements);
}
