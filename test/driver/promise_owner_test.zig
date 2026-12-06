//! An answer the Host projected is one capability with the promise that owes
//! it. The projection coming back lifts as that promise, and a lifted answer
//! whose chain reaches it settles to that promise, whether the owner is
//! pending, fulfilled and still owing it, or broken and still owing it.
const BreakCause = @import("glowcap").foundation.break_cause.BreakCause;
const std = @import("std");
const capture = @import("../support/capture.zig");
const fixture = @import("promise_argument/fixture.zig");
const Reader = fixture.Reader;
const Greeter = fixture.Greeter;
const Fixture = fixture.Fixture;

/// The pair with a lifted answer at 8 the reader keeps as the owner, and a
/// carrier answer at 9 resolved to it, so the owner owes the client one
/// projection.
const Owner = struct {
    f: Fixture,
    arena: std.heap.ArenaAllocator,
    owner_answer: u64,
    cap: @import("glowcap").driver.Capability,
    id: u64,
    listened: capture.CapturedRef = .{},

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
        try self.f.acceptor.vowOn(Reader.listen_vow, .{ .ctx = &self.listened, .func = capture.CapturedRef.record });
    }

    fn deinit(self: *Owner) void {
        self.f.acceptor.releaseCapabilityTerminal(self.cap, null);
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
        defer self.f.acceptor.releaseCapabilityTerminal(back, null);
        return try self.f.promiseOf(back);
    }

    /// Nothing is parked and the owner owes no projection.
    fn expectSettled(self: *Owner) !void {
        try std.testing.expectEqual(@as(usize, 0), self.f.acceptor.parked_node_actions.count());
        const row = self.f.acceptor.capability_promises.get(@fromBackingInt(self.id)) orelse return error.NoPromise;
        try std.testing.expectEqual(@as(usize, 0), row.projections.items.len);
    }

    /// A lifted answer at 7 the reader keeps, whose chain the test moves.
    fn chained(self: *Owner) !struct { cap: @import("glowcap").driver.Capability, id: u64, resolver: u64 } {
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

test "a projection coming back while its owner is fulfilled and still owes it lifts as the owner" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const position = try o.project();

    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());
    try std.testing.expect(o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)).?.state == .settling_data);
    o.f.openLine();

    try std.testing.expectEqual(o.id, try o.passBack(position));
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());

    try o.f.releaseLine();
    try std.testing.expect(o.f.acceptor.capability_promises.get(@fromBackingInt(o.id)).?.state == .fulfilled_data);
    try o.expectSettled();
    try o.f.expectServing();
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
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());

    try o.f.releaseLine();
    try o.expectSettled();
    try o.f.expectServing();
}

test "an answer that resolves to a pending promise's projection settles to that promise" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(first.cap, null);
    const lifted = o.f.liftedAnswers();

    try o.f.acceptor.resolverFulfillValue(first.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try o.f.pump();
    try std.testing.expectEqual(o.id, try o.f.settledTo(first.id));
    try std.testing.expectEqual(lifted - 1, o.f.liftedAnswers());

    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try o.f.pump();
    try o.f.expectServing();
}

test "an answer that resolves to a fulfilled promise still owing its projection settles to that promise" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(first.cap, null);
    var first_listened: capture.CapturedString = .{};
    try o.f.acceptor.vowOn(Reader.listen_vow, .{ .ctx = &first_listened, .func = capture.CapturedString.record });
    _ = try o.project();

    try o.f.holdNextSettlement(10);
    try o.f.acceptor.resolverFulfill(o.owner_answer, .{ .string = "hello" });
    try std.testing.expectEqual(@as(usize, 1), o.f.acceptor.parked_node_actions.count());
    o.f.openLine();
    const lifted = o.f.liftedAnswers();

    // The first answer resolves to the projection the owner already owes, and
    // the first promise settles to the owner while its settle is parked.
    try o.f.acceptor.resolverFulfillValue(first.resolver, .{ .capability = o.cap }, o.arena.allocator());
    try std.testing.expectEqual(o.id, try o.f.settledTo(first.id));
    try std.testing.expectEqual(lifted - 1, o.f.liftedAnswers());
    try std.testing.expect(first_listened.len == 0);

    try o.f.releaseLine();
    try std.testing.expectEqualStrings("hello", first_listened.text());
    try o.expectSettled();
    try o.f.expectServing();
}

test "an answer that resolves to a broken promise still owing its projection breaks with that promise's reason" {
    var o: Owner = undefined;
    try o.init();
    defer o.deinit();
    const first = try o.chained();
    defer o.f.acceptor.releaseCapabilityTerminal(first.cap, null);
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
    try o.expectSettled();
    try o.f.expectServing();
}
