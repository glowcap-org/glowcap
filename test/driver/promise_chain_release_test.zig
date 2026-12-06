//! Releasing a chain of promises grown from its head. A partner can make each
//! of its lifted answers settle to the next, up to `max_lifted_answers` rows,
//! and the last settle to an object. Releasing the head retires every row and
//! gives the object back each retain the chain took, one row at a time.
const std = @import("std");
const glowcap = @import("glowcap");
const model = glowcap.ocapn.model;
const driver = glowcap.driver;
const fixture = @import("promise_argument/fixture.zig");
const Fixture = fixture.Fixture;

const chain_length = 1024;
const batch = 256;
const first_answer = 1000;

/// Defers every answer and keeps each resolver in arrival order.
const Collector = struct {
    pub var resolvers: [chain_length]u64 = undefined;
    pub var len: usize = 0;

    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        resolvers[len] = try ht.deferAnswer();
        len += 1;
        return .{ .void = {} };
    }
};

/// Keeps each promise its call carries, in arrival order.
const Holder = struct {
    pub var caps: [chain_length]driver.Capability = undefined;
    pub var len: usize = 0;

    pub fn handle(_: *@This(), _: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        caps[len] = try args.capability(0);
        len += 1;
        return .{ .void = {} };
    }
};

test "releasing the head of a chain grown to max_lifted_answers retires every row" {
    Collector.len = 0;
    Holder.len = 0;
    var f: Fixture = undefined;
    try f.init(.{ .thread_policy = .unchecked, .verify_partner = false, .limits = .{ .max_lifted_answers = chain_length } });
    defer f.deinit();
    try std.testing.expectEqual(chain_length, f.acceptor.opts.limits.max_lifted_answers);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try f.pair.b.served.publish(&f.acceptor.vat, "collector", driver.core.Hosting(Collector), .{ .inner = .{} });
    _ = try f.pair.b.served.publish(&f.acceptor.vat, "holder", driver.core.Hosting(Holder), .{ .inner = .{} });
    const collector = try fixture.importOf(&f.dialer, f.pair.a, "collector", f.pair);
    const holder = try fixture.importOf(&f.dialer, f.pair.a, "holder", f.pair);
    const target = try f.acceptor.spawn(f.pair.b, driver.core.Hosting(fixture.Target), .{ .inner = .{} });
    const start = f.acceptor.capabilities.retainCount(target).?;

    // The client asks every question, then passes each answer to the holder,
    // so the acceptor holds one lifted answer per question.
    var next: usize = 0;
    while (next < chain_length) : (next += batch) {
        for (next..next + batch) |index| try f.client().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(collector) },
            .args = &.{.{ .symbol = "greet" }},
            .answer = .from(first_answer + index),
        } });
        try f.pump();
        for (next..next + batch) |index| try f.client().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(holder) },
            .args = &.{ .{ .symbol = "hold" }, .{ .reference = .{ .promise = .{ .answer_position = .from(first_answer + index) } } } },
        } });
        try f.pump();
    }
    try std.testing.expectEqual(chain_length, Holder.len);
    try std.testing.expectEqual(@as(u32, chain_length), f.liftedAnswers());

    // Each answer settles to the next one's promise in order, so each settle
    // lengthens the chain behind the row before it, and the last settles to
    // the target.
    for (0..chain_length) |index| {
        const settlement: driver.Value = if (index + 1 < chain_length)
            .{ .capability = Holder.caps[index + 1] }
        else
            .{ .capability = target };
        try f.acceptor.resolverFulfillValue(Collector.resolvers[index], settlement, arena.allocator());
        if (index % batch == batch - 1) try f.pump();
    }
    try f.pump();
    try std.testing.expectEqual(@as(u32, 0), f.liftedAnswers());
    try std.testing.expectEqual(start + 1, f.acceptor.capabilities.retainCount(target).?);

    // Every row but the head lives on the retain the row before it holds.
    for (Holder.caps[1..]) |cap| try f.acceptor.releaseCapability(cap, 1);
    try std.testing.expectEqual(@as(usize, chain_length), f.acceptor.capability_promises.count());
    try f.acceptor.releaseCapability(Holder.caps[0], 1);
    try std.testing.expectEqual(@as(usize, 0), f.acceptor.capability_promises.count());
    try std.testing.expectEqual(start, f.acceptor.capabilities.retainCount(target).?);
    try f.pump();
    try f.expectServing();

    try f.acceptor.releaseCapability(target, 1);
}
