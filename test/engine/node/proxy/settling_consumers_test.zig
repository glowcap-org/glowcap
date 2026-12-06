//! A home's settling listener follows its promise's consumers: a relay whose
//! recipient closed leaves the listener armed with none, and a later relay or
//! listen on that promise, or a relay shortened onto it, serves it again.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;

const openKeyedSessionWithCounterpart = @import("../harness.zig").openKeyedSessionWithCounterpart;
const projection_support = @import("../../../support/projection.zig");

/// The home's promise every relay below settles through.
const settled_pos: u64 = 4;
/// The home's second promise, shortened onto `settled_pos`.
const shortened_pos: u64 = 6;

const Fixture = struct {
    node: Node,
    home: engine.PeerHandle,
    counterpart: engine.Peer,
    /// The shortening listener of `shortened_pos`.
    shortened_shortening: model.ExportPosition,

    fn init(self: *Fixture, allocator: std.mem.Allocator, seed: u8) !void {
        self.node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(seed)));
        errdefer self.node.deinit();
        self.home = try self.node.registerPeer(.{ .captp_version = .next });
        self.counterpart = try openKeyedSessionWithCounterpart(
            allocator,
            &self.node,
            self.node.peer(self.home).?,
            @as([crypto.seed_bytes]u8, @splat(seed + 1)),
        );
        const home = self.homePeer();
        try home.session_state.registerImport(.from(settled_pos));
        try engine.listen.ensureShorteningListener(home, .from(settled_pos));
        try home.session_state.registerImport(.from(shortened_pos));
        self.shortened_shortening = home.session_state.exports.nextPosition();
        try engine.listen.ensureShorteningListener(home, .from(shortened_pos));
        _ = try self.drainHome();
    }

    fn deinit(self: *Fixture) void {
        self.counterpart.deinit();
        self.node.deinit();
    }

    fn homePeer(self: *Fixture) *engine.Peer {
        return self.node.peer(self.home).?;
    }

    /// Step the home and discard its frames, counting settling listens.
    fn drainHome(self: *Fixture) !usize {
        const home = self.homePeer();
        while ((try home.step()) != .idle) {}
        var settling: usize = 0;
        while (home.takeOutbound()) |frame_in| {
            var frame = frame_in;
            defer frame.deinit();
            const body = try codec.syrup.decodeBodyForProfile(.next, frame.view());
            if (body == .listen and body.listen.mode == .settling_only) settling += 1;
        }
        return settling;
    }

    /// Relay the home's promise at `wire_pos` to a fresh recipient and
    /// return the recipient and its projection.
    fn relay(self: *Fixture, wire_pos: u64) !struct { engine.PeerHandle, model.ExportPosition } {
        const route = try self.node.enrollForeign(self.home, model.FarRef.promise(wire_pos));
        return self.relayRoute(route.routed.id);
    }

    fn relayRoute(self: *Fixture, route: model.CapabilityRouteId) !struct { engine.PeerHandle, model.ExportPosition } {
        const recipient = try self.node.registerPeer(.{});
        const projected = (try self.node.proxyForeignPromiseFulfill(recipient, route)).?;
        const projection: model.ExportPosition = .from(projected.near.export_position.int());
        // Hold the projection as the partner would once its message is sent.
        self.node.peer(recipient).?.session_state.exports.retain(projection);
        return .{ recipient, projection };
    }

    fn settledIncarnation(self: *Fixture) glowcap.ocapn.session.PromiseIncarnation {
        return self.homePeer().session_state.shorteningIncarnationForImport(.from(settled_pos)).?;
    }

    /// The partner delivers `deliver` to the home.
    fn recvDeliver(self: *Fixture, allocator: std.mem.Allocator, target: u64, args: []const model.Argument) !void {
        var frame = try codec.syrup.encodeMessageForProfile(allocator, .next, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(target) },
            .args = args,
        } });
        defer frame.deinit();
        try self.homePeer().recvBorrowed(frame.view());
    }

    /// The partner settles the promise at `settled_pos` through `listener`
    /// and the Host hands the callback to the Node. False when no proxy
    /// heard it.
    fn settle(self: *Fixture, allocator: std.mem.Allocator, listener: model.ExportPosition) !bool {
        const args = [_]model.Argument{ .{ .symbol = "fulfill" }, .{ .bytes = "settled" } };
        try self.recvDeliver(allocator, listener.int(), &args);
        // A callback the session consumes surfaces nothing to hand on.
        var event = self.homePeer().pollEvent() orelse return false;
        defer event.deinit();
        const resolution = try engine.events.resolutionFromResolverCallback(event.wireView().deliver.args);
        return self.node.claimProjectedProxyListenerFire(allocator, self.home, listener.int(), resolution);
    }

    /// The partner releases its one mention of `listener`.
    fn releaseMention(self: *Fixture, listener: model.ExportPosition) !void {
        try self.homePeer().session_state.recordRecv(.{ .gc_export = .{
            .positions = &.{listener.int()},
            .deltas = &.{1},
        } });
    }
};

/// Relay the settled promise to R and close R, relay the second
/// promise to R2, then shorten the second onto the first. Returns R2, its
/// projection, and the settled promise's listener.
fn shortenOntoUnconsumedListener(
    fixture: *Fixture,
    allocator: std.mem.Allocator,
) !struct { engine.PeerHandle, model.ExportPosition, model.ExportPosition } {
    const first, _ = try fixture.relay(settled_pos);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const state = &fixture.homePeer().session_state;
    const listener = state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    fixture.node.peer(first).?.closeSession();
    try std.testing.expectEqual(
        glowcap.ocapn.session.RetiredResolverState.pending,
        state.retiredResolverState(listener).?,
    );

    const second, const projection = try fixture.relay(shortened_pos);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const shortening_args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .near = model.NearRef.promise(settled_pos) } },
    };
    try fixture.recvDeliver(allocator, fixture.shortened_shortening.int(), &shortening_args);
    // Both promises converge on the settled promise's listener, so nothing
    // new reaches the wire.
    try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
    try std.testing.expect(fixture.node.isProxyHomeListener(fixture.home, listener.int()));
    return .{ second, projection, listener };
}

fn expectSettled(fixture: *Fixture, recipient: engine.PeerHandle, projection: model.ExportPosition) !void {
    const resolution = projection_support.resolution(&fixture.node.peer(recipient).?.session_state, projection).?;
    try std.testing.expectEqualStrings("settled", resolution.fulfill.bytes);
}

test "a relay shortened onto a closed relay's listener hears the settlement" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x51);
    defer fixture.deinit();
    const second, const projection, const listener = try shortenOntoUnconsumedListener(&fixture, allocator);

    try std.testing.expect(try fixture.settle(allocator, listener));
    try expectSettled(&fixture, second, projection);
    try std.testing.expect(!fixture.homePeer().session_state.promiseSettlingListenerClaimed(fixture.settledIncarnation()));
}

test "a relay shortened onto a closed relay's listener keeps it when the partner releases it" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x53);
    defer fixture.deinit();
    _, _, const listener = try shortenOntoUnconsumedListener(&fixture, allocator);

    // A relay never shortened keeps its claimed Node listener through the
    // partner's release, as the shortened one does.
    try fixture.releaseMention(listener);
    const state = &fixture.homePeer().session_state;
    try std.testing.expectEqual(@as(u64, 1), state.exportRefcount(listener));
    try std.testing.expect(state.resolverPurpose(listener).? == .node_settling);
    try std.testing.expect(state.promiseSettlingNodeClaimed(fixture.settledIncarnation()));
    try std.testing.expect(fixture.node.isProxyHomeListener(fixture.home, listener.int()));
}

test "closing the shortened relay leaves the listener a relay never shortened would" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |release_mention| {
        var fixture: Fixture = undefined;
        try fixture.init(allocator, 0x55);
        defer fixture.deinit();
        const second, _, const listener = try shortenOntoUnconsumedListener(&fixture, allocator);

        fixture.node.peer(second).?.closeSession();
        const state = &fixture.homePeer().session_state;
        try std.testing.expectEqual(
            glowcap.ocapn.session.RetiredResolverState.pending,
            state.retiredResolverState(listener).?,
        );
        try std.testing.expect(!state.promiseSettlingNodeClaimed(fixture.settledIncarnation()));
        if (release_mention) {
            try fixture.releaseMention(listener);
            try std.testing.expect(state.exportSlot(listener) == null);
        } else {
            try std.testing.expect(!try fixture.settle(allocator, listener));
            try std.testing.expectEqual(
                glowcap.ocapn.session.RetiredResolverState.complete,
                state.retiredResolverState(listener).?,
            );
        }
        try std.testing.expect(!state.promiseSettlingListenerClaimed(fixture.settledIncarnation()));
    }
}

test "a relay after a closed relay adopts its listener and hears the settlement" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x57);
    defer fixture.deinit();
    const route = try fixture.node.enrollForeign(fixture.home, model.FarRef.promise(settled_pos));
    const first, _ = try fixture.relayRoute(route.routed.id);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const state = &fixture.homePeer().session_state;
    const listener = state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    fixture.node.peer(first).?.closeSession();

    const third, const projection = try fixture.relayRoute(route.routed.id);
    // The partner still holds the armed listener, so the third relay sends
    // no second one.
    try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
    try std.testing.expectEqual(listener, state.promiseSettlingListenerExport(fixture.settledIncarnation()).?);
    try std.testing.expect(try fixture.settle(allocator, listener));
    try expectSettled(&fixture, third, projection);
}

test "a listen after a released listen adopts its listener and settles" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x59);
    defer fixture.deinit();
    const home = fixture.homePeer();
    const promise: model.Reference = .{ .far = model.FarRef.promise(settled_pos) };
    const first = try engine.listen.listenOnFar(home, promise);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const listener = home.session_state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    try home.session_state.releaseOutboundAnswer(first.position);

    const second = try engine.listen.listenOnFar(home, promise);
    try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
    const args = [_]model.Argument{ .{ .symbol = "fulfill" }, .{ .bytes = "settled" } };
    try fixture.recvDeliver(allocator, listener.int(), &args);
    var event = home.pollEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(second.position, event.view().resolve.answer);
    try std.testing.expectEqual(
        glowcap.ocapn.session.AnswerStatus.fulfilled,
        home.session_state.outboundAnswer(second.position).?.status,
    );
}

test "a listen that would adopt a listener on a closed session is refused and changes nothing" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x5b);
    defer fixture.deinit();
    const home = fixture.homePeer();
    const promise: model.Reference = .{ .far = model.FarRef.promise(settled_pos) };
    const first = try engine.listen.listenOnFar(home, promise);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const state = &home.session_state;
    const listener = state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    try state.releaseOutboundAnswer(first.position);
    home.closeSession();

    const answers = state.outbound_answers.len();
    const purpose = state.resolverPurpose(listener).?;
    try std.testing.expectError(error.SessionClosed, engine.listen.listenOnFar(home, promise));
    try std.testing.expectEqual(answers, state.outbound_answers.len());
    try std.testing.expectEqual(std.meta.activeTag(purpose), std.meta.activeTag(state.resolverPurpose(listener).?));
    try std.testing.expect(state.promiseSettlingListenerUnconsumed(state.promiseWirePosition(.from(settled_pos))));
}

test "a relay refused after it adopted a listener leaves it armed and a later relay adopts it" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x5d);
    defer fixture.deinit();
    const route = try fixture.node.enrollForeign(fixture.home, model.FarRef.promise(settled_pos));
    const first, _ = try fixture.relayRoute(route.routed.id);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const state = &fixture.homePeer().session_state;
    const listener = state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    fixture.node.peer(first).?.closeSession();
    const mentions = state.exportRefcount(listener);

    var refused: usize = 0;
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const recipient = try fixture.node.registerPeer(.{});
        failing.fail_index = failing.alloc_index + attempt;
        const projected = fixture.node.proxyForeignPromiseFulfill(recipient, route.routed.id) catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            refused += 1;
            try std.testing.expect(state.promiseSettlingListenerUnconsumed(.from(settled_pos)));
            try std.testing.expect(state.resolverPurpose(listener).? == .retired);
            try std.testing.expectEqual(
                glowcap.ocapn.session.RetiredResolverState.pending,
                state.retiredResolverState(listener).?,
            );
            try std.testing.expectEqual(mentions, state.exportRefcount(listener));
            try std.testing.expect(!fixture.node.isProxyHomeListener(fixture.home, listener.int()));
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(projected != null);
        break;
    }
    try std.testing.expect(refused != 0);
    try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
    try std.testing.expectEqual(listener, state.promiseSettlingListenerExport(fixture.settledIncarnation()).?);
    try std.testing.expect(fixture.node.isProxyHomeListener(fixture.home, listener.int()));
    try std.testing.expect(state.resolverPurpose(listener).? == .node_settling);
}

test "a listen's answer converging onto an unconsumed listener hears the partner's settlement" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x5f);
    defer fixture.deinit();
    const home = fixture.homePeer();
    const state = &home.session_state;
    const first, _ = try fixture.relay(settled_pos);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const listener = state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    fixture.node.peer(first).?.closeSession();
    const answer = (try engine.listen.listenOnFar(home, .{ .far = model.FarRef.promise(shortened_pos) })).position;
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());

    const shortening_args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .near = model.NearRef.promise(settled_pos) } },
    };
    try fixture.recvDeliver(allocator, fixture.shortened_shortening.int(), &shortening_args);
    try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
    try std.testing.expectEqual(answer, state.resolverPurpose(listener).?.application_answer);

    const incarnation = fixture.settledIncarnation();
    const args = [_]model.Argument{ .{ .symbol = "fulfill" }, .{ .bytes = "settled" } };
    try fixture.recvDeliver(allocator, listener.int(), &args);
    var event = home.pollEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(answer, event.view().resolve.answer);
    try std.testing.expectEqual(
        glowcap.ocapn.session.AnswerStatus.fulfilled,
        state.outboundAnswer(answer).?.status,
    );
    try std.testing.expect(!state.promiseSettlingListenerUnconsumed(.from(settled_pos)));
    try std.testing.expect(!state.promiseSettlingListenerClaimed(incarnation));
}
