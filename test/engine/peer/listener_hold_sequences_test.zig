//! Sequences around a settling listener's hold: a hold given back with a
//! release owed waits for the drain while a new listen takes the row again,
//! every ending of a waiting listen gives its hold back once, holds given
//! back between two drains leave together, and a listen that ended lets the
//! next listen send its own.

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

/// How a listen on promise 5 ends while the application keeps the promise.
const Ended = enum { callback, node_callback, mention_released, late_callback };

/// Release the partner's mention of `listener`.
fn releaseMention(peer: *engine.Peer, listener: model.ExportPosition) !void {
    var release = try codec.syrup.encodeMessageForProfile(std.testing.allocator, .next, .{ .gc_export = .{
        .positions = &.{listener.int()},
        .deltas = &.{1},
    } });
    defer release.deinit();
    try peer.recvBorrowed(release.view());
}

fn listenAgainAfter(ended: Ended) !void {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const state = &peer.session_state;
    if (ended == .node_callback) {
        _ = try fixture.importPromise(&peer, 5);
        try fixture.callBack(&peer, try fixture.nodeListen(&peer), .{ .integer = 17 });
    } else {
        const armed = try fixture.arm(&peer);
        // Given up, the listener stays armed with no consumer until the
        // partner releases it or spends its callback.
        if (ended != .callback) try state.releaseOutboundAnswer(armed.answer);
        switch (ended) {
            .callback, .late_callback => try fixture.callBack(&peer, armed.listener, .{ .integer = 17 }),
            .mention_released => try releaseMention(&peer, armed.listener),
            .node_callback => unreachable,
        }
    }
    while (peer.pollEvent()) |event_in| {
        var event = event_in;
        event.deinit();
    }
    const five = state.shorteningIncarnationForImport(.from(5)).?;
    try std.testing.expect(state.holdsImport(.from(5)));
    try std.testing.expect(state.promiseSettlingListenerExport(five) == null);
    try session.audit.check(state);

    // The ended listen is no longer live, so a new listen sends its own.
    const again = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
    try std.testing.expectEqual(fixture.Sent{ .settling_listens = 1 }, try fixture.drainCounting(&peer));
    const listener = state.resolverExportForAnswer(again).?;
    try std.testing.expectEqual(listener, state.promiseSettlingListenerExport(five).?);
    try session.audit.check(state);

    try fixture.callBack(&peer, listener, .{ .integer = 18 });
    var event = peer.pollEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(again, event.view().resolve.answer);
    try session.audit.check(state);
}

test "a listen ended by any callback or the partner's release of its listener lets the next listen send its own" {
    for (std.enums.values(Ended)) |ended| try listenAgainAfter(ended);
}

test "a listen after a shortening ended the source's listener sends one listen to the target" {
    for ([_]bool{ false, true }) |consumed| {
        var peer = peer_fixture.openPeer(std.testing.allocator);
        defer peer.deinit();
        const state = &peer.session_state;
        const shortening = try fixture.importPromise(&peer, 5);
        const first = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
        const listener = state.resolverExportForAnswer(first).?;
        try fixture.drainOutbound(&peer);
        // Given up first, the shortening discards the listener. Consumed, the
        // listener moves to promise 6 and its callback ends it there.
        if (!consumed) try state.releaseOutboundAnswer(first);

        try fixture.shortenToSix(&peer, shortening);
        try std.testing.expectEqual(fixture.Sent{ .settling_listens = @intFromBool(consumed) }, try fixture.drainCounting(&peer));
        if (consumed) {
            try fixture.callBack(&peer, listener, .{ .integer = 17 });
            var event = peer.pollEvent().?;
            defer event.deinit();
            try std.testing.expectEqual(first, event.view().resolve.answer);
        }
        try std.testing.expect(state.holdsImport(.from(5)));
        // The shortening ended the listen sent to 5, whose entry no longer
        // records it.
        const settling = @backingInt(model.ListenMode.settling_only);
        try std.testing.expectEqual(@as(u2, 0), state.findImportedPromise(.from(5)).?.sent_listen_modes & settling);
        try session.audit.check(state);

        // The application still holds promise 5, and its listen goes to 6.
        const again = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
        try std.testing.expectEqual(fixture.Sent{ .settling_listens = 1 }, try fixture.drainCounting(&peer));
        const six = state.shorteningIncarnationForImport(.from(6)).?;
        try std.testing.expectEqual(state.resolverExportForAnswer(again).?, state.promiseSettlingListenerExport(six).?);
        try session.audit.check(state);
    }
}

test "a listener moved onto a promise that already shortened follows it to the end of the chain" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const state = &peer.session_state;
    const five_shortening = try fixture.importPromise(&peer, 5);
    const six_shortening = try fixture.importPromise(&peer, 6);
    _ = try fixture.importPromise(&peer, 7);

    // The partner first shortens 6 to 7, then shortens 5 to 6.
    try fixture.callBack(&peer, six_shortening, .{ .reference = .{ .near = model.NearRef.promise(7) } });
    try fixture.drainOutbound(&peer);
    const first = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
    const listener = state.resolverExportForAnswer(first).?;
    try fixture.drainOutbound(&peer);
    try fixture.shortenToSix(&peer, five_shortening);

    // The one listen the move sends names promise 7, where a listen on 5
    // or 6 is addressed from now on.
    var frame = try fixture.takeOnlyFrame(&peer);
    defer frame.deinit();
    const body = try codec.syrup.decodeBodyForProfile(.next, frame.view());
    try std.testing.expectEqual(@as(u64, 7), body.listen.target.near.export_position.int());
    const seven = state.shorteningIncarnationForImport(.from(7)).?;
    try std.testing.expectEqual(listener, state.promiseSettlingListenerExport(seven).?);
    try session.audit.check(state);

    // A second listen on 5 finds that listener waiting, as it would on a
    // promise that never shortened, and sends nothing.
    try std.testing.expectError(error.UnexpectedMessage, engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) }));
    try std.testing.expectEqual(fixture.Sent{}, try fixture.drainCounting(&peer));
    try session.audit.check(state);

    try fixture.callBack(&peer, listener, .{ .integer = 17 });
    var event = peer.pollEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(first, event.view().resolve.answer);
    try std.testing.expect(!state.imports.isHeld(.from(7)));
    try session.audit.check(state);
}
