//! A vow for a send between two actors of one Host, passed outbound as a
//! capability (ADR-0068). No session carries the send, so the Host owns the
//! promise: it settles when the local answer does, each holder sees that one
//! settlement, and no session's close ends it.
const std = @import("std");
const glowcap = @import("glowcap");
const driver = glowcap.driver;
const capture = @import("../support/capture.zig");
const trio = @import("vow_capability/trio.zig");
const Trio = trio.Trio;
const ReaderB = trio.ReaderB;
const ReaderC = trio.ReaderC;
const GreeterA = trio.GreeterA;
const Target = trio.Target;
const listenOn = trio.listenOn;

fn spawn(host: *driver.core.Host, comptime B: type) !driver.Capability {
    const reservation = try host.reserveFreshCapability(null);
    const actor = try host.vat.spawn(driver.core.Hosting(B), .{ .inner = .{} });
    return host.adoptReservedLocalCapability(reservation, actor);
}

/// Ask an actor of `a`'s own, which holds its answer for `fulfill`.
fn askLocal(t: *Trio) !u64 {
    const greeter = try spawn(&t.a, GreeterA);
    defer t.a.releaseCapabilityTerminal(greeter, null);
    const vow = try t.a.sendApplicationValues(greeter, "greet", &.{}, t.arena.allocator());
    try t.pump();
    try std.testing.expectEqual(@as(usize, 1), GreeterA.ran);
    try std.testing.expect(t.a.vows.get(vow).?.peer() == null);
    return vow;
}

fn fulfill(t: *Trio, value: driver.Value) !void {
    try t.a.resolverFulfillValue(GreeterA.resolver, value, t.arena.allocator());
    try t.pump();
}

test "a pending local vow passed to two peers settles once with the data on each" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();

    const vow = try askLocal(&t);
    const cap = try t.a.vowCapability(vow);
    try t.expectState(cap, .pending);
    const again = try t.a.vowCapability(vow);
    try std.testing.expectEqual(cap, again);
    try t.a.releaseCapability(again, 1);

    try t.passToB(cap);
    var b_listened: capture.CapturedString = .{};
    try listenOn(&t.b, ReaderB.listen_vow, &b_listened);
    var b_sent: capture.CapturedString = .{};
    try listenOn(&t.b, ReaderB.send_vow, &b_sent);
    try t.passToC(cap);
    var c_listened: capture.CapturedString = .{};
    try listenOn(&t.c, ReaderC.listen_vow, &c_listened);

    try fulfill(&t, .{ .string = "hello" });
    try std.testing.expectEqualStrings("hello", b_listened.text());
    try std.testing.expect(b_sent.broken);
    try std.testing.expectEqualStrings("hello", c_listened.text());
    try t.expectState(cap, .fulfilled_data);

    try t.a.releaseCapability(cap, 1);
    try t.a.vowRelease(vow);
    try std.testing.expectEqual(@as(usize, 0), t.a.vows.count());
    try t.expectClean();
}

test "a local vow that settles with a capability fulfills the promise to it" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    const target = try spawn(&t.a, Target);
    defer t.a.releaseCapabilityTerminal(target, null);

    const vow = try askLocal(&t);
    const cap = try t.a.vowCapability(vow);
    try t.passToB(cap);
    var b_sent: capture.CapturedString = .{};
    try listenOn(&t.b, ReaderB.send_vow, &b_sent);
    const queued = try t.a.sendValues(t.ab.a, cap, "hit", &.{}, t.arena.allocator());
    var a_heard: capture.CapturedString = .{};
    try listenOn(&t.a, queued, &a_heard);
    try t.pump();
    try std.testing.expectEqual(@as(usize, 0), Target.ran);

    try fulfill(&t, .{ .capability = target });
    try std.testing.expectEqualStrings("from the target", b_sent.text());
    try std.testing.expectEqualStrings("from the target", a_heard.text());
    try t.expectState(cap, .fulfilled);

    try t.a.releaseCapability(cap, 1);
    try t.a.vowRelease(vow);
    try t.expectClean();
}

test "a released local vow lives for its promise, hears no completion, and leaves with the settlement" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();

    const vow = try askLocal(&t);
    const cap = try t.a.vowCapability(vow);
    try t.passToC(cap);
    var c_listened: capture.CapturedString = .{};
    try listenOn(&t.c, ReaderC.listen_vow, &c_listened);

    try t.a.vowRelease(vow);
    try t.a.vowRelease(vow);
    try std.testing.expectError(error.NoSuchVow, t.a.vowCapability(vow));
    try std.testing.expect(t.a.vows.get(vow) != null);

    try t.a.resolverFulfillValue(GreeterA.resolver, .{ .string = "hello" }, t.arena.allocator());
    while (try t.a.nextAction()) |action| switch (action) {
        .settled, .failed => return error.ReleasedVowCompleted,
        else => {},
    };
    try t.pump();
    try std.testing.expectEqualStrings("hello", c_listened.text());
    try std.testing.expectEqual(@as(usize, 0), t.a.vows.count());
    try std.testing.expectEqual(@as(usize, 0), t.a.pendingVowCount());
    try t.expectState(cap, .fulfilled_data);

    try t.a.releaseCapability(cap, 1);
    try t.expectClean();
}

test "a settled local vow passes as a promise that settles to the completion its row kept" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();

    const vow = try askLocal(&t);
    try fulfill(&t, .{ .string = "hello" });
    try std.testing.expect(t.a.vows.get(vow).?.completion == .fulfilled);
    const cap = try t.a.vowCapability(vow);
    try t.pump();
    try t.passToC(cap);
    try std.testing.expectEqualStrings("hello", ReaderC.text());
    try t.expectState(cap, .fulfilled_data);

    try t.a.releaseCapability(cap, 1);
    try t.a.vowRelease(vow);
    try std.testing.expectEqual(@as(usize, 0), t.a.vows.count());
    try t.expectClean();
}

test "a local vow that breaks breaks its promise, and a promise let go lets a released vow go" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();

    const vow = try askLocal(&t);
    const cap = try t.a.vowCapability(vow);
    try t.passToC(cap);
    var c_listened: capture.CapturedString = .{};
    try listenOn(&t.c, ReaderC.listen_vow, &c_listened);
    try t.a.resolverBreak(GreeterA.resolver, glowcap.ocapn.engine.Broken.unnamed("no answer"));
    try t.pump();
    try std.testing.expect(c_listened.broken);
    try t.expectState(cap, .broken);
    try t.a.releaseCapability(cap, 1);
    try t.a.vowRelease(vow);

    // A watched vow whose handle and promise are both let go has nobody
    // left to hear it, so its row leaves before the answer comes.
    GreeterA.reset();
    const unheard = try askLocal(&t);
    const dropped = try t.a.vowCapability(unheard);
    try t.a.vowRelease(unheard);
    try t.a.releaseCapability(dropped, 1);
    try t.pump();
    try std.testing.expect(t.a.vows.get(unheard) == null);
    try t.a.resolverFulfillValue(GreeterA.resolver, .{ .string = "late" }, t.arena.allocator());
    try t.pump();
    try t.expectClean();
}

test "closing the session a local vow's promise was passed over fails that session's call alone" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();
    const target = try spawn(&t.a, Target);
    defer t.a.releaseCapabilityTerminal(target, null);

    const vow = try askLocal(&t);
    const cap = try t.a.vowCapability(vow);
    try t.passToC(cap);
    const over_c = try t.a.callCapability(std.testing.allocator, t.ac.a, cap, "hit", &.{}, 512);
    defer over_c.deinit();
    const over_b = try t.a.callCapability(std.testing.allocator, t.ab.a, cap, "hit", &.{}, 512);
    defer over_b.deinit();
    try t.a.releaseSession(t.ac.a);
    try t.a.vat.drive();
    try t.expectState(cap, .pending);
    try std.testing.expect(over_c.result() == .failed);
    try std.testing.expect(over_b.result() == .pending);

    try t.a.resolverFulfillValue(GreeterA.resolver, .{ .capability = target }, t.arena.allocator());
    while (try t.a.nextAction()) |_| {}
    try t.expectState(cap, .fulfilled);
    try std.testing.expectEqualStrings("from the target", over_b.result().ready.string);
    try t.a.releaseCapability(cap, 1);
    try t.a.vowRelease(vow);
}

test "Host teardown frees a local vow's promise, what waits on it, and a completion its row kept" {
    var t: Trio = undefined;
    try t.init();
    defer t.deinit();

    const kept = try askLocal(&t);
    try fulfill(&t, .{ .string = "kept" });
    try std.testing.expect(t.a.vows.get(kept).?.completion == .fulfilled);
    GreeterA.reset();
    const vow = try askLocal(&t);
    const cap = try t.a.vowCapability(vow);
    const waiting = try t.a.callCapability(std.testing.allocator, t.ab.a, cap, "hit", &.{}, 512);
    defer waiting.deinit();
    try t.pump();
    try std.testing.expect(waiting.result() == .pending);
}

/// Refuses every call, so its answer is the failure.
const Refuser = struct {
    pub fn handle(_: *@This(), _: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        return error.Refused;
    }
};

test "a local vow whose actor fails breaks its promise, with its handle held or released" {
    for ([_]bool{ false, true }) |released| {
        var t: Trio = undefined;
        try t.init();
        defer t.deinit();
        const refuser = try spawn(&t.a, Refuser);
        defer t.a.releaseCapabilityTerminal(refuser, null);

        const vow = try t.a.sendApplicationValues(refuser, "ask", &.{}, t.arena.allocator());
        const cap = try t.a.vowCapability(vow);
        if (released) try t.a.vowRelease(vow);
        var completions: usize = 0;
        while (try t.a.nextAction()) |action| switch (action) {
            .settled, .failed => completions += 1,
            else => {},
        };
        try t.pump();
        try std.testing.expectEqual(@as(usize, if (released) 0 else 1), completions);
        try t.expectState(cap, .broken);
        try t.a.releaseCapability(cap, 1);
        if (!released) try t.a.vowRelease(vow);
        try std.testing.expect(t.a.vows.get(vow) == null);
        try t.expectClean();
    }
}
