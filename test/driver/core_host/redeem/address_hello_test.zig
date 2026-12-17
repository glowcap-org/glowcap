//! A dialed key-transport session whose channel proves the partner's key,
//! while the partner's hello declares an address location, reaches the
//! partner without being indexed under its durable key. An id sturdyref for
//! that key selects the session once it is open and waits on it before.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");
const harness = @import("../harness.zig");

const model = glowcap.ocapn.model;
const driver = glowcap.driver;
const crypto = glowcap.crypto;
const Host = driver.core.Host;
const iroh = model.transport.iroh;

const Scene = struct {
    client: Host,
    server: Host,
    dials: std.ArrayList(harness.ParkedDial) = .empty,
    server_key: [crypto.PeerKey.designator_len]u8,
    route: []u8,
    via: [1]model.HintEntry,
    pair: harness.Pair,

    /// The client dials the server's key over iroh and binds the channel to
    /// it. The server's accepted session advertises a tcp address.
    fn build(self: *Scene, seed: u8) !void {
        const allocator = std.testing.allocator;
        const client_seed = @as([32]u8, @splat(seed));
        const server_seed = @as([32]u8, @splat(seed + 1));
        self.client = test_host.init(allocator, client_seed, harness.nextRouteOptions());
        errdefer self.client.deinit();
        self.server = test_host.init(allocator, server_seed, Host.Options.init(.unchecked, harness.frame_cap));
        errdefer self.server.deinit();
        self.dials = .empty;
        self.server_key = harness.keyedDesignator(server_seed);
        const client_key = harness.keyedDesignator(client_seed);
        const accepted = try harness.publishAndOpenAccepted(&self.server, model.transport.tcp, "127.0.0.1:7931", &.{});
        try self.server.bindVerifiedChannelKey(accepted, &client_key);
        _ = try accepted.served.publish(&accepted.host.vat, "widget", harness.Widget, .{});
        try self.client.ensureAdvertisedLocator(iroh);
        const dialed = try self.client.openDialedLocator(.hintless(iroh, &self.server_key));
        try self.client.bindVerifiedChannelKey(dialed, &self.server_key);
        self.pair = .{ .ah = &self.client, .a = dialed, .bh = &self.server, .b = accepted };
        self.route = try allocator.print("ocapn://{s}.iroh", .{self.server_key[0..]});
        self.via = .{.{ .name = model.transport.hint_via, .value = .{ .string = self.route } }};
    }

    fn deinit(self: *Scene) void {
        std.testing.allocator.free(self.route);
        harness.deinitParked(std.testing.allocator, &self.dials);
        self.client.deinit();
        self.server.deinit();
    }

    fn pump(self: *Scene) !void {
        try harness.pumpToQuiescence(std.testing.allocator, &.{ &self.client, &self.server }, &.{self.pair}, &self.dials);
    }

    fn sturdyref(self: *const Scene) model.SturdyRef {
        return .{
            .peer = .{ .transport = model.transport.id, .designator = &self.server_key, .hints = .{ .entries = &self.via } },
            .swissnum = "widget",
        };
    }

    /// The open session proves the key but is not indexed under it.
    fn expectUnindexedProof(self: *Scene) !void {
        const dialed = self.pair.a;
        try std.testing.expect(dialed.sessionOpen());
        try std.testing.expect(dialed.served.port.peer.provesDurableName(crypto.DurableName.fromDesignator(&self.server_key).?));
        try std.testing.expect(self.client.authenticatedSessionFor(crypto.PeerKey.fromDesignator(&self.server_key).?.name()) == null);
    }

    /// The decision selects the dialed session, and its fetch settles over it
    /// with no dial staged.
    fn expectSelectsDialed(self: *Scene) !void {
        const pending = self.client.node.pendingDialCount();
        var decision = try self.client.prepareEnlivenCapability(std.testing.allocator, self.sturdyref());
        defer decision.deinit();
        try std.testing.expectEqual(self.pair.a, decision.selectedSession() orelse return error.SessionNotSelected);
        var fetched = harness.CapturedRef{};
        try self.client.vowOn(try decision.commitAction(), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
        try self.pump();
        _ = try fetched.require();
        try std.testing.expectEqual(pending, self.client.node.pendingDialCount());
        try std.testing.expectEqual(@as(usize, 0), self.dials.items.len);
    }
};

test "core host: an id decision selects an open session proving the key that its hello did not index" {
    var scene: Scene = undefined;
    try scene.build(0x84);
    defer scene.deinit();
    try scene.pump();
    try scene.expectUnindexedProof();

    try scene.expectSelectsDialed();
}

test "core host: an id decision waits on a handshaking session proving the key, then selects it" {
    var scene: Scene = undefined;
    try scene.build(0x86);
    defer scene.deinit();
    try std.testing.expect(!scene.pair.a.sessionOpen());
    {
        var decision = try scene.client.prepareEnlivenCapability(std.testing.allocator, scene.sturdyref());
        defer decision.deinit();
        const blocker = decision.blocker() orelse return error.MissingBlocker;
        try std.testing.expectEqual(scene.pair.a.peer_handle, blocker.session.peer);
        try std.testing.expect(!blocker.session.open);
        try std.testing.expectError(error.HandshakeIncomplete, decision.commitAction());
    }
    try std.testing.expectEqual(@as(usize, 0), scene.client.node.pendingDialCount());

    try scene.pump();
    try scene.expectUnindexedProof();
    try scene.expectSelectsDialed();
}
