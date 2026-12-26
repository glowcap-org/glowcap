//! Queued arguments remain capability roots throughout a multi-call drain.
const std = @import("std");
const glowcap = @import("glowcap");
const fixture = @import("../../support/peer_fixture.zig");
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const model = glowcap.ocapn.model;

fn receive(peer: *engine.Peer, message: model.Message) !void {
    var frame = try codec.dispatch.encodeMessageForProfile(peer.session_state.codec, peer.allocator, peer.session_state.captp_version, message);
    defer frame.deinit();
    try peer.recvBorrowed(frame.view());
}

const pump = fixture.pump;

fn discardOutbound(peer: *engine.Peer) void {
    while (peer.takeOutbound()) |value| {
        var frame = value;
        frame.deinit();
    }
}

test "forwarding an earlier queued call preserves a later call's local promise argument" {
    inline for (.{ model.CodecId.syrup, model.CodecId.capnp }) |codec_id| {
        inline for (.{ model.CaptpVersion.next, model.CaptpVersion.v1_0 }) |profile| {
            var peer = fixture.openPeerWith(std.testing.allocator, .{ .captp_version = profile });
            defer peer.deinit();
            peer.session_state.codec = codec_id;
            const projection = try peer.session_state.allocateLocalPromiseProjection();
            try peer.session_state.installInboundAnswer(.from(42));
            try peer.session_state.registerImport(.from(9));

            // Give the partner one real wire mention before it sends P back
            // as an argument. No test-only retain substitutes for publication.
            try peer.sendBorrowed(.{ .deliver = .{
                .target = .{ .far = model.FarRef.object(9) },
                .args = &.{.{ .reference = .{ .near = model.NearRef.promise(projection.export_position.int()) } }},
            } });
            try pump(&peer);
            discardOutbound(&peer);

            try receive(&peer, .{ .deliver = .{
                .target = .{ .promise = .{ .answer_position = .from(42) } },
                .args = &.{ .{ .string = "first" }, .{ .reference = .{ .near = model.NearRef.object(88) } } },
            } });
            try receive(&peer, .{ .deliver = .{
                .target = .{ .promise = .{ .answer_position = .from(42) } },
                .args = &.{ .{ .string = "second" }, .{ .reference = .{ .far = model.FarRef.promise(projection.export_position.int()) } } },
            } });
            try peer.sendAnswerResolutionCopying(projection.answer_name, .{ .fulfill = .{ .bytes = "settled" } });
            try pump(&peer);
            discardOutbound(&peer);
            try receive(&peer, .{ .gc_export = .{
                .positions = &.{projection.export_position.int()},
                .deltas = &.{1},
            } });
            // The second queued call now owns P's only reachable reference.
            try std.testing.expect(peer.session_state.hasExport(projection.export_position));
            try std.testing.expectEqual(@as(u64, 1), peer.session_state.importRefcount(.from(88)));

            try peer.sendAnswerResolutionCopying(.fromWire(.from(42)), .{ .fulfill = .{
                .reference = .{ .far = model.FarRef.object(9) },
            } });
            // Releasing the first call's import triggers collection inside
            // this drain, before the second call has reached outbound admission.
            try pump(&peer);
            var calls: usize = 0;
            while (peer.takeOutbound()) |value| {
                var frame = value;
                defer frame.deinit();
                const body = try codec.dispatch.decodeBodyForProfile(codec_id, profile, frame.view());
                if (body != .deliver) continue;
                try std.testing.expectEqual(@as(u64, 9), body.deliver.target.near.export_position.int());
                try std.testing.expectEqualStrings(if (calls == 0) "first" else "second", (try body.deliver.args.at(0)).string);
                if (calls == 1) {
                    const argument = try body.deliver.args.at(1);
                    try std.testing.expect(argument.reference == .far);
                    try std.testing.expectEqual(projection.export_position, argument.reference.far.import_position.reinterpret(model.ExportPosition));
                }
                calls += 1;
            }
            try std.testing.expectEqual(@as(usize, 2), calls);
            try std.testing.expectEqual(@as(u64, 0), peer.session_state.importRefcount(.from(88)));
            try std.testing.expect(peer.session_state.inboundAnswerNamed(projection.answer_name) != null);

            // Forwarding transferred P into a new wire mention. Returning it
            // must reclaim the projection once the drained calls are gone.
            try receive(&peer, .{ .gc_export = .{
                .positions = &.{projection.export_position.int()},
                .deltas = &.{1},
            } });
            peer.session_state.collectLocalPromiseProjectionsNow();
            try std.testing.expect(!peer.session_state.hasExport(projection.export_position));
            try std.testing.expect(peer.session_state.inboundAnswerNamed(projection.answer_name) == null);
        }
    }
}

test "a waiting event holds the local promise its argument names" {
    inline for (.{ model.CaptpVersion.next, model.CaptpVersion.v1_0 }) |profile| {
        var peer = fixture.openPeerWith(std.testing.allocator, .{ .captp_version = profile });
        defer peer.deinit();
        const state = &peer.session_state;
        const projection = try state.allocateLocalPromiseProjection();
        try state.registerImport(.from(9));
        try state.registerExport(.from(50));
        try peer.sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(9) },
            .args = &.{.{ .reference = .{ .near = model.NearRef.promise(projection.export_position.int()) } }},
        } });
        try pump(&peer);
        discardOutbound(&peer);

        // The partner passes P back, then settles and returns every mention
        // before the application reads the call.
        try receive(&peer, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(50) },
            .args = &.{.{ .reference = .{ .far = model.FarRef.promise(projection.export_position.int()) } }},
        } });
        try peer.sendAnswerResolutionCopying(projection.answer_name, .{ .fulfill = .{ .bytes = "settled" } });
        try pump(&peer);
        discardOutbound(&peer);
        try receive(&peer, .{ .gc_export = .{
            .positions = &.{projection.export_position.int()},
            .deltas = &.{1},
        } });
        state.collectLocalPromiseProjectionsNow();
        // Collected here, the position would be the next one minted, and the
        // waiting call would name that export instead.
        try std.testing.expect(state.hasExport(projection.export_position));

        var event = peer.pollEvent().?;
        event.deinit();
        state.collectLocalPromiseProjectionsNow();
        try std.testing.expect(!state.hasExport(projection.export_position));

        // A hold taken before a row was minted is no hold on that row.
        const before = state.store_stamp_counter;
        const later = try state.allocateLocalPromiseProjection();
        const Custody = @TypeOf(state.*).LocalCustody;
        try std.testing.expect(!Custody.update(state, later.export_position, before, .release));
        try std.testing.expect(Custody.update(state, later.export_position, state.store_stamp_counter, .retain));
        try std.testing.expect(Custody.update(state, later.export_position, state.store_stamp_counter, .release));
        state.abandonLocalPromiseProjection(later.export_position);
    }
}

/// Share a fresh local promise with the partner, as one argument of a call.
fn sharedProjection(peer: *engine.Peer) !@TypeOf(peer.session_state).LocalPromiseProjection {
    const projection = try peer.session_state.allocateLocalPromiseProjection();
    try peer.session_state.registerImport(.from(9));
    try peer.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = model.FarRef.object(9) },
        .args = &.{.{ .reference = .{ .near = model.NearRef.promise(projection.export_position.int()) } }},
    } });
    try pump(peer);
    discardOutbound(peer);
    return projection;
}

/// The partner settles the promise and returns its one mention of it.
fn settleAndReturn(peer: *engine.Peer, projection: anytype) !void {
    try peer.sendAnswerResolutionCopying(projection.answer_name, .{ .fulfill = .{ .bytes = "settled" } });
    try pump(peer);
    discardOutbound(peer);
    try receive(peer, .{ .gc_export = .{
        .positions = &.{projection.export_position.int()},
        .deltas = &.{1},
    } });
    peer.session_state.collectLocalPromiseProjectionsNow();
}

test "waiting events hold each nested promise occurrence until that event leaves" {
    inline for (.{ model.CodecId.syrup, model.CodecId.capnp }) |codec_id| {
        var peer = fixture.openPeerWith(std.testing.allocator, .{ .captp_version = .next });
        defer peer.deinit();
        const state = &peer.session_state;
        state.codec = codec_id;
        const projection = try sharedProjection(&peer);
        const position = projection.export_position;
        try state.registerExport(.from(50));
        const ref: model.Argument = .{ .reference = .{ .far = model.FarRef.promise(position.int()) } };
        // Cap'n Proto packs the integers. The second occurrence still counts.
        const mixed = [_]model.Argument{ ref, .{ .list = &.{ .{ .integer = 1 }, .{ .integer = 2 } } }, ref };
        for ([_][]const model.Argument{ mixed[0..2], &mixed }) |items| try receive(&peer, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(50) },
            .args = &.{.{ .list = items }},
        } });
        try settleAndReturn(&peer, projection);
        try std.testing.expectEqual(3, state.exports.purpose(position).?.local_promise_answer.outside_owners);
        var single = peer.pollEvent().?;
        var repeated = peer.pollEvent().?;
        repeated.deinit();
        try std.testing.expectEqual(1, state.exports.purpose(position).?.local_promise_answer.outside_owners);
        single.deinit();
        state.collectLocalPromiseProjectionsNow();
        try std.testing.expect(!state.hasExport(position));
    }
}

test "a waiting reply holds the local promise its value names" {
    inline for (.{ model.CaptpVersion.next, model.CaptpVersion.v1_0 }) |profile| {
        var peer = fixture.openPeerWith(std.testing.allocator, .{ .captp_version = profile });
        defer peer.deinit();
        const state = &peer.session_state;
        const projection = try sharedProjection(&peer);
        const answer = model.AnswerPosition.from(7);
        try state.registerExport(.from(41));
        try state.installOutboundAnswer(answer);
        state.installOutboundResolver(answer, .from(41));

        try receive(&peer, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(41) },
            .args = &.{ .{ .symbol = "fulfill" }, .{ .reference = .{ .far = model.FarRef.promise(projection.export_position.int()) } } },
        } });
        try settleAndReturn(&peer, projection);
        try std.testing.expect(state.hasExport(projection.export_position));

        var event = peer.pollEvent().?;
        try std.testing.expectEqual(engine.EventKind.resolve, event.kind());
        event.deinit();
        state.collectLocalPromiseProjectionsNow();
        try std.testing.expect(!state.hasExport(projection.export_position));
    }
}

test "an event holding a local promise may be dropped after its session is gone" {
    var peer = fixture.openPeerWith(std.testing.allocator, .{});
    var peer_live = true;
    defer if (peer_live) peer.deinit();
    const projection = try sharedProjection(&peer);
    try peer.session_state.registerExport(.from(50));
    try receive(&peer, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(50) },
        .args = &.{.{ .reference = .{ .far = model.FarRef.promise(projection.export_position.int()) } }},
    } });

    var event = peer.pollEvent().?;
    peer.deinit();
    peer_live = false;
    event.deinit();
}
