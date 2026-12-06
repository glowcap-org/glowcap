//! A tell queued on a pending promise carries a capability whose home session
//! then closes on the partner's protocol violation. The closed session keeps
//! its application lifecycle until it is released, so giving the retained
//! capability back reaches its wire release and the closed Peer refuses it,
//! for a reason no later pass clears. The settle ends the tell anyway, gives
//! the retain back once, and the Host's other sessions keep serving.
const std = @import("std");
const glowcap = @import("glowcap");
const trio = @import("../../vow_capability/trio.zig");
const driver = glowcap.driver;
const Trio = trio.Trio;
const GreeterB = trio.GreeterB;

/// A pending answer on the greeter's session, and a tell queued on it that
/// carries the capability `c` serves, held by the tell alone. The partner's garbage frame then closes the session `c` serves it on.
const Fixture = struct {
    t: Trio,
    promise: driver.Capability,

    fn init(f: *Fixture) !void {
        f.* = .{ .t = undefined, .promise = undefined };
        try f.t.init();
        errdefer f.t.deinit();
        const vow = try f.t.ask();
        f.promise = try f.t.a.vowCapability(vow);
        try f.t.expectState(f.promise, .pending);
        try f.t.a.vowRelease(vow);

        try f.t.a.tellValues(f.t.ab.a, f.promise, "poke", &.{.{ .capability = f.t.c_reader }}, f.t.arena.allocator());
        // The test gives its own retain back, so the tell's is the only one
        // and releasing it owes the home a wire release.
        try f.t.a.releaseCapability(f.t.c_reader, 1);
        try std.testing.expectEqual(@as(?u64, 1), f.t.a.capabilities.retainCount(f.t.c_reader));

        // The partner on that session sends a frame that is no message.
        try std.testing.expectError(error.MalformedFrame, f.t.a.feedBytes(f.t.ac.a, "3:xyz"));
        try std.testing.expect(f.t.ac.a.sessionClosed());
        try std.testing.expect(!f.t.ac.a.isTerminating());
    }

    fn deinit(f: *Fixture) void {
        f.t.deinit();
    }

    /// The settle's tell left the queue, the tell's retain went back once, which retired the capability, the
    /// greeter's session is open, and a verb on it runs.
    fn expectSettleEnded(f: *Fixture) !void {
        try std.testing.expect(!f.t.a.node.hasAction());
        try std.testing.expectEqual(@as(?u64, null), f.t.a.capabilities.retainCount(f.t.c_reader));
        try std.testing.expect(f.t.ab.a.sessionOpen());
        const probe = try f.t.fetchHeldOn(&f.t.a, f.t.ab.a, "reader");
        try f.t.a.releaseCapability(probe, 1);
    }
};

test "core host: a settle to data ends a tell whose capability's home session closed on a violation" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.t.b.resolverFulfill(GreeterB.resolver, .{ .string = "done" });
    try f.t.pump();

    try f.expectSettleEnded();
    try f.t.a.releaseCapability(f.promise, 1);
}
