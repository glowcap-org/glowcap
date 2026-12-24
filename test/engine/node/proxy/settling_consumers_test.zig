//! A home's settling listener follows its promise's consumers: a relay whose
//! recipient closed leaves the listener armed with none, and a later relay or
//! listen on that promise, or a relay shortened onto it, serves it again.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;

const settling_fixture = @import("settling_fixture.zig");
const Fixture = settling_fixture.Fixture;
const settled_pos = settling_fixture.settled_pos;
const shortened_pos = settling_fixture.shortened_pos;
const projection_support = @import("../../../support/projection.zig");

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

test "a relay refused for memory leaves the listener armed, and a later relay adopts it" {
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

/// The home hands the partner a promise of its own, and the partner fulfills
/// the shortening listener of `shortened_pos` with it. Returns the event the
/// home surfaced, if any.
fn shortenOntoOwnPromise(fixture: *Fixture, allocator: std.mem.Allocator) !?engine.Event {
    const home = fixture.homePeer();
    const own = try home.session_state.allocateLocalPromiseProjection();
    try home.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = model.FarRef.promise(settled_pos) },
        .args = &.{.{ .reference = .{ .near = model.NearRef.promise(own.export_position.int()) } }},
    } });
    _ = try fixture.drainHome();
    const args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .far = model.FarRef.promise(own.export_position.int()) } },
    };
    try fixture.recvDeliver(allocator, fixture.shortened_shortening.int(), &args);
    return home.pollEvent();
}

test "a relay of a promise that shortens onto the home's own promise hears it on the shortening listener" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x61);
    defer fixture.deinit();
    _ = try fixture.relay(shortened_pos);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());

    var event = (try shortenOntoOwnPromise(&fixture, allocator)).?;
    defer event.deinit();

    // The partner discarded the settling listener, so the proxy answers to
    // the listener the callback arrived on.
    const fired = fixture.shortened_shortening.int();
    try std.testing.expect(fixture.node.isProxyHomeListener(fixture.home, fired));
    const resolution = try engine.events.resolutionFromResolverCallback(event.wireView().deliver.args);
    try std.testing.expect(try fixture.node.claimProjectedProxyListenerFire(allocator, fixture.home, fired, resolution));
    try std.testing.expect(!fixture.node.isProxyHomeListener(fixture.home, fired));
    try std.testing.expect(fixture.homePeer().sessionIsOpen());
}

test "a relay after a promise shortened onto the home's own promise is refused" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, 0x63);
    defer fixture.deinit();
    try std.testing.expect((try shortenOntoOwnPromise(&fixture, allocator)) == null);

    try std.testing.expectError(error.InvalidReference, fixture.relay(shortened_pos));
    try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
}
