//! A home promise's settling listener holds its import row while a Node relay
//! or an application listen consumes it, and gives the row back once each
//! consumer has left, whichever leaves first or fails.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const session = glowcap.ocapn.session;

const settling_fixture = @import("settling_fixture.zig");
const Fixture = settling_fixture.Fixture;
const settled_pos = settling_fixture.settled_pos;
const shortened_pos = settling_fixture.shortened_pos;
const projection_support = @import("../../../support/projection.zig");

/// The application releases one retain on the settled promise at the home.
fn releaseSettled(fixture: *Fixture) !void {
    try fixture.homePeer().sendBorrowed(.{ .gc_export = .{ .positions = &.{settled_pos}, .deltas = &.{1} } });
}

/// What the home's drive releases of the settled promise on the wire.
fn drainReleased(fixture: *Fixture) !u64 {
    const home = fixture.homePeer();
    while ((try home.step()) != .idle) {}
    var released: u64 = 0;
    while (home.takeOutbound()) |frame_in| {
        var frame = frame_in;
        defer frame.deinit();
        const body = try codec.syrup.decodeBodyForProfile(.next, frame.view());
        if (body != .gc_export) continue;
        for (0..try body.gc_export.positions.len()) |i| {
            if (try body.gc_export.positions.at(i) == settled_pos) released += try body.gc_export.deltas.at(i);
        }
    }
    return released;
}

fn expectHeld(fixture: *Fixture, position: u64, held: bool) !void {
    const state = &fixture.homePeer().session_state;
    try std.testing.expectEqual(held, state.imports.isHeld(.from(position)));
    try session.audit.check(state);
}

const Converged = struct {
    recipient: engine.PeerHandle,
    projection: model.ExportPosition,
    answer: model.AnswerPosition,
    listener: model.ExportPosition,
};

/// A Node relay of the settled promise, and an application listen on the
/// second promise shortened onto it: one listener, two consumers.
fn convergeConsumers(fixture: *Fixture, allocator: std.mem.Allocator) !Converged {
    const home = fixture.homePeer();
    const recipient, const projection = try fixture.relay(settled_pos);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const listener = home.session_state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    const answer = (try engine.listen.listenOnFar(home, .{ .far = model.FarRef.promise(shortened_pos) })).position;
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const shortening_args = [_]model.Argument{
        .{ .symbol = "fulfill" },
        .{ .reference = .{ .near = model.NearRef.promise(settled_pos) } },
    };
    try fixture.recvDeliver(allocator, fixture.shortened_shortening.int(), &shortening_args);
    try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
    try expectHeld(fixture, settled_pos, true);
    try expectHeld(fixture, shortened_pos, false);
    return .{ .recipient = recipient, .projection = projection, .answer = answer, .listener = listener };
}

test "a relay and an application listen sharing a listener each leave first and the other is still served" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |application_first| {
        var fixture: Fixture = undefined;
        try fixture.init(allocator, if (application_first) 0x61 else 0x63);
        defer fixture.deinit();
        const home = fixture.homePeer();
        const converged = try convergeConsumers(&fixture, allocator);

        if (application_first) {
            try home.session_state.releaseOutboundAnswer(converged.answer);
            try expectHeld(&fixture, settled_pos, true);
            try std.testing.expect(home.session_state.promiseSettlingNodeClaimed(fixture.settledIncarnation()));
            try std.testing.expect(try fixture.settle(allocator, converged.listener));
            const resolution = projection_support.resolution(
                &fixture.node.peer(converged.recipient).?.session_state,
                converged.projection,
            ).?;
            try std.testing.expectEqualStrings("settled", resolution.fulfill.bytes);
        } else {
            fixture.node.peer(converged.recipient).?.closeSession();
            try expectHeld(&fixture, settled_pos, true);
            const args = [_]model.Argument{ .{ .symbol = "fulfill" }, .{ .bytes = "settled" } };
            try fixture.recvDeliver(allocator, converged.listener.int(), &args);
            var event = home.pollEvent().?;
            defer event.deinit();
            try std.testing.expectEqual(converged.answer, event.view().resolve.answer);
            try std.testing.expectEqual(session.AnswerStatus.fulfilled, home.session_state.outboundAnswer(converged.answer).?.status);
        }
        try expectHeld(&fixture, settled_pos, false);
    }
}

test "a relay's recipient closing gives the hold back and lets a held-back release leave" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, 0x65);
    defer fixture.deinit();
    const recipient, _ = try fixture.relay(settled_pos);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    const listener = fixture.homePeer().session_state.promiseSettlingListenerExport(fixture.settledIncarnation()).?;
    try releaseSettled(&fixture);
    try std.testing.expectEqual(@as(u64, 0), try drainReleased(&fixture));
    try expectHeld(&fixture, settled_pos, true);

    fixture.node.peer(recipient).?.closeSession();
    try std.testing.expectEqual(@as(u64, 1), try drainReleased(&fixture));
    try expectHeld(&fixture, settled_pos, false);
    try std.testing.expect(!fixture.homePeer().session_state.holdsImport(.from(settled_pos)));
    try std.testing.expectEqual(
        session.RetiredResolverState.pending,
        fixture.homePeer().session_state.retiredResolverState(listener).?,
    );
}

test "the home session closing while a relay consumes its listener leaks nothing" {
    var fixture: Fixture = undefined;
    try fixture.init(std.testing.allocator, 0x67);
    defer fixture.deinit();
    _ = try fixture.relay(settled_pos);
    try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
    try releaseSettled(&fixture);
    try expectHeld(&fixture, settled_pos, true);

    fixture.homePeer().closeSession();
    try session.audit.check(&fixture.homePeer().session_state);
}

test "a relay refused for memory at its claim or its adopt changes nothing and leaks nothing" {
    for ([_]bool{ false, true }) |adopts| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const allocator = failing.allocator();
        var fixture: Fixture = undefined;
        try fixture.init(allocator, if (adopts) 0x69 else 0x6b);
        defer fixture.deinit();
        const route = try fixture.node.enrollForeign(fixture.home, model.FarRef.promise(settled_pos));
        if (adopts) {
            const first, _ = try fixture.relayRoute(route.routed.id);
            try std.testing.expectEqual(@as(usize, 1), try fixture.drainHome());
            fixture.node.peer(first).?.closeSession();
        }
        const state = &fixture.homePeer().session_state;

        var refused: usize = 0;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const recipient = try fixture.node.registerPeer(.{});
            failing.fail_index = failing.alloc_index + attempt;
            const projected = fixture.node.proxyForeignPromiseFulfill(recipient, route.routed.id);
            failing.fail_index = std.math.maxInt(usize);
            if (projected) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            refused += 1;
            try expectHeld(&fixture, settled_pos, false);
            try std.testing.expectEqual(adopts, state.promiseSettlingListenerUnconsumed(.from(settled_pos)));
            try std.testing.expectEqual(adopts, state.promiseSettlingListenerClaimed(fixture.settledIncarnation()));
            try std.testing.expectEqual(@as(usize, 0), try fixture.drainHome());
        }
        try std.testing.expect(refused != 0);
        try expectHeld(&fixture, settled_pos, true);
        try std.testing.expect(state.promiseSettlingNodeClaimed(fixture.settledIncarnation()));
    }
}
