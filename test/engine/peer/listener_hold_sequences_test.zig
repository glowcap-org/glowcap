//! Sequences around a settling listener's hold: a hold given back with a
//! release owed waits for the drain while a new listen takes the row again,
//! every ending of a waiting listen gives its hold back once, and holds given
//! back between two drains leave together.

const std = @import("std");
const glowcap = @import("glowcap");

const codec = glowcap.ocapn.codec;
const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const session = glowcap.ocapn.session;
const peer_fixture = @import("../../support/peer_fixture.zig");
const fixture = @import("listener_hold_fixture.zig");

test "a hold given back with a retain owed, then a listen before the drain, sends the release once when that listen ends" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const armed = try fixture.arm(&peer);
    try fixture.releaseFive(&peer);

    // The first listen ends: its hold is given back with the retain owed and
    // queued, and no step has drained it.
    try peer.session_state.releaseOutboundAnswer(armed.answer);
    try std.testing.expect(peer.session_state.hasImportRelease());
    try std.testing.expect(!peer.session_state.imports.isHeld(.from(5)));
    try session.audit.check(&peer.session_state);

    // A second listen adopts the armed listener and takes the row again.
    const again = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
    try std.testing.expect(peer.session_state.imports.isHeld(.from(5)));
    try session.audit.check(&peer.session_state);

    // The drain finds the row held, so the owed release stays with the table.
    try std.testing.expectEqual(fixture.Sent{}, try fixture.drainCounting(&peer));
    try std.testing.expect(!peer.session_state.hasImportRelease());
    try std.testing.expect(peer.session_state.holdsImport(.from(5)));
    try session.audit.check(&peer.session_state);

    // The second listen ends: the one release leaves with the owed count.
    try peer.session_state.releaseOutboundAnswer(again);
    try fixture.expectFiveReleased(&peer, 1);
    try session.audit.check(&peer.session_state);
}

/// What the partner does to a listener while its consumer waits.
const Ending = enum { fulfill, broke, called_twice, mention_released };

fn endWaitingListen(ending: Ending) !void {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const armed = try fixture.arm(&peer);
    try fixture.releaseFive(&peer);
    const state = &peer.session_state;

    switch (ending) {
        .fulfill, .broke, .called_twice => {
            const value: model.Argument = .{ .integer = 17 };
            try fixture.callBackAs(&peer, armed.listener, if (ending == .broke) "break" else "fulfill", value);
            var event = peer.pollEvent().?;
            defer event.deinit();
            try std.testing.expectEqual(armed.answer, event.view().resolve.answer);
            const status: session.AnswerStatus = if (ending == .broke) .broken else .fulfilled;
            try std.testing.expectEqual(status, state.outboundAnswer(armed.answer).?.status);
            try std.testing.expect(!state.imports.isHeld(.from(5)));
            try std.testing.expect(state.hasImportRelease());
            if (ending == .called_twice) {
                // The listener spent its one callback: a second one is a
                // protocol violation that ends the session and surfaces no
                // second outcome.
                try std.testing.expectError(error.UnexpectedMessage, fixture.callBack(&peer, armed.listener, value));
                try std.testing.expect(peer.pollEvent() == null);
                try std.testing.expect(peer.sessionIsClosed());
            } else try fixture.expectFiveReleased(&peer, 1);
        },
        .mention_released => {
            // The partner gives up its mention of the listener. Our own
            // retain on the export keeps it serving, so the consumer still
            // waits on its hold until the application gives the listen up.
            var release = try codec.syrup.encodeMessageForProfile(std.testing.allocator, .next, .{ .gc_export = .{
                .positions = &.{armed.listener.int()},
                .deltas = &.{1},
            } });
            defer release.deinit();
            try peer.recvBorrowed(release.view());
            // The release surfaces as the partner's gc event, and no outcome.
            while (peer.pollEvent()) |event_in| {
                var event = event_in;
                defer event.deinit();
                try std.testing.expect(std.meta.activeTag(event.view().*) != .resolve);
            }
            try std.testing.expectEqual(session.AnswerStatus.pending, state.outboundAnswer(armed.answer).?.status);
            try std.testing.expect(state.imports.isHeld(.from(5)));
            try session.audit.check(state);
            try state.releaseOutboundAnswer(armed.answer);
            try std.testing.expect(!state.imports.isHeld(.from(5)));
            try fixture.expectFiveReleased(&peer, 1);
        },
    }
    try session.audit.check(state);
}

test "a waiting listen ends once on the partner's fulfill, break, second callback, or release of the listener" {
    for (std.enums.values(Ending)) |ending| try endWaitingListen(ending);
}

test "holds given back between two drains all leave in one pass" {
    // Promises 5, 6 and 7 are each listened on, released once by the
    // application, and the listen given up: three holds wait in the outbox.
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const positions = [_]u64{ 5, 6, 7 };
    var answers: [positions.len]model.AnswerPosition = undefined;
    for (positions, &answers) |position, *answer| {
        _ = try fixture.importPromise(&peer, position);
        answer.* = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(position) })).position;
        try fixture.drainOutbound(&peer);
    }
    for (positions, answers) |position, answer| {
        try peer.sendBorrowed(.{ .gc_export = .{ .positions = &.{position}, .deltas = &.{1} } });
        try peer.session_state.releaseOutboundAnswer(answer);
        try session.audit.check(&peer.session_state);
    }
    try std.testing.expect(peer.session_state.hasImportRelease());

    // One drive empties the outbox, one release per row.
    var released: [positions.len]u64 = @splat(0);
    while ((try peer.step()) != .idle) {}
    try std.testing.expect(!peer.session_state.hasImportRelease());
    while (peer.takeOutbound()) |frame_in| {
        var frame = frame_in;
        defer frame.deinit();
        const body = try codec.syrup.decodeBodyForProfile(.next, frame.view());
        for (0..try body.gc_export.positions.len()) |i| {
            const position = try body.gc_export.positions.at(i);
            released[position - 5] += try body.gc_export.deltas.at(i);
        }
    }
    try std.testing.expectEqualSlices(u64, &.{ 1, 1, 1 }, &released);
    for (positions) |position| try std.testing.expect(!peer.session_state.holdsImport(.from(position)));
    try session.audit.check(&peer.session_state);
}
