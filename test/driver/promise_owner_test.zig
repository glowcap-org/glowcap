//! An answer the Host projected is one capability with the promise that owes
//! it. The projection coming back lifts as that promise, and a lifted answer
//! whose chain reaches it settles to that promise, whether the owner is
//! pending, settling and still owing it, or broken and still owing it. A
//! projection moves with its promise's chain, leaves with the promise's
//! abandonment only at the settlement, and a rolled back one leaves no trace.
const BreakCause = @import("glowcap").foundation.break_cause.BreakCause;
const std = @import("std");
const driver = @import("glowcap").driver;
const test_host = @import("../support/core_host.zig");
const host_pair = @import("../support/host_pair.zig");
const model = @import("glowcap").ocapn.model;
const engine = @import("glowcap").ocapn.engine;
const Host = driver.core.Host;
const capture = @import("../support/capture.zig");
const fixture = @import("promise_argument/fixture.zig");
const Reader = fixture.Reader;
const Greeter = fixture.Greeter;
const Fixture = fixture.Fixture;

/// A second client of the same acceptor, so a promise can owe a projection
/// to a session other than the one it was lifted from.
const Other = struct {
    dialer: Host,
    pair: host_pair.Pair,
    reader: u64,
    greeter: u64,

    fn init(self: *Other, o: *Owner) !void {
        self.dialer = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x44)), .{ .thread_policy = .unchecked, .verify_partner = false });
        errdefer self.dialer.deinit();
        self.pair = try host_pair.openPair(&self.dialer, &o.f.acceptor, "127.0.0.1:9002");
        _ = try self.pair.b.served.publish(&o.f.acceptor.vat, "reader", driver.core.Hosting(Reader), .{ .inner = .{} });
        _ = try self.pair.b.served.publish(&o.f.acceptor.vat, "greeter", driver.core.Hosting(Greeter), .{ .inner = .{} });
        self.reader = try fixture.importOf(&self.dialer, self.pair.a, "reader", self.pair);
        self.greeter = try fixture.importOf(&self.dialer, self.pair.a, "greeter", self.pair);
    }

    fn deinit(self: *Other) void {
        self.dialer.deinit();
    }

    fn peer(self: *Other) *@import("glowcap").ocapn.engine.Peer {
        return self.pair.a.served.port.peer;
    }

    /// Both clients' frames move until neither has any.
    fn pump(self: *Other, o: *Owner) !void {
        try o.f.client().stepToIdle();
        try self.peer().stepToIdle();
        try host_pair.pumpToQuiescence(&.{ o.f.pair, self.pair });
    }

    /// Ask the greeter a question this client holds open at `answer`.
    fn ask(self: *Other, o: *Owner, answer: u64) !void {
        try self.peer().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.greeter) },
            .args = &.{.{ .symbol = "greet" }},
            .answer = .from(answer),
        } });
        try self.pump(o);
    }

    /// Pass the acceptor's projection at `position` back to the reader.
    fn passBack(self: *Other, o: *Owner, position: u64) !void {
        try self.peer().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.reader) },
            .args = &.{ .{ .symbol = "read" }, .{ .reference = .{ .far = model.FarRef.promise(position) } } },
        } });
        try self.pump(o);
    }
};

/// The pair with a lifted answer at 8 the reader keeps as the owner, and a
/// carrier answer at 9 resolved to it, so the owner owes the client one
/// projection.
const Owner = struct {
    f: Fixture,
    arena: std.heap.ArenaAllocator,
    owner_answer: u64,
    cap: driver.Capability,
    id: u64,
    listened: capture.CapturedRef = .{},
    /// The test still holds the application's retain on `cap`.
    held: bool = true,

    fn init(self: *Owner) !void {
        try self.f.init(.{ .thread_policy = .unchecked, .verify_partner = false });
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        try self.f.ask(8);
        self.owner_answer = Greeter.resolver;
        Reader.keep = true;
        try self.f.passPromise(8);
        self.cap = Reader.kept orelse return error.NoPromise;
        self.id = try self.f.promiseOf(self.cap);
        self.listened = .{};
        self.held = true;
        try self.f.acceptor.vowOn(Reader.listen_vow, .{ .ctx = &self.listened, .func = capture.CapturedRef.record });
    }

    fn deinit(self: *Owner) void {
        if (self.held) self.f.acceptor.releaseCapabilityTerminal(self.cap);
        self.arena.deinit();
        self.f.deinit();
    }

    /// Resolve the carrier at 9 to the owner, so the owner owes the client a
    /// projection, and return its position.
    fn project(self: *Owner) !u64 {
        try self.f.ask(9);
        try self.f.acceptor.resolverFulfillValue(Greeter.resolver, .{ .capability = self.cap }, self.arena.allocator());
        try self.f.pump();
        return self.f.projectionOf(self.id);
    }

    fn breakOwner(self: *Owner) !void {
        try self.f.acceptor.resolverBreak(self.owner_answer, .{ .detail = "no greeting", .cause = BreakCause{} });
        try self.f.pump();
        try std.testing.expect(self.listened.broken);
    }

    /// The reader lifts the projection at `position` back, keeps it, and
    /// returns the promise it lifted as.
    fn passBack(self: *Owner, position: u64) !u64 {
        try self.f.passBack(position);
        const back = Reader.kept orelse return error.NoPromise;
        defer self.f.acceptor.releaseCapabilityTerminal(back);
        return try self.f.promiseOf(back);
    }

    /// Nothing is parked and the owner owes no projection.
    fn expectNothingOwed(self: *Owner) !void {
        try std.testing.expectEqual(@as(usize, 0), self.f.acceptor.parked_node_actions.count());
        const row = self.f.acceptor.capability_promises.get(@fromBackingInt(self.id)) orelse return error.NoPromise;
        try std.testing.expectEqual(@as(usize, 0), row.projections.items.len);
    }

    /// A lifted answer at 7 the reader keeps, whose chain the test moves.
    fn chained(self: *Owner) !struct { cap: driver.Capability, id: u64, resolver: u64 } {
        try self.f.ask(7);
        const resolver = Greeter.resolver;
        try self.f.passPromise(7);
        const cap = Reader.kept orelse return error.NoPromise;
        return .{ .cap = cap, .id = try self.f.promiseOf(cap), .resolver = resolver };
    }
};

test "a projection coming back while its owner is pending lifts as the owner" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const position = try o.project();
    const lifted = o.f.liftedAnswers();

    try std.testing.expectEqual(o.id, try o.passBack(position));
    try std.testing.expectEqual(lifted, o.f.liftedAnswers());

    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try o.f.pump();
    try o.f.expectServing();
}

test "a projection coming back while its owner is settling and still owes it lifts as the owner" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const position = try o.project();

    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());
    try std.testing.expect(o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)).?.state == .settling_data);
    o.f.openLine();

    // The feed dispatches the client's message before it pumps, so the lift
    // meets the owner while its settle is parked.
    try std.testing.expectEqual(o.id, try o.passBack(position));

    try o.f.releaseLine();
    try std.testing.expect(o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)).?.state == .fulfilled_data);
    try o.expectNothingOwed();
    try o.f.expectServing();
}

test "a finishing session sends the settlement parked on it before it closes" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    _ = try o.project();

    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "owed greeting" });
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());
    o.f.openLine();

    // The close has nothing else to wait for, so the pump that returns the
    // parked settle to the queue is the one that could end the session.
    try o.f.acceptor.beginSessionClose(o.f.pair.b, .{ .finish = .unbounded }, 0);
    while (try o.f.acceptor.nextAction()) |_| {}
    var sent = false;
    while (try o.f.pair.b.takeOutbound()) |taken| {
        var frame = taken;
        defer frame.deinit();
        if (std.mem.find(u8, frame.bytes(), "owed greeting") != null) sent = true;
        while (try o.f.acceptor.nextAction()) |_| {}
    }
    try std.testing.expect(sent);
}

test "a projection coming back while its owner is broken and still owes it lifts as the owner" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    try o.breakOwner();

    // The carrier's settlement is admitted and the owner's break toward its
    // new projection parks, and stays parked while the client reads.
    try o.f.ask(9);
    const carrier = Greeter.resolver;
    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfillValue(carrier, .{ .capability = o.cap }, o.arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());
    const position = try o.f.projectionOf(o.id);
    try o.f.deliverToClient();

    try std.testing.expectEqual(o.id, try o.passBack(position));

    try o.f.releaseLine();
    try o.expectNothingOwed();
    try o.f.expectServing();
}

test "an answer that resolves to a pending promise's projection settles to that promise" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(first.cap);
    const lifted = o.f.liftedAnswers();

    try o.f.acceptor.resolverFulfillValue(first.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try o.f.pump();
    try std.testing.expectEqual(o.id, try o.f.settledTo(first.id));
    try std.testing.expectEqual(lifted - 1, o.f.liftedAnswers());

    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try o.f.pump();
    try o.f.expectServing();
}

test "an answer that resolves to a settling promise still owing its projection settles to that promise" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(first.cap);
    var first_listened: capture.CapturedString = .{};
    try o.f.acceptor.vowOn(Reader.listen_vow, .{ .ctx = &first_listened, .func = capture.CapturedString.record });
    _ = try o.project();

    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());
    const lifted = o.f.liftedAnswers();

    // The first answer resolves to the projection the owner already owes, and
    // the first promise settles to the owner while that projection waits for
    // room. The listener on the first promise has room and hears the owner.
    try o.f.acceptor.resolverFulfillValue(first.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try std.testing.expectEqual(o.id, try o.f.settledTo(first.id));
    try std.testing.expectEqual(lifted - 1, o.f.liftedAnswers());
    try std.testing.expectEqualStrings("hello", first_listened.text());
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());

    try o.f.releaseLine();
    try o.expectNothingOwed();
    try o.f.expectServing();
}

test "an answer that resolves to a settling promise whose data holds it breaks instead of closing a loop" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    var first_listened: capture.CapturedRef = .{};
    try o.f.acceptor.vowOn(Reader.listen_vow, .{ .ctx = &first_listened, .func = capture.CapturedRef.record });
    _ = try o.project();

    // The owner settles to data that holds the first promise while that one is
    // pending, so its own search passes, and it parks still owing its projection.
    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfillValue(o.owner_answer, .{ .list = &.{.{ .capability = first.cap }} }, o.arena.allocator());
    try std.testing.expectEqual(1, o.f.acceptor.parked_node_actions.count());
    try std.testing.expect(o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)).?.state == .settling_data);

    try o.f.acceptor.resolverFulfillValue(first.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try o.f.releaseLine();
    try std.testing.expect(first_listened.broken);
    try std.testing.expectEqualStrings(engine.resolution_chain.cycle_message, first_listened.brokenReason());

    // No row holds itself, so the application's releases retire both.
    o.f.acceptor.releaseCapabilityTerminal(first.cap);
    o.f.acceptor.releaseCapabilityTerminal(o.cap);
    o.held = false;
    try o.f.pump();
    try std.testing.expectEqual(0, o.f.acceptor.capability_promises.count());
    try std.testing.expectEqual(0, o.f.pair.b.served.port.peer.session_state.inbound_answers.host_data_bytes);
    try o.f.expectServing();
}

test "an answer that resolves to a broken promise still owing its projection breaks with that promise's reason" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(first.cap);
    var first_listened: capture.CapturedRef = .{};
    try o.f.acceptor.vowOn(Reader.listen_vow, .{ .ctx = &first_listened, .func = capture.CapturedRef.record });
    try o.breakOwner();
    const lifted = o.f.liftedAnswers();

    // The first answer's settlement is admitted and the owner's break toward
    // its new projection parks, so the chain reaches a projection the broken
    // owner still owes.
    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfillValue(first.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());
    try std.testing.expect(first_listened.broken);
    try std.testing.expectEqualStrings(o.listened.brokenReason(), first_listened.brokenReason());
    try std.testing.expectEqual(o.listened.cause, first_listened.cause);
    try std.testing.expectEqual(lifted - 1, o.f.liftedAnswers());

    try o.f.releaseLine();
    try o.expectNothingOwed();
    try o.f.expectServing();
}

test "a promise's owed projection moves with its answer to the promise that answer resolves to" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    var other: Other = undefined;
    try other.init(&o);
    defer other.deinit();
    const a = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(a.cap);

    // The first promise owes the other client a projection.
    try other.ask(&o, 40);
    try o.f.acceptor.resolverFulfillValue(Greeter.resolver, .{ .capability = a.cap }, o.arena.allocator());
    try other.pump(&o);
    const position = try o.f.projectionOf(a.id);

    // Its answer resolves to the owner's, and the projection moves there.
    try o.f.acceptor.resolverFulfillValue(a.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try other.pump(&o);
    try std.testing.expectEqual(o.id, try o.f.settledTo(a.id));
    const owner_row = o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)) orelse return error.NoPromise;
    var moved = false;
    for (owner_row.projections.items) |projection| {
        if (projection.peer_handle == other.pair.b.peer_handle and projection.export_position.int() == position) moved = true;
    }
    try std.testing.expect(moved);

    // The other client passing it back lifts as the owner.
    try other.passBack(&o, position);
    const back = Reader.kept orelse return error.NoPromise;
    defer o.f.acceptor.releaseCapabilityTerminal(back);
    try std.testing.expectEqual(o.id, try o.f.promiseOf(back));

    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try other.pump(&o);
    try o.expectNothingOwed();
    try o.f.expectServing();
    try std.testing.expectEqual(.active, other.pair.a.lifecyclePhase());
}

test "sparse projection reuse preserves the first export after two promises shorten to one" {
    // The moving projection joins the owner's row last. Created first in the
    // session it is the first link the session walks, created second it is
    // the last, so neither walk order can stand in for the row's.
    for ([_]bool{ true, false }) |moved_first| {
        var o: Owner = undefined;
        try o.init();
        defer o.deinit();
        const host = &o.f.acceptor;
        const a = try o.chained();
        defer host.releaseCapabilityTerminal(a.cap);

        const recipient = try host.openAcceptedAdvertised("tcp");
        const first = (try host.lowerCapability(recipient, if (moved_first) a.cap else o.cap)).near.export_position;
        const second = (try host.lowerCapability(recipient, if (moved_first) o.cap else a.cap)).near.export_position;
        const moved = if (moved_first) first else second;
        const original = if (moved_first) second else first;
        try std.testing.expect(moved != original);
        try host.resolverFulfillValue(a.resolver, .{ .capability = o.cap }, o.arena.allocator());
        try o.f.pump();
        try std.testing.expectEqual(o.id, try o.f.settledTo(a.id));
        try std.testing.expectEqual(original, (try host.lowerCapability(recipient, o.cap)).near.export_position);

        // Cross the sparse lookup threshold for a session with two links.
        for (0..192) |_| _ = try host.lowerCapability(try host.openAcceptedAdvertised("tcp"), o.cap);
        try std.testing.expectEqual(original, (try host.lowerCapability(recipient, o.cap)).near.export_position);
        try host.releaseSession(recipient);
    }
}

test "rolling back one projection leaves the moved recipient able to withdraw its own" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const host = &o.f.acceptor;
    const first = try host.openAcceptedAdvertised("tcp");
    const second = try host.openAcceptedAdvertised("tcp");
    const values = &[_]driver.Value{.{ .capability = o.cap }};
    var prepared = try host.prepareValues(first, o.arena.allocator(), values);
    const kept = (try host.lowerCapability(second, o.cap)).near.export_position;
    prepared.deinit();
    try host.releaseSession(first);
    try std.testing.expectEqual(kept, (try host.lowerCapability(second, o.cap)).near.export_position);
    try host.releaseSession(second);
    try o.expectNothingOwed();
}

test "a promise released while it owes a projection keeps the projection to its settlement" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    _ = try o.project();

    o.f.acceptor.releaseCapabilityTerminal(o.cap);
    o.held = false;
    const row = o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)) orelse return error.RowDropped;
    try std.testing.expect(row.abandoned);
    try std.testing.expectEqual(@as(usize, 1), row.projections.items.len);

    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try o.f.pump();
    try std.testing.expectEqual(@as(usize, 0), o.f.acceptor.capability_promises.count());
    try std.testing.expectEqual(@as(usize, 0), o.f.acceptor.parked_node_actions.count());
    try o.f.expectServing();
}

test "a projection rolled back after it was prepared leaves nothing owed and a later send projects again" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();

    var prepared = try o.f.acceptor.prepareValues(o.f.pair.b, scratch.allocator(), &.{.{ .capability = o.cap }});
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)).?.projections.items.len);
    prepared.deinit();
    try o.expectNothingOwed();

    _ = try o.project();
    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try o.f.pump();
    try o.expectNothingOwed();
    try o.f.expectServing();
}

test "sends queued on a promise that settles to a pending promise follow it, cancelled or broken" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(first.cap);

    // Two sends wait in the first promise's row. Its settlement moves both to
    // the owner. One is cancelled there, and the owner's break retires the
    // other, so each vow names the row that holds its send.
    const cancelled = try o.f.acceptor.sendValues(o.f.pair.b, first.cap, "greet", &.{}, o.arena.allocator());
    const broken = try o.f.acceptor.sendValues(o.f.pair.b, first.cap, "greet", &.{}, o.arena.allocator());
    try o.f.pump();
    const moved = queuedOn(&o.f.acceptor, first.id);
    const owned = queuedOn(&o.f.acceptor, o.id);
    try o.f.acceptor.resolverFulfillValue(first.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try o.f.pump();
    try std.testing.expectEqual(o.id, try o.f.settledTo(first.id));
    try std.testing.expectEqual(owned + moved, queuedOn(&o.f.acceptor, o.id));

    try o.f.acceptor.vowRelease(cancelled);
    try std.testing.expectEqual(owned + moved - 1, queuedOn(&o.f.acceptor, o.id));
    try o.breakOwner();
    try o.f.acceptor.vowRelease(broken);
    try o.f.expectServing();
}

/// The operations still queued in a promise's row.
fn queuedOn(host: *@import("glowcap").driver.core.Host, id: u64) usize {
    const row = host.capability_promises.get(@fromBackingInt(id)) orelse return 0;
    return row.operationCount();
}
