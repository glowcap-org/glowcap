//! A cleanup release reached from the middle of a promise's retirement. `a`
//! queues a send on a pending promise with an argument homed on `c`, and
//! holds the send's vow as a promise `p` whose queued send is the only holder
//! of that argument. Retiring `p` releases the argument, which owes `c` a GC
//! message. Meanwhile a local turn is queued whose handler asks for a vow's
//! promise, which adds a row to a full promise table and moves every row.
//! The release marks `c`'s session dirty and runs no pump, so the row the
//! retirement holds stays where it is, and the verb's tail runs the turn.
const std = @import("std");
const glowcap = @import("glowcap");
const driver = glowcap.driver;
const trio = @import("vow_capability/trio.zig");
const Trio = trio.Trio;
const Target = trio.Target;

/// Defers every answer on `c`, so a promise on `a` stays pending.
const GreeterC = struct {
    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        _ = try ht.deferAnswer();
        return .{ .void = {} };
    }
};

/// Asks `target` on `c` and holds the answer as a promise, from inside its
/// turn.
const Minter = struct {
    pub var target: ?driver.Capability = null;
    pub var vow: u64 = 0;
    pub var minted: ?driver.Capability = null;

    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        vow = try ht.send(target.?, "greet", &.{});
        minted = try ht.host.vowCapability(vow);
        return .{ .void = {} };
    }
};

const Setup = struct {
    greeter_c: driver.Capability,
    queue: driver.Capability,
    queue_vow: u64,
    p: driver.Capability,
    fillers: [8]driver.Capability,
    filler_vows: [8]u64,
    filler_len: usize,
    minter: driver.Capability,
    mint: u64,

    fn arrange(s: *Setup, t: *Trio) !void {
        Minter.target = t.c_reader;
        Minter.vow = 0;
        Minter.minted = null;
        _ = try t.ac.b.served.publish(&t.c.vat, "target", driver.core.Hosting(Target), .{ .inner = .{} });
        _ = try t.ac.b.served.publish(&t.c.vat, "greeter", driver.core.Hosting(GreeterC), .{ .inner = .{} });
        const argument = try t.fetchHeldOn(&t.a, t.ac.a, "target");
        s.greeter_c = try t.fetchHeldOn(&t.a, t.ac.a, "greeter");

        // A send on the pending promise `queue`, asked of `c`, waits in its
        // row with the argument. Its vow is on the greeter's session to `b`,
        // and its promise is `p`. The application lets go
        // of the vow handle and of the argument, so the queued send holds the
        // only retain on the argument.
        s.queue_vow = try t.a.sendValues(t.ac.a, s.greeter_c, "greet", &.{}, t.arena.allocator());
        try t.pump();
        s.queue = try t.a.vowCapability(s.queue_vow);
        const hit = try t.a.sendValues(t.ab.a, s.queue, "hit", &.{.{ .capability = argument }}, t.arena.allocator());
        s.p = try t.a.vowCapability(hit);
        try t.a.vowRelease(hit);
        try t.a.releaseCapability(argument, 1);

        // Fill `a`'s promise table so the next row grows it.
        s.filler_len = 0;
        while (t.a.capability_promises.available != 0) : (s.filler_len += 1) {
            s.filler_vows[s.filler_len] = try t.a.sendValues(t.ab.a, t.greeter, "greet", &.{}, t.arena.allocator());
            s.fillers[s.filler_len] = try t.a.vowCapability(s.filler_vows[s.filler_len]);
        }
        s.minter = try t.a.spawn(t.ac.a, driver.core.Hosting(Minter), .{ .inner = .{} });
        try t.pump();

        // The turn that adds the row is queued while `a`'s quantum is spent.
        const quantum = t.a.opts.host_work_quantum;
        t.a.opts.host_work_quantum = 0;
        defer t.a.opts.host_work_quantum = quantum;
        s.mint = try t.a.sendValues(t.ac.a, s.minter, "mint", &.{}, t.arena.allocator());
        try std.testing.expect(Minter.minted == null);
        try std.testing.expectEqual(@as(u32, 0), t.a.capability_promises.available);
    }

    fn finish(s: *Setup, t: *Trio) !void {
        try t.pump();
        try std.testing.expect(Minter.minted != null);
        try t.a.releaseCapability(Minter.minted.?, 1);
        try t.a.vowRelease(Minter.vow);
        try t.a.vowRelease(s.mint);
        t.a.releaseCapabilityTerminal(s.minter, null);
        for (s.fillers[0..s.filler_len], s.filler_vows[0..s.filler_len]) |filler, vow| {
            try t.a.releaseCapability(filler, 1);
            try t.a.vowRelease(vow);
        }
        try t.a.releaseCapability(s.queue, 1);
        try t.a.vowRelease(s.queue_vow);
        try t.a.releaseCapability(s.greeter_c, 1);
        try t.pump();
    }
};

test "a promise whose retirement releases a remote argument holds its row while queued work waits" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    var s: Setup = undefined;
    try s.arrange(&t);

    try t.a.releaseCapability(s.p, 1);
    try std.testing.expect(t.a.capabilities.resolve(s.p) == null);
    // The verb's tail ran the queued turn once the retirement let go.
    try std.testing.expect(Minter.minted != null);
    try std.testing.expectEqual(@as(usize, 0), t.a.vat.local_ingress.pending_turns);
    try s.finish(&t);
    try t.expectClean();
}

test "a session release that retires such a promise holds its row while queued work waits" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    var s: Setup = undefined;
    try s.arrange(&t);

    // `p`'s vow is on the greeter's session, so its release breaks `p`. The
    // pairs are not pumped after: the released shell is gone.
    try t.a.releaseSession(t.ab.a);
    try std.testing.expect(Minter.minted != null);
    try std.testing.expectEqual(@as(usize, 0), t.a.vat.local_ingress.pending_turns);
    try t.a.releaseCapability(Minter.minted.?, 1);
    t.a.releaseCapabilityTerminal(s.minter, null);
}
