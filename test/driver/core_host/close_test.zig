//! Host and session close over fed bytes: failure diagnostics keep their
//! first cause, the close barrier commits once, cancel and expiry race to a
//! decided winner, finish waits for every kind of admitted work, and
//! transport packages publish nothing before a conflict.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;

const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.crypto;
const stream_framing = glowcap.foundation.stream_framing;

const harness = @import("harness.zig");

test "a released host wipes its session seed root" {
    var host = test_host.initWithRoot(std.testing.allocator, @splat(0x51), @splat(0x52), .{
        .thread_policy = .unchecked,
    });
    host.deinit();
    const wiped: [glowcap.crypto.seed_bytes]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &wiped, &host.session_seed_root);
}

test "the root a host holds after a session does not derive that session's seed" {
    const allocator = std.testing.allocator;
    var host = test_host.initWithRoot(allocator, @splat(0x51), @splat(0x52), .{ .thread_policy = .unchecked });
    defer host.deinit();
    const target: model.PeerLocator = .{ .transport = "tcp", .designator = "127.0.0.1:7068", .hints = model.Hints.emptyFalse() };
    try host.ensureAdvertisedLocator("tcp");
    const first = try host.openDialedLocator(target);
    const first_seed = first.session_seed;
    try host.releaseSession(first);

    // A reader of the host's memory now holds this root and nothing earlier.
    var reader = test_host.initWithRoot(allocator, @splat(0x51), host.session_seed_root, .{ .thread_policy = .unchecked });
    defer reader.deinit();
    try reader.ensureAdvertisedLocator("tcp");
    const replay = try reader.openDialedLocator(target);
    defer reader.releaseSession(replay) catch unreachable;
    try std.testing.expect(!std.mem.eql(u8, &first_seed, &replay.session_seed));

    // The same root still names the host's own next session.
    const second = try host.openDialedLocator(target);
    defer host.releaseSession(second) catch unreachable;
    try std.testing.expectEqualSlices(u8, &replay.session_seed, &second.session_seed);
}

test "core host retained work refuses completed and cancelled leases before effects" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @splat(0x76), .{
        .thread_policy = .unchecked,
    });
    defer host.deinit();
    const actor = try host.vat.spawn(Widget, .{});
    const target = try host.retainLocalCapability(actor);
    defer host.releaseCapabilityTerminal(target);
    const sturdy = harness.tcpSturdyref("127.0.0.1:7991", "held");
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var work = try host.admitPendingWork();
    work.complete();
    try std.testing.expectError(error.NoPendingWork, work.fork());
    try std.testing.expectError(error.NoPendingWork, work.call(failing.allocator(), target, "get", &.{}, 512, null));
    try std.testing.expectError(error.NoPendingWork, work.enliven(&host, failing.allocator(), sturdy));
    work = try host.admitPendingWork();
    defer work.complete();
    host.beginClose(.cancel, 0);
    try std.testing.expectError(error.HostClosing, work.fork());
    try std.testing.expectError(error.HostClosing, work.call(failing.allocator(), target, "get", &.{}, 512, null));
    try std.testing.expectError(error.HostClosing, work.enliven(&host, failing.allocator(), sturdy));
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 1), host.pending_operations);
    try std.testing.expectEqual(@as(usize, 0), host.pending_enliven_count);
    try std.testing.expectEqual(@as(usize, 0), host.pendingVowCount());
    try std.testing.expectEqual(@as(usize, 0), host.vat.local_ingress.pending_turns);
}
const SessionOpenFailingAllocator = harness.SessionOpenFailingAllocator;
const TaggedRow = harness.TaggedRow;
const frame_cap = harness.frame_cap;
const Widget = harness.Widget;
const FairCounter = harness.FairCounter;
const Vendor = harness.Vendor;
const Introducer = harness.Introducer;
const host_pair = harness.host_pair;
const handshake_support = harness.handshake_support;
const Pair = harness.Pair;
const shuttle = harness.shuttle;
const shuttleAll = harness.shuttleAll;
const tcpLocator = harness.tcpLocator;
const publishAndOpenAccepted = harness.publishAndOpenAccepted;
const publishAndOpenAcceptedOver = harness.publishAndOpenAcceptedOver;
const tcpSturdyref = harness.tcpSturdyref;
const onionLocator = harness.onionLocator;
const onionSturdyref = harness.onionSturdyref;
const ParkedDial = harness.ParkedDial;
const drainActions = harness.drainActions;
const pumpToQuiescence = harness.pumpToQuiescence;
const CapturedRef = harness.CapturedRef;
const CapturedString = harness.CapturedString;
const openPair = harness.openPair;
const retireClosingSession = harness.retireClosingSession;
const retireClosedSession = harness.retireClosedSession;
const Tagged = harness.Tagged;
const keyedDesignator = harness.keyedDesignator;
const TraceLog = harness.TraceLog;

test "operation failure preserves its first cause and later chain" {
    var failure = driver.OperationFailure.fromError(error.Primary);
    var cleanup = glowcap.foundation.FailureChain.init(error.FirstCleanup);
    cleanup.note(error.LaterCleanup);
    failure.noteChain(cleanup);
    failure.note(error.LastCleanup);

    try std.testing.expectEqual(error.Primary, failure.chain.cause);
    try std.testing.expectEqual(error.FirstCleanup, failure.chain.secondary_cause.?);
    try std.testing.expectEqual(@as(u16, 3), failure.chain.secondary_count);
}

test "peer failure diagnostics retain first and secondary cleanup failures" {
    var peer = engine.Peer.init(std.testing.allocator);
    defer peer.deinit();

    peer.recordFailure(error.IngressCancelFailed);
    peer.recordSecondaryFailure(error.VerbTailFailed);
    peer.recordSecondaryFailure(error.LaterCleanupFailed);

    const info = peer.lastAbort().?;
    try std.testing.expectEqualStrings("IngressCancelFailed", info.error_name);
    try std.testing.expectEqualStrings("VerbTailFailed", info.secondary_error_name.name().?);
    try std.testing.expectEqual(@as(u8, 2), info.secondary_error_count);

    for (0..300) |_| peer.recordSecondaryFailure(error.ExcessCleanupFailure);
    const saturated = peer.lastAbort().?;
    try std.testing.expectEqualStrings("VerbTailFailed", saturated.secondary_error_name.name().?);
    try std.testing.expectEqual(std.math.maxInt(u8), saturated.secondary_error_count);
}

extern fn glowcap_test_archive_record_failures(peer: *engine.Peer) void;

test "peer failure names another archive records read the same here" {
    var peer = engine.Peer.init(std.testing.allocator);
    defer peer.deinit();

    glowcap_test_archive_record_failures(&peer);
    const info = peer.lastAbort().?;
    try std.testing.expectEqualStrings("ArchiveOnlyPrimary", info.error_name);
    try std.testing.expectEqualStrings("ArchiveOnlyDelivery", info.abort_delivery_error_name.name().?);
    try std.testing.expectEqualStrings("ArchiveOnlyCleanup", info.secondary_error_name.name().?);
}

test "abort delivery failure without a recorded origin becomes primary" {
    var peer = engine.Peer.init(std.testing.allocator);
    defer peer.deinit();

    peer.recordAbortDeliveryFailure(error.AbortWriteFailed);
    const info = peer.lastAbort().?;
    try std.testing.expectEqualStrings("AbortWriteFailed", info.error_name);
    try std.testing.expect(info.abort_delivery_error_name.name() == null);
}

test "Host action failure detail carries allocation ownership in its tag" {
    const owned = driver.core.testing.retainFailureMessage(std.testing.allocator, "specific partner refusal");
    defer owned.deinit(std.testing.allocator);
    try std.testing.expect(owned == .owned);
    try std.testing.expectEqualStrings("specific partner refusal", owned.bytes());

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const retained = driver.core.testing.retainFailureMessage(failing.allocator(), "specific partner refusal");
    try std.testing.expect(retained == .fallback);
    try std.testing.expectEqualStrings("failure detail unavailable: allocation failed", retained.bytes());
}

test "Host admission frame cap defaults to the canonical session limit" {
    // Single-source lock: a default-constructed Host admits the same frame size
    // the driver C ABI publishes as GLOWCAP_DEFAULT_FRAME_CAP, so a Zig
    // embedder and a C embedder agree on the default admission cap. If someone
    // re-hardcodes this default to a bare literal, this fails instead of
    // silently shrinking a Zig host's admissible frame below the advertised C
    // default.
    try std.testing.expectEqual(
        (engine.SessionLimits{}).max_frame_bytes,
        (Host.Options{ .thread_policy = .unchecked }).frameCap(),
    );
}

test "core host close seals admission and an idle finish closes immediately" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x21)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    host.beginClose(.{ .finish = .unbounded }, 0);
    try std.testing.expectEqual(Host.LifecyclePhase.finishing, host.lifecyclePhase());
    try host.progressClose(0);
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
    try std.testing.expectError(error.HostClosing, host.openAcceptedAdvertised("tcp"));
    host.beginClose(.cancel, 0);
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
}

test "core host close initiation cannot fail after committing its barrier" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var host = test_host.init(failing.allocator(), @as([32]u8, @splat(0x34)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    const session = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7081", &.{});
    while (try host.nextAction()) |_| {}
    while (try session.takeOutbound()) |frame_value| {
        var frame = frame_value;
        frame.deinit();
    }
    try session.served.port.peer.sendBorrowed(.{ .abort = .{
        .kind = .graceful_shutdown,
        .message = "queued before finish",
    } });
    driver.core.testing.markDirty(&host, session.peer_handle);

    failing.fail_index = failing.alloc_index;
    host.beginClose(.{ .finish = .unbounded }, 0);
    try std.testing.expectEqual(Host.LifecyclePhase.finishing, host.lifecyclePhase());

    try host.progressClose(1);
    try std.testing.expectEqual(Host.LifecyclePhase.finishing, host.lifecyclePhase());

    failing.fail_index = std.math.maxInt(usize);
    const allocations_before_retry = failing.alloc_index;
    try host.progressClose(2);
    try std.testing.expect(failing.alloc_index > allocations_before_retry);
    host.beginClose(.cancel, 3);
    var saw_close = false;
    while (try host.nextAction()) |action| switch (action) {
        .flush => while (try session.takeOutbound()) |frame_value| {
            var frame = frame_value;
            frame.deinit();
        },
        .close => saw_close = true,
        else => {},
    };
    try host.progressClose(4);
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
    try std.testing.expect(saw_close);
    try host.releaseSession(session);
}

test "core session close retains terminal drive under post-transition OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var host = test_host.init(failing.allocator(), @as([32]u8, @splat(0x35)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    try host.ensureAdvertisedLocator("tcp");
    const session = try host.openDialedLocator(tcpLocator("127.0.0.1:7080"));
    while (try host.nextAction()) |_| {}
    while (try session.takeOutbound()) |frame_value| {
        var frame = frame_value;
        frame.deinit();
    }

    failing.fail_index = failing.alloc_index;
    try host.beginSessionClose(session, .cancel, 0);
    try std.testing.expect(session.lifecyclePhase() != .active);

    try host.progressSessionCloses(1);
    try std.testing.expect(!host.sessionCloseActionDelivered(session));

    failing.fail_index = std.math.maxInt(usize);
    try host.progressSessionCloses(2);
    var saw_close = false;
    while (try host.nextAction()) |action| switch (action) {
        .flush => while (try session.takeOutbound()) |frame_value| {
            var frame = frame_value;
            frame.deinit();
        },
        .close => saw_close = true,
        else => {},
    };
    try std.testing.expect(saw_close);
    try std.testing.expectEqual(driver.core.CloseOutcome.closed, host.sessionCloseOutcome(session, true));
    try host.releaseSession(session);
}

test "core close policy validates representation-neutral inputs" {
    const close = driver.core;
    try std.testing.expectEqual(close.PendingWork.cancel, try (close.PendingWorkInput{
        .pending = .cancel,
        .grace = .unspecified,
    }).resolve());
    try std.testing.expectError(error.CancelGraceSpecified, (close.PendingWorkInput{
        .pending = .cancel,
        .grace = .{ .finite_ms = 0 },
    }).resolve());
    try std.testing.expectError(error.FinishGraceRequired, (close.PendingWorkInput{
        .pending = .finish,
        .grace = .unspecified,
    }).resolve());
    try std.testing.expectEqual(close.PendingWork{ .finish = .unbounded }, try (close.PendingWorkInput{
        .pending = .finish,
        .grace = .unbounded,
    }).resolve());
    try std.testing.expectEqual(close.PendingWork{ .finish = .{ .ms = close.max_finite_close_grace_ms } }, try (close.PendingWorkInput{
        .pending = .finish,
        .grace = .{ .finite_ms = close.max_finite_close_grace_ms },
    }).resolve());
}

test "core close wait stays unarmed if either timer allocation fails" {
    for (0..2) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var host = test_host.init(failing.allocator(), @splat(0x38), Host.Options.init(.unchecked, frame_cap));
        defer host.deinit();
        try host.ensureAdvertisedLocator("tcp");
        const session = try host.openAcceptedAdvertised("tcp");
        const finish: driver.core.PendingWork = .{ .finish = .{ .ms = 10 } };
        failing.fail_index = failing.alloc_index + offset;
        try std.testing.expectError(error.OutOfMemory, host.beginSessionClose(session, finish, 100));
        try std.testing.expect(session.lifecyclePhase() == .active);
        try std.testing.expectEqual(-1, host.closeWaitMs(100));
        failing.fail_index = std.math.maxInt(usize);
        try host.beginSessionClose(session, finish, 110);
        try std.testing.expectEqual(10, host.closeWaitMs(110));
    }
}

test "core close wait follows the minimum across arbitrary cancellations" {
    var host = test_host.init(std.testing.allocator, @splat(0x39), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    try host.ensureAdvertisedLocator("tcp");
    var sessions: [37]*HostSession = undefined;
    var remaining: [sessions.len]?u32 = @splat(null);
    for (&sessions, 0..) |*session, i| {
        session.* = try host.openAcceptedAdvertised("tcp");
        const grace: u32 = @intCast((i * 17) % 23 + 1);
        try host.beginSessionClose(session.*, .{ .finish = .{ .ms = grace } }, 100);
        remaining[i] = grace;
    }
    for (0..sessions.len) |step| {
        const index = (step * 13) % sessions.len;
        try host.beginSessionClose(sessions[index], .cancel, 100);
        remaining[index] = null;
        const finishes = &host.session_finishes;
        try std.testing.expectEqual(sessions.len - step - 1, finishes.deadlines.items.len);
        for (finishes.deadlines.items, 0..) |deadline, slot| {
            const session = host.sessions.get(deadline.peer).?;
            try std.testing.expect(session.lifecyclePhase() == .finishing);
            try std.testing.expectEqual(slot, finishes.rows.get(deadline.peer).?.seat.?);
        }
        var nearest: i64 = -1;
        for (remaining) |slot| {
            const grace = slot orelse continue;
            if (nearest == -1 or grace < nearest) nearest = grace;
        }
        try std.testing.expectEqual(nearest, host.closeWaitMs(100));
    }
}

test "core close wait selects and safely clamps the nearest deadline" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x35)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    try std.testing.expectEqual(@as(i64, -1), host.closeWaitMs(0));

    try host.ensureAdvertisedLocator("tcp");
    const session = try host.openDialedLocator(tcpLocator("127.0.0.1:7084"));
    try host.beginSessionClose(session, .{ .finish = .{ .ms = 50 } }, 100);
    host.beginClose(.{ .finish = .{ .ms = 100 } }, 100);

    try std.testing.expectEqual(@as(i64, 50), host.closeWaitMs(100));
    try std.testing.expectEqual(@as(i64, 10), host.closeWaitMs(140));
    try std.testing.expectEqual(@as(i64, 0), host.closeWaitMs(150));
    try std.testing.expectEqual(@as(i64, 0), host.closeWaitMs(std.math.maxInt(i64)));
}

test "core close wait retires shared deadlines before deferred cancellation drains" {
    try sharedCloseDeadline(false);
    try sharedCloseDeadline(true);
}

fn sharedCloseDeadline(bulk: bool) !void {
    var host = test_host.init(std.testing.allocator, @splat(0x37), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    try host.ensureAdvertisedLocator("tcp");
    // Give both containers burst capacity without needing hundreds of peers.
    const finishes = &host.session_finishes;
    try finishes.deadlines.ensureTotalCapacity(host.allocator, 1024);
    try finishes.rows.ensureTotalCapacity(host.allocator, 1024);
    const early = try host.openDialedLocator(tcpLocator("127.0.0.1:7091"));
    const due = try host.openDialedLocator(tcpLocator("127.0.0.1:7092"));
    const later = try host.openDialedLocator(tcpLocator("127.0.0.1:7093"));
    try host.beginSessionClose(later, .{ .finish = .{ .ms = 50 } }, 100);
    try host.beginSessionClose(early, .{ .finish = .{ .ms = 10 } }, 100);
    try host.beginSessionClose(due, .{ .finish = .{ .ms = 10 } }, 100);
    try host.beginSessionClose(early, .cancel, 105);
    try std.testing.expectEqual(5, host.closeWaitMs(105));
    if (bulk) {
        try host.progressSessionCloses(110);
    } else {
        try host.beginSessionClose(due, .cancel, 110);
    }
    try std.testing.expectEqual(40, host.closeWaitMs(110));
    try host.beginSessionClose(later, .cancel, 120);
    try std.testing.expectEqual(0, finishes.deadlines.capacity);
    try std.testing.expectEqual(0, finishes.rows.capacity());
    if (!bulk) try std.testing.expectEqual(driver.core.CloseOutcome.pending, host.sessionCloseOutcome(due, true));
    try host.progressSessionCloses(120);
    try std.testing.expectEqual(driver.core.CloseOutcome.timed_out, host.sessionCloseOutcome(due, true));
    try std.testing.expectEqual(driver.core.CloseOutcome.closed, host.sessionCloseOutcome(early, true));
    try std.testing.expectEqual(-1, host.closeWaitMs(120));
}

test "core close wait advances when the nearest session deadline retires" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x36)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    try host.ensureAdvertisedLocator("tcp");
    const first = try host.openDialedLocator(tcpLocator("127.0.0.1:7087"));
    const second = try host.openDialedLocator(tcpLocator("127.0.0.1:7088"));
    try host.beginSessionClose(first, .{ .finish = .{ .ms = 50 } }, 100);
    try host.beginSessionClose(second, .{ .finish = .{ .ms = 100 } }, 100);
    try std.testing.expectEqual(@as(i64, 50), host.closeWaitMs(100));

    try driver.core.testing.condemn(&host, first, .normal_shutdown, "test retirement");
    try std.testing.expectEqual(@as(i64, 100), host.closeWaitMs(100));
}

test "core host cancel invalidates a queued redeem dial before external delivery" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x22)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    const vow_id = try host.enlivenSelectOrDial(tcpSturdyref("127.0.0.1:7086", "widget"));
    host.beginClose(.cancel, 0);

    const failed = (try host.nextAction()) orelse return error.MissingFailure;
    try std.testing.expect(failed == .failed);
    try std.testing.expectEqual(vow_id, failed.failed.vow_id);
    try std.testing.expectEqual(driver.core.VowFailure.closed, failed.failed.failure);
    try std.testing.expect((try host.nextAction()) == null);
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
}

test "core abnormal termination settles every parked enliven closed" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x23)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    const vow_id = try host.enlivenSelectOrDial(tcpSturdyref("127.0.0.1:7089", "widget"));
    driver.core.testing.startAbnormalTermination(&host);

    var saw_failure = false;
    while (try host.nextAction()) |action| switch (action) {
        .failed => |failed| if (failed.vow_id == vow_id) {
            try std.testing.expectEqual(driver.core.VowFailure.closed, failed.failure);
            saw_failure = true;
        },
        else => {},
    };
    try std.testing.expect(saw_failure);
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
}

test "core host finish counts pending gift entropy and cancel retires it without an effect" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x23)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    const recipient = try host.node.registerPeer(.{});
    const exporter = try host.node.registerPeer(.{});
    try host.node.peer(exporter).?.session_state.registerImport(.from(4));
    const gift = try host.node.enrollForeign(exporter, model.FarRef.object(4));
    try host.node.peer(recipient).?.session_state.installInboundAnswer(.from(9));
    try std.testing.expect(try host.node.interceptFulfilledRoute(recipient, 9, gift.routed.id));

    host.beginClose(.{ .finish = .unbounded }, 0);
    try std.testing.expectEqual(Host.LifecyclePhase.finishing, host.lifecyclePhase());
    try std.testing.expectEqual(@as(usize, 1), host.node.pendingGiftEffects());

    host.beginClose(.cancel, 0);
    try std.testing.expectEqual(@as(usize, 0), host.node.pendingGiftEffects());
    try std.testing.expect((try host.nextAction()) == null);
    try std.testing.expect((try host.nextAction()) == null);
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
}

test "core host failures classify at the sans-I/O authority" {
    const HostFailure = driver.core.HostFailure;
    try std.testing.expectEqual(HostFailure.Kind.internal, HostFailure.classify(error.OutOfMemory));
    try std.testing.expectEqual(HostFailure.Kind.not_found, HostFailure.classify(error.CapabilityRouteUnavailable));
    try std.testing.expectEqual(HostFailure.Kind.not_found, HostFailure.classify(error.NoSuchVow));
    try std.testing.expectEqual(HostFailure.Kind.not_found, HostFailure.classify(error.NoSuchResolver));
    try std.testing.expectEqual(HostFailure.Kind.invalid_argument, HostFailure.classify(error.AlreadySettled));
    try std.testing.expectEqual(HostFailure.Kind.invalid_argument, HostFailure.classify(error.ForeignArgument));
    try std.testing.expectEqual(HostFailure.Kind.would_block, HostFailure.classify(error.OutboundBackpressure));
    try std.testing.expectEqual(HostFailure.Kind.would_block, HostFailure.classify(error.SessionOperationLimitReached));
    try std.testing.expectEqual(HostFailure.Kind.closed, HostFailure.classify(error.SessionClosing));
    try std.testing.expectEqual(HostFailure.Kind.session, HostFailure.classify(error.SendRejected));
    try std.testing.expectEqual(HostFailure.Kind.codec, HostFailure.classify(error.MalformedView));
    try std.testing.expectEqual(HostFailure.Kind.frame_too_large, HostFailure.classify(error.FrameTooLarge));
}

test "hosted Host-wide publication consumes its context on preflight failure" {
    const Hosted = struct {
        fn handle(_: *anyopaque, _: *actors.Turn, _: actors.Delivery) actors.HostedActor.Result {
            unreachable;
        }

        fn free(ctx: *anyopaque) void {
            const freed: *bool = @ptrCast(@alignCast(ctx));
            freed.* = true;
        }
    };

    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x22)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    host.beginClose(.cancel, 0);

    var publication_freed = false;
    try std.testing.expectError(error.HostClosing, host.publishHosted("closed", .{
        .ctx = &publication_freed,
        .handle = Hosted.handle,
        .free = Hosted.free,
    }));
    try std.testing.expect(publication_freed);

    var durable_freed = false;
    try std.testing.expectError(error.HostClosing, host.publishHostedDurable(
        @as([engine.durable_swiss_entropy_len]u8, @splat(0x23)),
        .{
            .ctx = &durable_freed,
            .handle = Hosted.handle,
            .free = Hosted.free,
        },
    ));
    try std.testing.expect(durable_freed);
}

test "core host expiry wins over a cancel arriving at the deadline" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x32)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    try host.ensureAdvertisedLocator("tcp");
    const session = try host.openDialedLocator(tcpLocator("127.0.0.1:7083"));
    host.beginClose(.{ .finish = .{ .ms = 10 } }, 100);
    host.beginClose(.cancel, 110);
    while (try host.nextAction()) |action| switch (action) {
        .flush => while (try session.takeOutbound()) |frame_value| {
            var frame = frame_value;
            frame.deinit();
        },
        else => {},
    };
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
    try std.testing.expectEqual(driver.core.CloseOutcome.timed_out, host.closeOutcome(true));
    host.beginClose(.{ .finish = .unbounded }, 111);
    try std.testing.expectEqual(driver.core.CloseOutcome.timed_out, host.closeOutcome(true));
    try host.releaseSession(session);
}

test "core session expiry wins over a cancel arriving at the deadline" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x33)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();

    try host.ensureAdvertisedLocator("tcp");
    const session = try host.openDialedLocator(tcpLocator("127.0.0.1:7082"));
    while (try host.nextAction()) |action| switch (action) {
        .flush => while (try session.takeOutbound()) |frame_value| {
            var frame = frame_value;
            frame.deinit();
        },
        else => {},
    };
    try host.beginSessionClose(session, .{ .finish = .{ .ms = 10 } }, 100);
    try host.beginSessionClose(session, .cancel, 110);
    try std.testing.expectEqual(driver.core.CloseOutcome.pending, host.sessionCloseOutcome(session, false));
    var saw_flush = false;
    var saw_close = false;
    while (try host.nextAction()) |action| switch (action) {
        .flush => {
            saw_flush = true;
            while (try session.takeOutbound()) |frame_value| {
                var frame = frame_value;
                frame.deinit();
            }
        },
        .close => {
            try std.testing.expect(saw_flush);
            saw_close = true;
        },
        else => {},
    };
    try std.testing.expect(saw_close);
    try std.testing.expectEqual(driver.core.CloseOutcome.timed_out, host.sessionCloseOutcome(session, true));
    try host.releaseSession(session);
}

test "close policy stamps the partner-visible abort kind" {
    // The wire artifact of the two close policies: cancel condemns a live
    // session with `normal_shutdown`, a finish that reaches quiescence with
    // `graceful_shutdown`. Nothing else pins the label split, so a swap would
    // otherwise ship silently.
    const allocator = std.testing.allocator;
    const codec = glowcap.ocapn.codec;
    const cases = [_]struct {
        policy: driver.core.PendingWork,
        kind: model.AbortKind,
        seed: u8,
        designator: []const u8,
    }{
        .{ .policy = .cancel, .kind = .normal_shutdown, .seed = 0x8c, .designator = "127.0.0.1:7113" },
        .{ .policy = .{ .finish = .unbounded }, .kind = .graceful_shutdown, .seed = 0x9c, .designator = "127.0.0.1:7114" },
    };
    for (cases) |case| {
        var client = test_host.init(allocator, @as([32]u8, @splat(case.seed)), Host.Options.init(.unchecked, frame_cap));
        defer client.deinit();
        var server = test_host.init(allocator, @as([32]u8, @splat(case.seed + 1)), Host.Options.init(.unchecked, frame_cap));
        defer server.deinit();
        var dials: std.ArrayList(ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const pair = try openPair(allocator, &client, &server, case.designator, &dials);

        client.beginClose(case.policy, 0);
        var kind: ?model.AbortKind = null;
        while (try client.nextAction()) |action| switch (action) {
            .flush => |peer_handle| {
                try std.testing.expectEqual(pair.a.peer_handle, peer_handle);
                while (try pair.a.takeOutbound()) |frame_value| {
                    var frame = frame_value;
                    defer frame.deinit();
                    const body = try codec.syrup.decodeBodyForProfile(.v1_0, frame.view());
                    if (body == .abort) kind = body.abort.kind;
                }
            },
            .close => |peer_handle| {
                try std.testing.expectEqual(pair.a.peer_handle, peer_handle);
                try client.releaseSession(pair.a);
            },
            else => {},
        };
        try std.testing.expectEqual(case.kind, kind orelse return error.MissingAbort);
    }
}
