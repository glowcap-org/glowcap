//! A settling listener's consumer holds its promise's import row: the
//! application's release of the promise stays off the wire while a listen
//! waits, so the partner cannot reuse the position under it. A listener with
//! no consumer holds nothing, stays armed while its row lives, and is cut
//! from the row when the row retires.

const std = @import("std");
const glowcap = @import("glowcap");
const foundation = glowcap.foundation;

const codec = glowcap.ocapn.codec;
const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const session = glowcap.ocapn.session;
const peer_fixture = @import("../../support/peer_fixture.zig");
const fixture = @import("listener_hold_fixture.zig");
const drainOutbound = fixture.drainOutbound;
const arm = fixture.arm;
const releaseFive = fixture.releaseFive;
const expectFiveReleased = fixture.expectFiveReleased;
const sendReleaseFive = fixture.sendReleaseFive;
const callBack = fixture.callBack;
const takeOnlyFrame = fixture.takeOnlyFrame;
const Sent = fixture.Sent;
const drainCounting = fixture.drainCounting;
const importPromise = fixture.importPromise;
const shortenToSix = fixture.shortenToSix;
const nodeListen = fixture.nodeListen;

test "a listen given up on a released promise lets the release leave, and the position serves a new promise" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |release_first| {
        var peer = peer_fixture.openPeer(allocator);
        defer peer.deinit();
        const armed = try arm(&peer);

        if (release_first) {
            try releaseFive(&peer);
            try peer.session_state.releaseOutboundAnswer(armed.answer);
        } else {
            try peer.session_state.releaseOutboundAnswer(armed.answer);
            try sendReleaseFive(&peer);
        }
        try expectFiveReleased(&peer, 1);
        try session.audit.check(&peer.session_state);

        // The partner mints a new promise at position 5: its own entry, and a
        // listen on it claims and sends.
        try peer.session_state.registerImport(.from(5));
        try engine.listen.ensureShorteningListener(&peer, .from(5));
        try drainOutbound(&peer);
        try std.testing.expect(peer.session_state.shorteningIncarnationForImport(.from(5)).?.row_id != armed.row_id);
        const again = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
        var listen = try takeOnlyFrame(&peer);
        defer listen.deinit();
        try std.testing.expect((try codec.syrup.decodeBodyForProfile(.next, listen.view())) == .listen);
        try std.testing.expect(peer.session_state.resolverExportForAnswer(again).? != armed.listener);
        try session.audit.check(&peer.session_state);
    }
}

test "a listen given up on a promise the application keeps leaves its listener armed for the next listen" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();
    const armed = try arm(&peer);

    try peer.session_state.releaseOutboundAnswer(armed.answer);
    try std.testing.expectEqual(Sent{}, try drainCounting(&peer));
    try std.testing.expect(!peer.session_state.imports.isHeld(.from(5)));
    try session.audit.check(&peer.session_state);

    // The second listen adopts the armed listener: no second `op:listen`.
    const again = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
    try std.testing.expectEqual(Sent{}, try drainCounting(&peer));
    try std.testing.expectEqual(armed.listener, peer.session_state.resolverExportForAnswer(again).?);
    try std.testing.expect(peer.session_state.imports.isHeld(.from(5)));
    try session.audit.check(&peer.session_state);

    // The partner's one callback settles the second listen.
    try callBack(&peer, armed.listener, .{ .integer = 17 });
    var event = peer.pollEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(again, event.view().resolve.answer);
    try std.testing.expect(!peer.session_state.imports.isHeld(.from(5)));
    try std.testing.expectEqual(armed.row_id, peer.session_state.shorteningIncarnationForImport(.from(5)).?.row_id);
    try session.audit.check(&peer.session_state);
}

test "a promise released with its listener unconsumed is a new promise when mentioned again" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();
    const armed = try arm(&peer);
    try peer.session_state.releaseOutboundAnswer(armed.answer);

    // No consumer holds the row, so the release retires it as it records,
    // before any drain, and cuts the armed listener from it.
    try sendReleaseFive(&peer);
    try std.testing.expect(!peer.session_state.holdsImport(.from(5)));
    try std.testing.expect(peer.session_state.findImportedPromise(.from(5)) == null);
    try std.testing.expectEqual(session.RetiredResolverState.pending, peer.session_state.retiredResolverState(armed.listener).?);

    // The partner mentions promise 5 again: a new row with its own entry,
    // and a listen on it sends its own `op:listen`.
    try peer.session_state.registerImport(.from(5));
    try engine.listen.ensureShorteningListener(&peer, .from(5));
    const row_id = peer.session_state.shorteningIncarnationForImport(.from(5)).?.row_id;
    try std.testing.expect(row_id != armed.row_id);
    const again = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
    const listener = peer.session_state.resolverExportForAnswer(again).?;
    try std.testing.expect(listener != armed.listener);
    try std.testing.expectEqual(Sent{ .settling_listens = 1, .five_released = 1 }, try drainCounting(&peer));
    try session.audit.check(&peer.session_state);

    // The first listener's late callback is consumed and changes nothing.
    try callBack(&peer, armed.listener, .{ .integer = 16 });
    try std.testing.expect(peer.pollEvent() == null);
    try std.testing.expectEqual(listener, peer.session_state.promiseSettlingListenerExport(.{ .position = .from(5), .row_id = row_id }).?);
    try std.testing.expectEqual(session.AnswerStatus.pending, peer.session_state.outboundAnswer(again).?.status);
    try session.audit.check(&peer.session_state);

    try callBack(&peer, listener, .{ .integer = 17 });
    var event = peer.pollEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(again, event.view().resolve.answer);
    try session.audit.check(&peer.session_state);
}

test "a late callback to a listener given up with its promise is consumed and releases what it brought" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();
    const armed = try arm(&peer);
    try peer.session_state.releaseOutboundAnswer(armed.answer);
    try sendReleaseFive(&peer);
    try expectFiveReleased(&peer, 1);
    try std.testing.expectEqual(session.RetiredResolverState.pending, peer.session_state.retiredResolverState(armed.listener).?);

    try callBack(&peer, armed.listener, .{ .reference = .{ .near = model.NearRef.object(77) } });
    try std.testing.expect(peer.pollEvent() == null);
    try std.testing.expectEqual(session.RetiredResolverState.complete, peer.session_state.retiredResolverState(armed.listener).?);
    var release = try takeOnlyFrame(&peer);
    defer release.deinit();
    const body = try codec.syrup.decodeBodyForProfile(.next, release.view());
    try std.testing.expectEqual(@as(u64, 77), try body.gc_export.positions.at(0));
    try std.testing.expectEqual(@as(u64, 1), try body.gc_export.deltas.at(0));
    try std.testing.expect(!peer.session_state.holdsImport(.from(77)));
    try std.testing.expect(!peer.session_state.holdsImport(.from(5)));
    try std.testing.expect(peer.session_state.findImportedPromise(.from(5)) == null);
    try session.audit.check(&peer.session_state);
}

test "a listener concluded by its callback sends the held-back release with the full count" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();
    const armed = try arm(&peer);

    // The application keeps the listen and releases the promise: the row
    // stays and nothing leaves.
    try releaseFive(&peer);
    try peer.session_state.registerImport(.from(5));
    try releaseFive(&peer);
    try std.testing.expectEqual(armed.row_id, peer.session_state.shorteningIncarnationForImport(.from(5)).?.row_id);
    try session.audit.check(&peer.session_state);

    var callback = try codec.syrup.encodeMessageForProfile(allocator, .next, .{ .deliver = .{
        .target = .{ .far = model.FarRef.object(armed.listener.int()) },
        .args = &.{ .{ .symbol = "fulfill" }, .{ .integer = 17 } },
    } });
    defer callback.deinit();
    try peer.recvBorrowed(callback.view());
    var event = peer.pollEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(armed.answer, event.view().resolve.answer);
    try std.testing.expectEqual(session.AnswerStatus.fulfilled, peer.session_state.outboundAnswer(armed.answer).?.status);

    try expectFiveReleased(&peer, 2);
    try session.audit.check(&peer.session_state);
}

test "a listener concluded by the partner's release or the consumer's abandon lets the release leave" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |abandon| {
        var peer = peer_fixture.openPeer(allocator);
        defer peer.deinit();
        try peer.session_state.registerImport(.from(5));
        try engine.listen.ensureShorteningListener(&peer, .from(5));
        try drainOutbound(&peer);

        if (abandon) {
            // A Node consumer whose listen never left, withdrawn as the Node
            // gives back a home listener that never fired.
            const listener = try peer.session_state.allocateExport();
            try std.testing.expect(try peer.session_state.claimPromiseSettlingListener(.from(5), listener, null));
            try releaseFive(&peer);
            peer.session_state.abandonPromiseSettlingListener(.from(5));
            peer.session_state.releaseUnsharedExport(listener);
        } else {
            // The application gives the listen up but keeps the promise, so
            // the listener stays armed, holding nothing, until the partner
            // drops it.
            const answer = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
            const listener = peer.session_state.resolverExportForAnswer(answer).?;
            try drainOutbound(&peer);
            try peer.session_state.releaseOutboundAnswer(answer);
            try std.testing.expect((try peer.step()) == .idle);
            try std.testing.expect(peer.takeOutbound() == null);
            try std.testing.expect(!peer.session_state.imports.isHeld(.from(5)));
            try std.testing.expect(peer.session_state.promiseSettlingListenerUnconsumed(.from(5)));

            var release_listener = try codec.syrup.encodeMessageForProfile(allocator, .next, .{ .gc_export = .{
                .positions = &.{listener.int()},
                .deltas = &.{1},
            } });
            defer release_listener.deinit();
            try peer.recvBorrowed(release_listener.view());
            var gc_event = peer.pollEvent().?;
            gc_event.deinit();
            try std.testing.expect(peer.session_state.exportSlot(listener) == null);
            try std.testing.expect(!peer.session_state.promiseSettlingListenerUnconsumed(.from(5)));
            try sendReleaseFive(&peer);
        }
        try expectFiveReleased(&peer, 1);
        try session.audit.check(&peer.session_state);
    }
}

test "session close with a listen waiting and a held-back release leaks nothing" {
    const allocator = std.testing.allocator;
    var peer = peer_fixture.openPeer(allocator);
    defer peer.deinit();
    _ = try arm(&peer);
    try releaseFive(&peer);

    try session.audit.check(&peer.session_state);
    peer.closeSession();
    try session.audit.check(&peer.session_state);
}

test "a Node consumer's callback lets a held-back release leave" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    _ = try importPromise(&peer, 5);
    const listener = try nodeListen(&peer);
    try releaseFive(&peer);

    try callBack(&peer, listener, .{ .integer = 17 });
    while (peer.pollEvent()) |event_in| {
        var event = event_in;
        event.deinit();
    }
    try expectFiveReleased(&peer, 1);
    try session.audit.check(&peer.session_state);
}

test "a shortening move lets the source's held-back release leave, converging or not" {
    for ([_]bool{ false, true }) |converges| {
        var peer = peer_fixture.openPeer(std.testing.allocator);
        defer peer.deinit();
        const shortening = try importPromise(&peer, 5);
        _ = try importPromise(&peer, 6);
        const answer = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
        const listener = peer.session_state.resolverExportForAnswer(answer).?;
        const six = if (converges) (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(6) })).position else null;
        try drainOutbound(&peer);
        try releaseFive(&peer);

        try shortenToSix(&peer, shortening);
        const sent = try drainCounting(&peer);
        try std.testing.expectEqual(@as(u64, 1), sent.five_released);
        try std.testing.expectEqual(@as(usize, @intFromBool(!converges)), sent.settling_listens);
        try std.testing.expect(!peer.session_state.holdsImport(.from(5)));
        try std.testing.expect(peer.session_state.imports.isHeld(.from(6)));
        try session.audit.check(&peer.session_state);

        // One callback on promise 6's listener settles every consumer.
        const six_listener = if (six) |position| peer.session_state.resolverExportForAnswer(position).? else listener;
        try callBack(&peer, six_listener, .{ .integer = 17 });
        var event = peer.pollEvent().?;
        defer event.deinit();
        try std.testing.expect(!peer.session_state.imports.isHeld(.from(6)));
        try session.audit.check(&peer.session_state);
    }
}

test "a shortening move abandoned after its target hold was prepared leaks nothing" {
    // The Node consumer has no Node to move with it, so the prepared move is
    // abandoned after `prepareSettlingMove` took the target's hold.
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const shortening = try importPromise(&peer, 5);
    _ = try importPromise(&peer, 6);
    _ = try nodeListen(&peer);
    try releaseFive(&peer);

    try std.testing.expectError(error.UnexpectedMessage, shortenToSix(&peer, shortening));
    try std.testing.expect(!peer.session_state.imports.isHeld(.from(6)));
    try session.audit.check(&peer.session_state);
}

test "a listen that fails at any allocation leaves no hold, listener or answer" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var peer = peer_fixture.openPeer(failing.allocator());
    defer peer.deinit();
    defer failing.fail_index = std.math.maxInt(usize);
    for ([_]bool{ false, true }) |adopts| {
        if (adopts) {
            // An armed listener with no consumer: the next listen adopts it.
            const answer = (try engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) })).position;
            try drainOutbound(&peer);
            try peer.session_state.releaseOutboundAnswer(answer);
        } else _ = try importPromise(&peer, 5);
        const answers = peer.session_state.outbound_answers.len();
        var offset: usize = 0;
        while (true) : (offset += 1) {
            failing.fail_index = failing.alloc_index + offset;
            const listened = engine.listen.listenOnFar(&peer, .{ .far = model.FarRef.promise(5) });
            failing.fail_index = std.math.maxInt(usize);
            if (listened) |target| {
                try drainOutbound(&peer);
                try std.testing.expect(peer.session_state.imports.isHeld(.from(5)));
                try peer.session_state.releaseOutboundAnswer(target.position);
                break;
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(!peer.session_state.imports.isHeld(.from(5)));
            try std.testing.expectEqual(adopts, peer.session_state.promiseSettlingListenerUnconsumed(.from(5)));
            try std.testing.expectEqual(answers, peer.session_state.outbound_answers.len());
            try session.audit.check(&peer.session_state);
        }
        try std.testing.expect(offset != 0);
    }
}

test "session close with a hold given back and its release still queued leaks nothing" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const armed = try arm(&peer);
    try releaseFive(&peer);
    try peer.session_state.releaseOutboundAnswer(armed.answer);
    try session.audit.check(&peer.session_state);
    peer.closeSession();
    try session.audit.check(&peer.session_state);
}

test "a mention and a Host handle taken while only the listen holds the row outlive the listen" {
    var peer = peer_fixture.openPeer(std.testing.allocator);
    defer peer.deinit();
    const armed = try arm(&peer);
    try releaseFive(&peer);
    try peer.session_state.registerImport(.from(5));
    try std.testing.expect(!try peer.session_state.noteHostCapability(.from(5), 1));
    try session.audit.check(&peer.session_state);

    // The listen is given up: the release held back leaves alone, and the
    // handle's retain keeps the row.
    try peer.session_state.releaseOutboundAnswer(armed.answer);
    try std.testing.expectEqual(Sent{ .five_released = 1 }, try drainCounting(&peer));
    try std.testing.expectEqual(@as(u64, 1), peer.session_state.imports.count(.from(5)));
    try std.testing.expectEqual(armed.row_id, peer.session_state.shorteningIncarnationForImport(.from(5)).?.row_id);
    try session.audit.check(&peer.session_state);

    // The handle's own release lowers the row to zero.
    try sendReleaseFive(&peer);
    try expectFiveReleased(&peer, 1);
    try session.audit.check(&peer.session_state);
}
