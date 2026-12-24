//! Promises a partner settles to each other (ADR-0068). `b` answers each of
//! `a`'s questions with the projection of another of `a`'s promises, so on `a`
//! one promise settles to the next. A settle that would close a cycle, or
//! carry a chain past `max_resolution_chain`, breaks the promise that would
//! close it, and a send to every promise of the chain returns.
//!
//! `a` lifts a projection that already resolved as what it resolved to, so an
//! answer from `b` lengthens a chain only while the promise it names is still
//! pending. The chains built from their far end are therefore made of promises
//! `a` settles itself, each passed to `b` and `c` like the ones `b` answers.
const std = @import("std");
const glowcap = @import("glowcap");
const driver = glowcap.driver;
const resolution_chain = glowcap.ocapn.engine.resolution_chain;
const pressure = @import("../support/pressure.zig");
const trio = @import("vow_capability/trio.zig");
const Trio = trio.Trio;
const ReaderB = trio.ReaderB;
const ReaderC = trio.ReaderC;
const GreeterB = trio.GreeterB;

/// Defers its answer and records the resolver.
const Later = struct {
    resolver: *u64,

    pub fn handle(self: *Later, turn: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        self.resolver.* = try turn.deferAnswer();
        return .{ .void = {} };
    }
};

/// One question `a` asked `b` or an actor of its own, held as a promise on
/// `a`, whose projection the reader on `b` kept.
const Link = struct {
    vow: u64,
    resolver: u64,
    cap: driver.Capability,
    kept: driver.Capability,
    /// The projection the reader on `c` kept, which a settle also owes.
    watched: driver.Capability,
};

fn link(t: *Trio) !Link {
    const vow = try t.a.sendValues(t.ab.a, t.greeter, "greet", &.{}, t.arena.allocator());
    try t.pump();
    return pass(t, vow, GreeterB.resolver);
}

/// A link `a` settles itself, with the capability of the next one.
fn ownLink(t: *Trio) !Link {
    var resolver: u64 = 0;
    const later = t.a.adoptReservedLocalCapability(try t.a.reserveFreshCapability(null), try t.a.vat.spawn(driver.core.Hosting(Later), .{ .inner = .{ .resolver = &resolver } }));
    defer t.a.releaseCapabilityTerminal(later);
    const vow = try t.a.sendApplicationValues(later, "ask", &.{}, t.arena.allocator());
    try t.pump();
    return pass(t, vow, resolver);
}

fn pass(t: *Trio, vow: u64, resolver: u64) !Link {
    const cap = try t.a.vowCapability(vow);
    ReaderB.keep = true;
    ReaderB.kept = null;
    try t.passToB(cap);
    const kept = ReaderB.kept orelse return error.NothingKept;
    ReaderC.keep = true;
    ReaderC.kept = null;
    try t.passToC(cap);
    const watched = ReaderC.kept orelse return error.NothingKept;
    return .{ .vow = vow, .resolver = resolver, .cap = cap, .kept = kept, .watched = watched };
}

/// `b` answers `from`'s question with `to`'s promise. Nothing pumps.
fn settleTo(t: *Trio, from: Link, to: Link) !void {
    try t.b.resolverFulfillValue(from.resolver, .{ .capability = to.kept }, t.arena.allocator());
}

fn expectBrokenWith(t: *Trio, cap: driver.Capability, reason: []const u8) !void {
    const id = t.a.capabilities.resolve(cap).?.deferred;
    const row = t.a.capability_promises.get(id) orelse return error.NoPromiseRow;
    try std.testing.expectEqual(.broken, std.meta.activeTag(row.state));
    try std.testing.expectEqualStrings(reason, row.state.broken.message());
}

/// A send to each promise returns: refused when its chain ends broken,
/// otherwise a vow that settles once the chain does.
fn sendToEach(t: *Trio, links: []const Link, vows: []?u64) !void {
    for (links, vows) |l, *vow| {
        vow.* = t.a.sendApplicationValues(l.cap, "greet", &.{}, t.arena.allocator()) catch |err| blk: {
            try std.testing.expectEqual(error.PromiseBroken, err);
            break :blk null;
        };
    }
    try t.pump();
}

fn release(t: *Trio, links: []const Link, vows: []const ?u64) !void {
    for (vows) |vow| if (vow) |id| try t.a.vowRelease(id);
    for (links) |l| {
        try t.a.releaseCapability(l.cap, 1);
        try t.a.vowRelease(l.vow);
        try t.b.releaseCapability(l.kept, 1);
        try t.c.releaseCapability(l.watched, 1);
    }
    try t.pump();
    try t.expectClean();
}

/// Answer every pair `froms[i]` with `tos[i]` while `a` cannot write to `c`,
/// then let the settles finish telling it in the order they were answered.
fn settleParked(t: *Trio, froms: []const Link, tos: []const Link) !void {
    const held = try pressure.hold(t.ac.a.served.port.peer);
    for (froms, tos) |from, to| {
        try settleTo(t, from, to);
        try t.pump();
    }
    held.release();
    try t.pump();
}

/// Settle `links[i]` to `links[i + 1]` from the far end back, so each settle
/// lengthens the chain behind the one before it.
fn settleBackToFront(t: *Trio, links: []const Link) !void {
    var step = links.len - 1;
    while (step != 0) : (step -= 1) {
        try t.a.resolverFulfillValue(links[step - 1].resolver, .{ .capability = links[step].cap }, t.arena.allocator());
        try t.pump();
    }
}

fn cycleOfTwo(first: usize) !void {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    var links: [2]Link = undefined;
    for (&links) |*l| l.* = try link(&t);

    const second = 1 - first;
    try settleParked(&t, &.{ links[first], links[second] }, &.{ links[second], links[first] });
    var vows: [2]?u64 = undefined;
    try sendToEach(&t, &links, &vows);
    try expectBrokenWith(&t, links[second].cap, resolution_chain.cycle_message);
    try t.expectState(links[first].cap, .fulfilled);
    try std.testing.expectEqual(@as(?u64, null), vows[0]);
    try std.testing.expectEqual(@as(?u64, null), vows[1]);
    try release(&t, &links, &vows);
}

test "two promises settled to each other break the one that closes the cycle" {
    try cycleOfTwo(0);
}

test "two promises settled to each other in the other order break the one that closes the cycle" {
    try cycleOfTwo(1);
}

test "three promises settled in a ring break the one that closes the cycle" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    var links: [3]Link = undefined;
    for (&links) |*l| l.* = try link(&t);

    try settleParked(&t, &links, &.{ links[1], links[2], links[0] });
    var vows: [3]?u64 = undefined;
    try sendToEach(&t, &links, &vows);
    try expectBrokenWith(&t, links[2].cap, resolution_chain.cycle_message);
    try t.expectState(links[0].cap, .fulfilled);
    try t.expectState(links[1].cap, .fulfilled);
    for (vows) |vow| try std.testing.expectEqual(@as(?u64, null), vow);
    try release(&t, &links, &vows);
}

test "data that names one settled promise many times is searched for a cycle once" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    // Read as a tree, the first promise stands for more elements than a
    // frame may hold. It holds no cycle, and nothing here sends it.
    var links: [22]Link = undefined;
    for (&links) |*l| l.* = try ownLink(&t);

    var index = links.len - 1;
    try t.a.resolverFulfillValue(links[index].resolver, .{ .list = &.{} }, t.arena.allocator());
    try t.pump();
    while (index != 0) {
        index -= 1;
        const next: driver.Value = .{ .capability = links[index + 1].cap };
        try t.a.resolverFulfillValue(links[index].resolver, .{ .list = &.{ next, next } }, t.arena.allocator());
        try t.pump();
    }

    // Every promise holds its data. A partner owed more than `a` may queue
    // for it hears a break instead, and the promise settles all the same.
    for (links) |l| {
        const id = t.a.capabilities.resolve(l.cap).?.deferred;
        try std.testing.expectEqual(.fulfilled_data, std.meta.activeTag(t.a.capability_promises.get(id).?.state));
    }
}

test "releasing a long chain of promises settled to data leaves nothing held" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    // Each promise settles to data naming the next while the next is still
    // pending, and that data then holds the only retain on the next.
    const head = try link(&t);
    var last = head;
    for (0..chain_length) |_| {
        const next = try link(&t);
        try t.b.resolverFulfillValue(last.resolver, .{ .list = &.{.{ .capability = next.kept }} }, t.arena.allocator());
        try t.pump();
        try t.b.releaseCapability(next.kept, 1);
        try t.c.releaseCapability(next.watched, 1);
        try t.a.releaseCapability(next.cap, 1);
        try t.a.vowRelease(next.vow);
        try t.pump();
        last = next;
    }
    try t.b.resolverFulfillValue(last.resolver, .{ .list = &.{} }, t.arena.allocator());
    try t.pump();
    try std.testing.expect(t.a.capability_promises.count() > chain_length);

    try t.b.releaseCapability(head.kept, 1);
    try t.c.releaseCapability(head.watched, 1);
    try t.a.vowRelease(head.vow);
    try t.a.releaseCapability(head.cap, 1);
    try t.pump();
    try t.expectClean();
}

/// As long a chain as builds in about a second. A test build checks every
/// row after each Host verb, so the build is quadratic in it.
const chain_length = 400;
const bound = 3;

test "a chain of promises exactly at max_resolution_chain settles and carries sends to its end" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    t.a.opts.limits.max_resolution_chain = bound;
    var links: [bound + 1]Link = undefined;
    for (&links) |*l| l.* = try ownLink(&t);

    try settleBackToFront(&t, &links);
    for (links[0..bound]) |l| try t.expectState(l.cap, .fulfilled);

    var vows: [bound + 1]?u64 = undefined;
    try sendToEach(&t, &links, &vows);
    for (vows) |vow| try std.testing.expect(vow != null);
    try t.a.resolverFulfill(links[bound].resolver, .{ .string = "end" });
    try t.pump();
    try release(&t, &links, &vows);
}

test "a promise whose settle would carry its chain past max_resolution_chain breaks" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    t.a.opts.limits.max_resolution_chain = bound;
    var links: [bound + 2]Link = undefined;
    for (&links) |*l| l.* = try ownLink(&t);

    try settleBackToFront(&t, &links);
    try expectBrokenWith(&t, links[0].cap, resolution_chain.chain_limit_message);
    for (links[1 .. bound + 1]) |l| try t.expectState(l.cap, .fulfilled);

    var vows: [bound + 2]?u64 = undefined;
    try sendToEach(&t, &links, &vows);
    try std.testing.expectEqual(@as(?u64, null), vows[0]);
    for (vows[1..]) |vow| try std.testing.expect(vow != null);
    try t.a.resolverFulfill(links[bound + 1].resolver, .{ .string = "end" });
    try t.pump();
    try release(&t, &links, &vows);
}

test "a chain grown from its head past max_resolution_chain reads as broken" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    t.a.opts.limits.max_resolution_chain = bound;
    var links: [bound + 2]Link = undefined;
    for (&links) |*l| l.* = try link(&t);

    // Each settle extends a chain at its tail, which a settle cannot see.
    for (links[0 .. bound + 1], links[1..]) |from, to| try settleTo(&t, from, to);
    try t.pump();
    for (links[0 .. bound + 1]) |l| try t.expectState(l.cap, .fulfilled);

    var vows: [bound + 2]?u64 = undefined;
    try sendToEach(&t, &links, &vows);
    try std.testing.expectEqual(@as(?u64, null), vows[0]);
    for (vows[1..]) |vow| try std.testing.expect(vow != null);
    try t.b.resolverFulfill(links[bound + 1].resolver, .{ .string = "end" });
    try t.pump();
    try release(&t, &links, &vows);
}
