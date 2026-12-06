//! A guaranteed settlement that outbound pressure defers (ADR-0016): where
//! it is stored, how the step retries it, and what waits while it waits.

const std = @import("std");
const glowcap = @import("glowcap");

const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;
const peer_fixture = @import("../support/peer_fixture.zig");
const pressure = @import("../support/pressure.zig");
const projection_support = @import("../support/projection.zig");

const allocateHeldProjection = pressure.allocateHeldProjection;
const installListener = pressure.installListener;
const settle = pressure.settle;
const drainFrames = pressure.drainFrames;
const expectListenerFire = projection_support.expectListenerFire;
const expectListenerRelease = projection_support.expectListenerRelease;

test "a guaranteed settlement under outbound pressure stores the value and queues its carrier once pressure clears" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();

    const projection = try allocateHeldProjection(&peer);
    try installListener(&peer, projection.answer_name, 9, .settling_only);

    peer.outbound_budget = 1;
    try settle(&peer, projection.answer_target, .{ .fulfill = .{ .bytes = try allocator.dupe(u8, "first") } });
    try std.testing.expectEqualStrings(
        "first",
        projection_support.resolution(&peer.session_state, projection.export_position).?.fulfill.bytes,
    );
    try std.testing.expectEqual(@as(usize, 1), peer.session_state.local_promises.?.deferred.items.len);
    try std.testing.expect(peer.takeOutbound() == null);
    // The deferred carrier meets the same pressure at the next step.
    try std.testing.expectError(error.OutboundBackpressure, peer.step());
    try std.testing.expectEqual(@as(usize, 1), peer.session_state.local_promises.?.deferred.items.len);

    peer.outbound_budget = std.math.maxInt(usize);
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 0), peer.session_state.local_promises.?.deferred.items.len);
    while ((try peer.step()) != .idle) {}
    try expectListenerFire(&peer, 9, "first");
    try expectListenerRelease(&peer, 9);
    try std.testing.expect(peer.takeOutbound() == null);
}

fn deferredFlag(peer: *engine.Peer, projection: session.Session.LocalPromiseProjection) bool {
    return peer.session_state.exports.purposePtr(projection.export_position).?.local_promise_answer.settlement_deferred;
}

/// Settle a listener-holding projection while outbound pressure refuses its
/// carrier, so the settlement is stored and deferred.
fn deferUnderPressure(peer: *engine.Peer, projection: session.Session.LocalPromiseProjection, listener: u64) !void {
    try installListener(peer, projection.answer_name, listener, .settling_only);
    peer.outbound_budget = 1;
    try settle(peer, projection.answer_target, .{ .fulfill = .{ .integer = 1 } });
    peer.outbound_budget = std.math.maxInt(usize);
}

fn countListenerFires(peer: *engine.Peer) !usize {
    var fires: usize = 0;
    while (peer.takeOutbound()) |value| {
        var frame = value;
        defer frame.deinit();
        const body = try codec.syrup.decodeBodyForProfile(peer.session_state.captp_version, frame.view());
        if (body == .deliver) fires += 1;
    }
    return fires;
}

test "a deferred settlement behind many projections is retried one carrier per step" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();

    var projections: [40]session.Session.LocalPromiseProjection = undefined;
    for (&projections) |*projection| projection.* = try allocateHeldProjection(&peer);
    // Neither deferred projection is first in the registry.
    try deferUnderPressure(&peer, projections[17], 9);
    try deferUnderPressure(&peer, projections[29], 10);
    const registry = peer.session_state.local_promises.?;
    try std.testing.expectEqual(@as(usize, 2), registry.deferred.items.len);
    try std.testing.expect(deferredFlag(&peer, projections[17]) and deferredFlag(&peer, projections[29]));

    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 1), registry.deferred.items.len);
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 0), registry.deferred.items.len);
    try std.testing.expect(!deferredFlag(&peer, projections[17]) and !deferredFlag(&peer, projections[29]));
    while ((try peer.step()) != .idle) {}
    try std.testing.expectEqual(@as(usize, 2), try countListenerFires(&peer));
    try session.audit.check(&peer.session_state);
}

test "the audit names a deferred list that is not the flagged projections" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();

    var projections: [3]session.Session.LocalPromiseProjection = undefined;
    for (&projections) |*projection| projection.* = try allocateHeldProjection(&peer);
    peer.session_state.deferLocalPromiseSettlement(projections[0].answer_target);
    peer.session_state.deferLocalPromiseSettlement(projections[1].answer_target);
    const listed = peer.session_state.local_promises.?.deferred.items;
    try session.audit.check(&peer.session_state);

    // A listed position whose projection is not flagged.
    listed[1] = projections[2].export_position;
    try std.testing.expectError(error.DeferredPositionNotFlagged, session.audit.check(&peer.session_state));
    // A listed position that is no projection at all.
    listed[1] = .from(peer.session_state.exports.nextPosition().int());
    try std.testing.expectError(error.DeferredPositionNotFlagged, session.audit.check(&peer.session_state));
    // A flagged position listed twice.
    listed[1] = projections[0].export_position;
    try std.testing.expectError(error.DeferredPositionRepeated, session.audit.check(&peer.session_state));
    listed[1] = projections[1].export_position;
    try session.audit.check(&peer.session_state);
}

test "a deferred settlement behind pending sends that fill the budget leaves once they encode" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();

    try pressure.deferSettlement(&peer, "first");

    // The transport writes every encoded frame whenever the step reports
    // pressure.
    var sent: usize = 0;
    var refusals: usize = 0;
    while (true) {
        const outcome = peer.step() catch |err| switch (err) {
            error.OutboundBackpressure => {
                refusals += 1;
                if (refusals > 2) return error.SessionStalled;
                sent += drainFrames(&peer);
                continue;
            },
            else => return err,
        };
        if (outcome == .idle) break;
    }
    try std.testing.expectEqual(@as(usize, 2), sent);
    try std.testing.expectEqual(@as(usize, 0), peer.session_state.local_promises.?.deferred.items.len);
    try std.testing.expect(peer.pending_send.peek() == null);
    try std.testing.expectEqual(@as(usize, 0), peer.pending_send_bytes);
    try expectListenerFire(&peer, 9, "first");
    try expectListenerRelease(&peer, 9);
    try std.testing.expect(peer.takeOutbound() == null);
}

test "a deferred settlement held back by encoded frames waits without effect until they drain" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();

    const projection = try allocateHeldProjection(&peer);
    try installListener(&peer, projection.answer_name, 9, .settling_only);
    try peer.session_state.registerImport(.from(5));

    try peer.sendBorrowed(pressure.filler(5));
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 0), peer.pending_send_bytes);
    peer.outbound_budget = peer.queuedOutboundBytes();

    try settle(&peer, projection.answer_target, .{ .fulfill = .{ .bytes = try allocator.dupe(u8, "first") } });
    try std.testing.expectEqual(@as(usize, 1), peer.session_state.local_promises.?.deferred.items.len);
    const queued = peer.queuedOutboundBytes();
    try std.testing.expectError(error.OutboundBackpressure, peer.step());
    try std.testing.expectEqual(@as(usize, 1), peer.session_state.local_promises.?.deferred.items.len);
    try std.testing.expect(peer.pending_send.peek() == null);
    try std.testing.expectEqual(queued, peer.queuedOutboundBytes());

    try std.testing.expectEqual(@as(usize, 1), drainFrames(&peer));
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 0), peer.session_state.local_promises.?.deferred.items.len);
    while ((try peer.step()) != .idle) {}
    try expectListenerFire(&peer, 9, "first");
    try expectListenerRelease(&peer, 9);
    try std.testing.expect(peer.takeOutbound() == null);
}

test "a deferred settlement waiting on pressure sends the held answer releases, then leaves once they drain" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();

    try peer.session_state.registerImport(.from(1));
    try peer.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(1) } },
        .args = &.{},
        .answer = .from(42),
    } });
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 1), drainFrames(&peer));
    const release = try peer.reserveAnswerRelease();
    peer.publishAnswerRelease(release, peer.session_state.outboundAnswerTarget(.from(42)).?);
    try std.testing.expectEqual(engine.StepOutcome.idle, try peer.step());
    try std.testing.expect(peer.holdsAnswerReleases());

    const projection = try allocateHeldProjection(&peer);
    try installListener(&peer, projection.answer_name, 9, .settling_only);
    peer.outbound_budget = 1;
    try settle(&peer, projection.answer_target, .{ .fulfill = .{ .bytes = try allocator.dupe(u8, "first") } });
    try std.testing.expectEqual(@as(usize, 1), peer.session_state.local_promises.?.deferred.items.len);

    // The retry waits on pressure, and the held releases are all that is
    // pending, so the step encodes them and the retry keeps waiting.
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expect(!peer.holdsAnswerReleases());
    try std.testing.expectError(error.OutboundBackpressure, peer.step());
    try std.testing.expectEqual(@as(usize, 1), peer.session_state.local_promises.?.deferred.items.len);
    try std.testing.expectEqual(@as(usize, 1), drainFrames(&peer));

    peer.outbound_budget = std.math.maxInt(usize);
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 0), peer.session_state.local_promises.?.deferred.items.len);
    while ((try peer.step()) != .idle) {}
    try expectListenerFire(&peer, 9, "first");
    try expectListenerRelease(&peer, 9);
    try std.testing.expect(peer.takeOutbound() == null);
}

test "an inbound frame fed while a retry waits on pressure dispatches once the pressure clears" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();

    try peer.session_state.registerImport(.from(1));
    try peer.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = .{ .import_position = .from(1) } },
        .args = &.{},
        .answer = .from(42),
    } });
    try std.testing.expectEqual(engine.StepOutcome.progress, try peer.step());
    try std.testing.expectEqual(@as(usize, 1), drainFrames(&peer));
    const resolver = peer.session_state.resolverExportForAnswer(.from(42)).?;

    try pressure.deferSettlement(&peer, "first");
    var args = [2]model.Argument{ .{ .symbol = "fulfill" }, .{ .bytes = "answer" } };
    try peer.feedOwned(try codec.syrup.encodeMessageForProfile(allocator, peer.session_state.captp_version, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(resolver.int()) },
        .args = &args,
    } }));

    var refusals: usize = 0;
    while (true) {
        const outcome = peer.step() catch |err| switch (err) {
            error.OutboundBackpressure => {
                // Every pressed step leaves the frame queued.
                try std.testing.expect(peer.pollEvent() == null);
                refusals += 1;
                if (refusals > 2) return error.SessionStalled;
                _ = drainFrames(&peer);
                continue;
            },
            else => return err,
        };
        if (outcome == .idle) break;
    }
    try std.testing.expect(refusals > 0);
    try std.testing.expectEqual(@as(usize, 0), peer.session_state.local_promises.?.deferred.items.len);
    var event = peer.pollEvent() orelse return error.InboundFrameNeverDispatched;
    event.deinit();
    try std.testing.expect(peer.pollEvent() == null);
}
