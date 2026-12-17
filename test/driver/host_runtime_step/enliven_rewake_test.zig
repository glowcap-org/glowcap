//! A blocked blocking enliven ends its wait when a new decision would differ,
//! not only when the blocker it named settles. Each case holds the blocker
//! live and opens an authenticated session for the peer's key during the
//! wait: the call returns on that session while the blocker stands.

const std = @import("std");
const glowcap = @import("glowcap");
const Rig = @import("pressure_rig.zig").Rig;
const residents = @import("../host_runtime_multiplexed/residents.zig");

const model = glowcap.ocapn.model;
const Holder = residents.AcceptOwnershipResident;

/// The wait's budget. The rig's clock moves 1µs a reading, so a call that
/// waited the blocker out would read past it.
const settle_ms = 50;

/// A rig whose authenticated partner opens on the runtime's first read, with
/// a second, key-scheme transport whose dials never connect.
const Scene = struct {
    rig: *Rig,
    holder: Holder,
    observed: residents.ObservedOpen = .{},
    key: [glowcap.crypto.PeerKey.designator_len]u8,

    fn build(self: *Scene) !void {
        self.rig = try Rig.build(std.testing.allocator, .{
            .fetches = 0,
            .blocking = true,
            .authenticate_partner = true,
            .opens_on_read = true,
            .unattended_on_open = true,
            .clock_step_ns = std.time.ns_per_us,
        });
        errdefer self.rig.destroy();
        self.holder = try Holder.init();
        self.holder.hold_connect = true;
        _ = try self.rig.runtime.addResident(
            .{ .symbol = Holder.transport, .designator_scheme = .key },
            self.holder.multiplexedResident(),
        );
        try self.rig.runtime.core.ensureAdvertisedLocator(Holder.transport);
        self.key = self.rig.partner.host.node.publicKey().toDesignator();
        self.rig.runtime.opts.settle = .{ .ms = settle_ms };
    }

    fn destroy(self: *Scene) void {
        self.rig.destroy();
        self.holder.deinit();
    }

    /// The partner's key over the held transport.
    fn peer(self: *const Scene) model.PeerLocator {
        return .hintless(Holder.transport, &self.key);
    }

    /// An application dial to the partner's key whose connect never
    /// completes, so its session stays handshaking.
    fn startHeldDial(self: *Scene) !*glowcap.driver.core.HostSession {
        try self.rig.runtime.startDial(self.peer(), .inherit, 5, .{
            .ctx = &self.observed,
            .reserve = residents.ObservedOpen.reserve,
            .release = residents.ObservedOpen.release,
            .opened = residents.ObservedOpen.opened,
            .failed = residents.ObservedOpen.failed,
        });
        const session = self.rig.runtime.core.dialedSessionFor(Holder.transport, &self.key) orelse return error.MissingDial;
        try std.testing.expect(!session.sessionOpen());
        return session;
    }

    /// Let the partner's hello reach the runtime's next read.
    fn offerHello(self: *Scene) !void {
        self.rig.resident.offer(&self.rig.burst);
        _ = try self.rig.resident.wake.nudge();
    }

    /// The decision the call starts from, before any wait.
    fn firstBlocker(self: *Scene) !glowcap.driver.core.Host.EnlivenBlocker {
        var decision = try self.rig.runtime.core.prepareEnlivenCapability(std.testing.allocator, .{
            .peer = self.peer(),
            .swissnum = "treasure",
        });
        defer decision.deinit();
        return decision.blocker() orelse error.MissingBlocker;
    }

    /// The blocked call returns on the authenticated session that opened,
    /// which waits for its accept owner, long before its deadline.
    fn expectReturnsOnOpenedSession(self: *Scene) !void {
        const started = self.rig.runtime.nowMs();
        try std.testing.expectError(error.SessionAwaitingDispatch, self.rig.runtime.enliven(.{
            .peer = self.peer(),
            .swissnum = "treasure",
        }));
        try std.testing.expect(self.rig.runtime.nowMs() - started < settle_ms / 2);
        const opened = self.rig.observed.session orelse return error.NeverOpened;
        try std.testing.expect(opened.sessionOpen());
        try std.testing.expect(opened.served.port.peer.provesDurableName(glowcap.crypto.DurableName.fromDesignator(&self.key).?));
    }
};

test "blocking enliven waiting on a conflicting dial takes a session that opens meanwhile" {
    var scene: Scene = undefined;
    try scene.build();
    defer scene.destroy();
    var direct: [1]model.HintEntry = undefined;
    var alternative_peer = scene.peer();
    alternative_peer.hints = model.Hints.forDirectAddresses("alt.test:1", &direct);
    const alternative = try model.uri.writePeer(std.testing.allocator, alternative_peer);
    defer std.testing.allocator.free(alternative);
    const hints = [_]model.HintEntry{.{ .name = model.transport.hint_alt_locators, .value = .{ .string = alternative } }};
    var planned = scene.peer();
    planned.hints = .{ .entries = &hints };
    const first = try scene.rig.runtime.core.enlivenCapability(std.testing.allocator, .{ .peer = planned, .swissnum = "treasure" });
    defer first.deinit();
    _ = try scene.rig.runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 1), scene.holder.dial_starts);
    const blocker = try scene.firstBlocker();
    try std.testing.expect(blocker == .dial);
    try std.testing.expect(scene.rig.runtime.core.node.dialServesIdentity(blocker.dial));
    try scene.offerHello();

    try scene.expectReturnsOnOpenedSession();
    // The conflicting dial it waited on still serves the peer.
    try std.testing.expect(first.result() == .pending);
    try std.testing.expectEqual(@as(usize, 1), scene.rig.runtime.core.node.pendingDialCount());
}

test "blocking enliven waiting on a handshaking session takes a session that opens meanwhile" {
    var scene: Scene = undefined;
    try scene.build();
    defer scene.destroy();
    const handshaking = try scene.startHeldDial();
    const blocker = try scene.firstBlocker();
    try std.testing.expectEqual(handshaking.peer_handle, blocker.session.peer);
    try std.testing.expect(blocker.session.phase == .active and !blocker.session.open);
    try scene.offerHello();

    try scene.expectReturnsOnOpenedSession();
    // The handshaking session it waited on has not moved.
    try std.testing.expect(!handshaking.sessionOpen());
    try std.testing.expect(handshaking.lifecyclePhase() == .active);
    try std.testing.expectEqual(@as(usize, 0), scene.rig.runtime.core.node.pendingDialCount());
}
