//! Owned sends share routing and settlement with the public vow producers.
const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("harness.zig");
const support = @import("../../support/core_host.zig");
const driver = glowcap.driver.core;
const a = std.testing.allocator;

const Echo = struct {
    calls: *usize,
    pub fn handle(self: *Echo, turn: *driver.HostTurn, selector: ?[]const u8, args: driver.Args) !driver.Value {
        defer turn.releaseArguments(args);
        const verb = selector orelse return error.NoSuchMethod;
        const arg_values = try args.values();
        self.calls.* += 1;
        if (std.mem.eql(u8, verb, "break")) return error.Refused;
        return arg_values[0];
    }
};

const RetainingActor = struct {
    host: *driver.Host,
    capability: driver.Capability,
    released: *bool,
    refused_reentry: ?*bool = null,
    spawn_on_retirement: bool = false,
    pub fn handle(_: *RetainingActor, _: *glowcap.actors.Turn, _: glowcap.actors.Delivery) !glowcap.ocapn.model.Argument {
        return .{ .void = {} };
    }
    pub fn deinit(self: *RetainingActor, _: std.mem.Allocator) void {
        if (self.refused_reentry) |refused| {
            refused.* = if (self.host.refuseReentry()) |_| false else |err| err == error.ReenteredHost;
        }
        if (self.spawn_on_retirement) for (0..64) |_| {
            // Zig destructor effects may resize the actor index while the
            // next outer frame is opening. No borrowed cell may cross that.
            _ = self.host.vat.spawn(h.Widget, .{}) catch unreachable;
        };
        self.host.releaseCapabilityTerminal(self.capability);
        self.released.* = true;
    }
};

test "core host: aggregate destruction retires remote authority before actor destructors" {
    var client = support.init(a, @splat(0x57), driver.Host.Options.init(.unchecked, h.frame_cap));
    var server = support.init(a, @splat(0x58), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7914", &dials);
    try pair.a.served.port.peer.importObject(7);
    const remote = try client.liftCapability(pair.a, .{ .far = glowcap.ocapn.model.FarRef.object(7) });
    var released = false;
    _ = try client.vat.spawn(RetainingActor, .{ .host = &client, .capability = remote, .released = &released });
    client.deinit();
    try std.testing.expect(released);
}

/// Releases its owned call from inside the listener the Host's destruction
/// fires, where the release can only queue.
const ReleasingListener = struct {
    call: ?*driver.Host.Call,
    fn fire(ctx: ?*anyopaque, _: glowcap.actors.Resolution) void {
        const self: *ReleasingListener = @ptrCast(@alignCast(ctx.?));
        const call = self.call orelse return;
        self.call = null;
        call.deinit();
    }
};

test "core host: aggregate destruction runs a release a broken listener queued" {
    var client = support.init(a, @splat(0x5b), driver.Host.Options.init(.unchecked, h.frame_cap));
    var server = support.init(a, @splat(0x5c), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7919", &dials);
    try pair.a.served.port.peer.importObject(7);
    const remote = try client.liftCapability(pair.a, .{ .far = glowcap.ocapn.model.FarRef.object(7) });
    var listener = ReleasingListener{ .call = try client.callCapability(a, pair.a, remote, "echo", &.{}, 64) };
    const vow = try client.send(pair.a, .{ .far = glowcap.ocapn.model.FarRef.object(7) }, .{ .verb = "echo", .args = &.{} });
    try client.vowOn(vow, .{ .ctx = &listener, .func = ReleasingListener.fire });
    // The testing allocator reports the call's state as leaked when the
    // queued release never runs.
    client.deinit();
    try std.testing.expectEqual(@as(?*driver.Host.Call, null), listener.call);
}

test "core host: retired actor remote release waits for the outer Vat boundary" {
    for ([_]bool{ true, false }) |eventual| {
        var client = support.init(a, @splat(0x67), driver.Host.Options.init(.unchecked, h.frame_cap));
        defer client.deinit();
        var server = support.init(a, @splat(0x68), driver.Host.Options.init(.unchecked, h.frame_cap));
        defer server.deinit();
        var dials: std.ArrayList(h.ParkedDial) = .empty;
        defer dials.deinit(a);
        const pair = try h.openPair(a, &client, &server, "127.0.0.1:7917", &dials);
        const published = try server.sessionPublish(pair.b, "retired-target", h.Widget, .{});
        defer server.releaseCapabilityTerminal(published);
        const fetched = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7917", "retired-target"));
        defer fetched.deinit();
        try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
        const remote = try fetched.take();
        var released = false;
        var refused_reentry = false;
        const retaining = try client.vat.spawn(RetainingActor, .{ .host = &client, .capability = remote, .released = &released, .refused_reentry = &refused_reentry, .spawn_on_retirement = true });
        const next = try client.vat.spawn(h.Widget, .{});
        defer client.vat.releaseActor(next.local);
        var hits: usize = 0;
        const sibling = try client.vat.spawn(h.FairCounter, .{ .hits = &hits });
        defer client.vat.releaseActor(sibling.local);
        client.vat.releaseActor(retaining.local);
        if (eventual) {
            _ = try client.vat.sendFromIngress(.local, next, .{ .verb = "poke" });
            _ = try client.vat.sendFromIngress(.local, sibling, .{ .verb = "hit" });
            _ = try client.vat.driveIngressBudgeted(.local, 1);
        } else {
            _ = try client.vat.sendFromIngress(.local, sibling, .{ .verb = "hit" });
            _ = try client.vat.near(next, .{ .verb = "poke" });
        }
        try std.testing.expect(released);
        try std.testing.expect(refused_reentry);
        try std.testing.expect(client.capabilities.retainCount(remote) == null);
        try std.testing.expectEqual(@as(usize, 0), hits);
        try std.testing.expect(pair.a.sessionOpen());
        // The destructor stages GC. Its encoding/dispatch tail belongs to
        // the next top-level Host turn after the Zig Vat frame has closed.
        try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
        _ = try client.vat.driveIngressBudgeted(.local, 1);
        try std.testing.expectEqual(@as(usize, 1), hits);
        try std.testing.expect(pair.a.sessionOpen() and pair.b.sessionOpen());
    }
}

// The Host reports a session that closed under an operation as that kind of
// failure and names no cause it did not establish. The operation that owns a
// live carrier over the closed one names it: a loam restoration does, in
// `test/loam/access/reference_test.zig`.
test "core host: an owned call and an enliven over a session that closes report the same close" {
    var client = support.init(a, @splat(0x53), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x54), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7912", &dials);
    var calls: usize = 0;
    const actor = try server.sessionPublish(pair.b, "echo", driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer server.releaseCapability(actor, 1) catch unreachable;
    const fetched = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7912", "echo"));
    defer fetched.deinit();
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
    const target = fetched.result().ready.capability;
    const owned = try client.callCapability(a, pair.a, target, "echo", &.{.{ .string = "unanswered" }}, 4096);
    defer owned.deinit();
    const enlivened = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7912", "unanswered"));
    defer enlivened.deinit();
    try std.testing.expect(owned.result() == .pending and enlivened.result() == .pending);
    try client.releaseSession(pair.a);
    const call_failure = owned.result().failed;
    const enliven_failure = enlivened.result().failed;
    try std.testing.expectEqual(driver.VowFailure.closed, call_failure.kind);
    try std.testing.expectEqual(driver.VowFailure.closed, enliven_failure.kind);
    try std.testing.expectEqual(glowcap.foundation.break_cause.BreakCause{}, call_failure.cause);
    try std.testing.expectEqual(glowcap.foundation.break_cause.BreakCause{ .context = .{ .fetch = true } }, enliven_failure.cause);
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "core host: owned call retains nested remote capabilities beside public completion" {
    var client = support.init(a, @splat(0x51), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x52), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7911", &dials);
    var calls: usize = 0;
    const actor = try server.sessionPublish(pair.b, "echo", driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer server.releaseCapability(actor, 1) catch unreachable;
    const callback = try client.sessionPublish(pair.a, "callback", driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer client.releaseCapability(callback, 1) catch unreachable;
    const fetched = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7911", "echo"));
    defer fetched.deinit();
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
    const target = fetched.result().ready.capability;
    const server_live = server.capabilities.liveCount();
    const values = [_]driver.Value{.{ .list = &.{ .{ .string = "owned bytes" }, .{ .capability = target }, .{ .capability = target }, .{ .capability = callback }, .{ .capability = callback } } }};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const public = try client.queueSendValues(pair.a, target, "echo", &values, arena.allocator());
    const owned = try client.callCapability(a, pair.a, target, "echo", &values, 4096);
    defer owned.deinit();
    try std.testing.expect(owned.result() == .pending);
    try client.flushSession(pair.a);
    try h.shuttleUntilQuiet(&.{pair});
    try std.testing.expect(owned.result() == .ready);
    try std.testing.expectEqual(server_live, server.capabilities.liveCount());
    const result = owned.result().ready.list;
    try std.testing.expectEqualStrings("owned bytes", result[0].string);
    try std.testing.expect(result[1].capability.eql(target));
    try std.testing.expect(result[2].capability.eql(target));
    try std.testing.expect(result[3].capability.eql(callback));
    try std.testing.expect(result[4].capability.eql(callback));
    var found = false;
    while (try client.nextAction()) |action| {
        if (action == .settled and action.settled.vow_id == public) found = true;
    }
    try std.testing.expect(found);
    try client.vowRelease(public);
    try std.testing.expectEqual(@as(usize, 2), calls);
}

test "core host: owned call local routing, bounded projection, break and closed session" {
    for (0..4) |mode| {
        var client = support.init(a, @splat(0x53), driver.Host.Options.init(.unchecked, h.frame_cap));
        defer client.deinit();
        var server = support.init(a, @splat(0x54), driver.Host.Options.init(.unchecked, h.frame_cap));
        defer server.deinit();
        var dials: std.ArrayList(h.ParkedDial) = .empty;
        defer dials.deinit(a);
        const pair = try h.openPair(a, &client, &server, "127.0.0.1:7912", &dials);
        var calls: usize = 0;
        const target = try client.spawn(pair.a, driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
        defer client.releaseCapabilityTerminal(target);
        const owned = try client.callCapability(a, pair.a, target, if (mode == 2) "break" else "echo", &.{.{ .string = "more than one byte" }}, if (mode == 1) 1 else 4096);
        defer owned.deinit();
        if (mode == 3) try client.releaseSession(pair.a) else try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
        if (mode == 0) try std.testing.expectEqualStrings("more than one byte", owned.result().ready.string) else {
            try std.testing.expect(owned.result() == .failed);
            try std.testing.expectEqualStrings(if (mode == 1) "ReplyCapacity" else if (mode == 2) "Refused" else "connection released", owned.result().failed.message);
        }
        try std.testing.expectEqual(@as(usize, 0), client.pendingVowCount());
    }
}

test "core host: owned call cancellation requires no allocation and no callback survives" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    var client = support.init(failing.allocator(), @splat(0x55), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x56), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7913", &dials);
    var calls: usize = 0;
    const target = try client.spawn(pair.a, driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer client.releaseCapabilityTerminal(target);
    const owned = try client.callCapability(failing.allocator(), pair.a, target, "echo", &.{.{ .integer = 7 }}, 64);
    failing.fail_index = failing.alloc_index;
    const before = failing.alloc_index;
    owned.deinit();
    try std.testing.expectEqual(before, failing.alloc_index);
    try std.testing.expect(!failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
    try std.testing.expectEqual(@as(usize, 0), client.pendingVowCount());
}

test "core host: owned call admission unwinds every refused allocation" {
    try std.testing.checkAllAllocationFailures(a, refusedAdmission, .{});
}

fn refusedAdmission(allocator: std.mem.Allocator) !void {
    // Enumerate this operation's object, reply and lowering storage. The
    // established Host/session allocator is covered by delivery admission tests.
    var client = support.init(a, @splat(0x59), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x5a), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7915", &dials);
    var calls: usize = 0;
    const target = try client.spawn(pair.a, driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer client.releaseCapabilityTerminal(target);
    const owned = try client.callCapability(allocator, pair.a, target, "echo", &.{.{ .string = "held reply" }}, 64);
    owned.deinit();
    try std.testing.expectEqual(@as(usize, 0), client.pendingVowCount());
    // Admission queues work; neither success nor refusal drives a target effect.
    try std.testing.expectEqual(@as(usize, 0), calls);
}

const Deferring = struct {
    host: *driver.Host,
    session: *driver.HostSession,
    resolver: *u64,
    pub fn handle(self: *Deferring, turn: *glowcap.actors.Turn, _: glowcap.actors.Delivery) !glowcap.ocapn.model.Argument {
        self.resolver.* = try self.host.deferTurn(self.session, turn);
        return .{ .void = {} };
    }
};

const Receiving = struct {
    calls: *usize,
    poke: *u64,
    pub fn handle(self: *Receiving, turn: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        const arg_values = try args.values();
        defer turn.releaseValues(arg_values);
        self.calls.* += 1;
        self.poke.* = try turn.host.queueSendValues(turn.session.?, arg_values[0].capability, "poke", &.{}, turn.turn.arena);
        return .{ .boolean = true };
    }
};

const ForwardingListener = struct {
    host: *driver.Host,
    session: *driver.HostSession,
    target: driver.Capability,
    arena: std.mem.Allocator,
    child: u64 = 0,
    failure: ?anyerror = null,

    fn complete(context: ?*anyopaque, resolution: glowcap.actors.Resolution) void {
        const self: *ForwardingListener = @ptrCast(@alignCast(context.?));
        self.forward(resolution) catch |err| {
            self.failure = err;
        };
    }
    fn forward(self: *ForwardingListener, resolution: glowcap.actors.Resolution) !void {
        if (resolution != .fulfilled) return error.UnexpectedBreak;
        const cap = try self.host.liftCapability(self.session, resolution.fulfilled.reference);
        defer self.host.releaseCapabilityTerminal(cap);
        self.child = try self.host.queueSendValues(self.session, self.target, "echo", &.{.{ .capability = cap }}, self.arena);
    }
};

test "core host: deferred local listener can publish its returned occurrence" {
    var client = support.init(a, @splat(0x5b), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x5c), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7916", &dials);
    var calls: usize = 0;
    var poke: u64 = 0;
    const remote = try server.sessionPublish(pair.b, "echo", driver.Hosting(Receiving), .{ .inner = .{ .calls = &calls, .poke = &poke } });
    defer server.releaseCapabilityTerminal(remote);
    const fetched = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7916", "echo"));
    defer fetched.deinit();
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
    var resolver: u64 = 0;
    const worker = try client.spawn(pair.a, Deferring, .{ .host = &client, .session = pair.a, .resolver = &resolver });
    defer client.releaseCapabilityTerminal(worker);
    const answer = try client.sendCapability(pair.a, worker, .{ .verb = "work", .args = &.{} });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var listener: ForwardingListener = .{ .host = &client, .session = pair.a, .target = fetched.result().ready.capability, .arena = arena.allocator() };
    try client.vowOn(answer, .{ .ctx = &listener, .func = ForwardingListener.complete });
    const actor = try client.vat.spawn(h.Widget, .{});
    const cap = try client.liftLocalActor(actor);
    defer client.releaseCapabilityTerminal(cap);
    const exports = pair.a.served.port.exports.count();
    try client.resolverFulfillValue(resolver, .{ .capability = cap }, arena.allocator());
    try std.testing.expect(listener.failure == null);
    try std.testing.expect(listener.child != 0);
    try std.testing.expectEqual(exports + 1, pair.a.served.port.exports.count());
    for (0..64) |_| {
        try client.flushSession(pair.a);
        try server.flushSession(pair.b);
        if (!try h.shuttleAll(&.{pair})) break;
    } else return error.PumpDidNotQuiesce;
    var found = false;
    while (try client.nextAction()) |action| if (action == .settled and action.settled.vow_id == listener.child) {
        found = true;
        try std.testing.expect(action.settled.value.boolean);
    };
    try std.testing.expect(found);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try client.vowRelease(listener.child);
    found = false;
    while (try server.nextAction()) |action| if (action == .settled and action.settled.vow_id == poke) {
        found = true;
        try std.testing.expectEqualStrings("poked over fed bytes", action.settled.value.string);
    };
    try std.testing.expect(found);
    try server.vowRelease(poke);
    for (0..64) |_| {
        try client.flushSession(pair.a);
        try server.flushSession(pair.b);
        if (!try h.shuttleAll(&.{pair})) break;
    } else return error.PumpDidNotQuiesce;
    // The partner released every occurrence it held, so the position the
    // value projected is unbound and its row is gone. The Host capability
    // still roots the actor, and a later mention projects a fresh position.
    try std.testing.expect(pair.a.served.port.reverse_exports.get(actor.local) == null);
    try std.testing.expectEqual(exports, pair.a.served.port.exports.count());
    try std.testing.expect(client.vat.hasActor(actor.local));
    const again = try pair.a.served.port.prepareProjection(&client.vat, actor);
    try std.testing.expect(again.created);
    pair.a.served.port.rollbackExport(&client.vat, actor, again.near.export_position.int());
}

const ReservationSnapshot = struct {
    vows: usize,
    pending_vows: usize,
    operations: u24,
    releases: usize,
    answers: usize,
    exports: usize,
    queued_bytes: usize,

    fn capture(host: *driver.Host, session: *driver.HostSession) ReservationSnapshot {
        const peer = session.served.port.peer;
        return .{
            .vows = host.vows.count(),
            .pending_vows = host.pendingVowCount(),
            .operations = session.pendingOperations(),
            .releases = peer.pending_send.reservations,
            .answers = peer.session_state.outbound_answers.len(),
            .exports = peer.session_state.exports.len(),
            .queued_bytes = session.served.queuedOutboundBytes(),
        };
    }
};

// The replay key is (profile, codec, close-before-transmit, allocation offset).
// Only Host admission fails, because public Call storage has its own allocator.
// Each refusal is retried at once, before any wire is pumped. The two finite
// continuations then settle once or retire the session first. The replay fails
// if an observer-release carrier stays uncancelled, an unpublished row leaks,
// or a committed reservation stays armed for destruction. Settlement is
// byte-fed, so OS I/O faults are out of reach.
test "core host: owned call reservation replay preserves refusal retry settlement and close" {
    const model = glowcap.ocapn.model;
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        for ([_]model.CodecId{ .syrup, .capnp }) |codec| {
            for ([_]bool{ false, true }) |close_first| {
                var failures: usize = 0;
                for (0..64) |offset| {
                    if (!try replayReservation(profile, codec, close_first, offset)) break;
                    failures += 1;
                } else return error.AllocationSweepDidNotComplete;
                try std.testing.expect(failures != 0);
            }
        }
    }
}

fn replayReservation(profile: glowcap.ocapn.model.CaptpVersion, codec: glowcap.ocapn.model.CodecId, close_first: bool, offset: usize) !bool {
    var failing = std.testing.FailingAllocator.init(a, .{});
    var options = driver.Host.Options.init(.unchecked, h.frame_cap);
    options.captp_version = profile;
    options.codec = codec;
    options.features = glowcap.ocapn.model.FeatureSet.full().forCaptpVersion(profile);
    var client = support.init(failing.allocator(), @splat(0x6b), options);
    defer client.deinit();
    var server = support.init(a, @splat(0x6c), options);
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7918", &dials);
    try std.testing.expectEqual(profile, pair.a.served.port.peer.session_state.captp_version);
    try std.testing.expectEqual(codec, pair.a.served.port.peer.session_state.codec);
    var calls: usize = 0;
    const actor = try server.sessionPublish(pair.b, "replay", driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer server.releaseCapabilityTerminal(actor);
    const fetched = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7918", "replay"));
    defer fetched.deinit();
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
    const target = try fetched.take();
    defer client.releaseCapabilityTerminal(target);
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
    const before = ReservationSnapshot.capture(&client, pair.a);
    try std.testing.expectEqual(@as(usize, 0), calls);
    failing.fail_index = failing.alloc_index + offset;
    const result = client.callCapability(a, pair.a, target, "echo", &.{.{ .string = "one committed call" }}, 128);
    const induced = failing.has_induced_failure;
    failing.fail_index = std.math.maxInt(usize);
    const owned = if (result) |call| call else |err| blk: {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expect(induced);
        try std.testing.expectEqualDeep(before, ReservationSnapshot.capture(&client, pair.a));
        try std.testing.expectEqual(@as(usize, 0), calls);
        break :blk try client.callCapability(a, pair.a, target, "echo", &.{.{ .string = "one committed call" }}, 128);
    };
    defer owned.deinit();
    try std.testing.expect(owned.result() == .pending);
    try std.testing.expectEqual(before.pending_vows + 1, client.pendingVowCount());
    try std.testing.expectEqual(before.operations + 1, pair.a.pendingOperations());
    if (close_first) {
        try client.releaseSession(pair.a);
        try std.testing.expect(owned.result() == .failed);
        try std.testing.expectEqualStrings("connection released", owned.result().failed.message);
        try std.testing.expectEqual(@as(usize, 0), calls);
        try std.testing.expectEqual(@as(usize, 0), client.pendingVowCount());
        try std.testing.expectEqual(@as(usize, 0), client.vows.count());
        // No session pointer is used after release. The server never received
        // the queued call, and its own retirement must not invoke that actor.
        try server.releaseSession(pair.b);
        try std.testing.expectEqual(@as(usize, 0), calls);
        try std.testing.expectEqual(@as(usize, 0), server.pendingVowCount());
    } else {
        try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
        try std.testing.expect(owned.result() == .ready);
        try std.testing.expectEqualStrings("one committed call", owned.result().ready.string);
        try std.testing.expectEqual(@as(usize, 1), calls);
        try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
        try std.testing.expectEqual(@as(usize, 1), calls);
        try std.testing.expectEqualDeep(before, ReservationSnapshot.capture(&client, pair.a));
    }
    return induced;
}

test "core host: selector refusal releases nested observations on local and wire calls" {
    var client = support.init(a, @splat(0x75), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x76), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7938", &dials);
    var calls: usize = 0;
    const local = try server.sessionPublish(pair.b, "echo", driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer server.releaseCapabilityTerminal(local);
    const fetched = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7938", "echo"));
    defer fetched.deinit();
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
    const remote = fetched.result().ready.capability;
    const retained = server.capabilities.retainCount(local) orelse return error.MissingCapability;
    for ([_]?[]const u8{ null, "break" }) |selector| {
        for ([_]enum { local, near, wire }{ .local, .near, .wire }) |path| {
            const target = if (path == .wire) remote else local;
            const values = [_]driver.Value{.{ .list = &.{ .{ .capability = target }, .{ .@"struct" = &.{.{ .key = "again", .value = .{ .capability = target } }} } } }};
            const call = switch (path) {
                .local => try server.callLocalCapability(a, target, selector, &values, 4096),
                .near => try server.callCapability(a, pair.b, target, selector, &values, 4096),
                .wire => try client.callCapability(a, pair.a, target, selector, &values, 4096),
            };
            {
                defer call.deinit();
                try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);
                try std.testing.expect(call.result() == .failed);
                try std.testing.expectEqualStrings(if (selector == null) "NoSuchMethod" else "Refused", call.result().failed.message);
            }
            try std.testing.expectEqual(@as(?u64, retained), server.capabilities.retainCount(local));
        }
    }
    try std.testing.expectEqual(@as(usize, 3), calls);
}

/// Releases an owned call and an enlivenment from inside a settle callback, as
/// an embedder done with both would.
const DroppingListener = struct {
    host: *driver.Host,
    call: *driver.Host.Call,
    enliven: *driver.Host.Enliven,
    ran: bool = false,
    queued: bool = false,

    fn fire(context: ?*anyopaque, _: glowcap.actors.Resolution) void {
        const self: *DroppingListener = @ptrCast(@alignCast(context.?));
        self.ran = true;
        self.call.deinit();
        self.enliven.deinit();
        self.queued = self.host.deferred_releases != null;
    }
};

test "core host: an operation released inside a callback retires at that callback's verb tail" {
    var client = support.init(a, @splat(0x5d), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x5e), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7917", &dials);
    var calls: usize = 0;
    const remote = try server.sessionPublish(pair.b, "echo", driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer server.releaseCapabilityTerminal(remote);
    const target = try client.spawn(pair.a, driver.Hosting(Echo), .{ .inner = .{ .calls = &calls } });
    defer client.releaseCapabilityTerminal(target);

    var resolver: u64 = 0;
    const worker = try client.spawn(pair.a, Deferring, .{ .host = &client, .session = pair.a, .resolver = &resolver });
    defer client.releaseCapabilityTerminal(worker);
    const answer = try client.sendCapability(pair.a, worker, .{ .verb = "work", .args = &.{} });

    const owned = try client.callCapability(a, pair.a, target, "echo", &.{.{ .integer = 7 }}, 64);
    const enliven = try client.enlivenCapability(a, h.tcpSturdyref("127.0.0.1:7917", "echo"));
    var listener: DroppingListener = .{ .host = &client, .call = owned, .enliven = enliven };
    try client.vowOn(answer, .{ .ctx = &listener, .func = DroppingListener.fire });
    // The fulfil settles `answer` and fires the listener inside its own verb.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try client.resolverFulfillValue(resolver, .{ .boolean = true }, arena.allocator());
    try h.pumpToQuiescence(a, &.{ &client, &server }, &.{pair}, &dials);

    try std.testing.expect(listener.ran);
    // Inside the callback both releases waited for the verb tail, and that
    // tail ran them before the pump returned, not Host teardown.
    try std.testing.expect(listener.queued);
    try std.testing.expect(client.deferred_releases == null);
    try std.testing.expectEqual(@as(usize, 0), client.pendingVowCount());
}

test "an over-deep reply is a permanent refusal and heap pressure is retryable" {
    // The Loam drive loop rejects the vow on a permanent refusal and retries
    // the rest, so a reply a local author nested too deep must not loop.
    try std.testing.expect(driver.Host.Call.replyRefusalIsPermanent(error.ValueTooDeep));
    try std.testing.expect(!driver.Host.Call.replyRefusalIsPermanent(error.OutOfMemory));
}

/// Hands its answer to a vow of the Vat's own.
const VatDeferring = struct {
    resolver: *u64,
    pub fn handle(self: *VatDeferring, turn: *glowcap.actors.Turn, _: glowcap.actors.Delivery) !glowcap.ocapn.model.Argument {
        const pair = try turn.vat.spawnVow();
        self.resolver.* = pair.resolver;
        try turn.forwardVow(pair.vow);
        return .{ .void = {} };
    }
};

test "core host: a local send answered through a vow of the Vat's own publishes that vow's value" {
    var client = support.init(a, @splat(0x5d), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer client.deinit();
    var server = support.init(a, @splat(0x5e), driver.Host.Options.init(.unchecked, h.frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer dials.deinit(a);
    const pair = try h.openPair(a, &client, &server, "127.0.0.1:7917", &dials);
    var resolver: u64 = 0;
    const actor = try client.vat.spawn(VatDeferring, .{ .resolver = &resolver });
    const cap = try client.liftLocalActor(actor);
    defer client.releaseCapabilityTerminal(cap);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const vow = try client.queueSendValues(pair.a, cap, "work", &.{}, arena.allocator());
    try client.flushSession(pair.a);
    try std.testing.expect(resolver != 0);
    try client.vat.fulfillVow(resolver, .{ .integer = 1 });
    try client.flushSession(pair.a);
    var published = false;
    while (try client.nextAction()) |action| if (action == .settled and action.settled.vow_id == vow) {
        published = true;
        try std.testing.expectEqual(@as(i64, 1), action.settled.value.integer);
    };
    try std.testing.expect(published);
}
