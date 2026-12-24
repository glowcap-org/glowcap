//! Staged inline gifts retain their nested capability until the accepted send
//! settles, and gift-id failure breaks only that operation.

const std = @import("std");
const handoff_fixtures = @import("../../../support/handoff_fixtures.zig");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");
const pressure = @import("../../../support/pressure.zig");

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const Host = driver.core.Host;
const harness = @import("../harness.zig");
const frame_cap = harness.frame_cap;
const Widget = harness.Widget;
const ParkedDial = harness.ParkedDial;
const CapturedRef = harness.CapturedRef;
const openPair = harness.openPair;
const pumpToQuiescence = harness.pumpToQuiescence;
const NestedCallCapture = @import("capture.zig").NestedCallCapture;

test "core host: a staged inline gift owns its capability and failure settles its vow" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| try stagedGiftOutcome(profile, .observed, false);
}

test "core host: a staged inline gift permits release before preparation completes" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        for ([_]bool{ false, true }) |success| try stagedGiftOutcome(profile, .released, success);
    }
}

test "core host: cancelling the Host releases the capability a staged inline gift holds" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| try stagedGiftOutcome(profile, .host_cancelled, false);
}

test "core host: a staged inline gift keeps release custody after call cancellation" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        for ([_]bool{ false, true }) |success| try stagedGiftOutcome(profile, .cancelled, success);
    }
}

test "core host: a staged inline gift permits release between its failure and the notice of it" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| try stagedGiftOutcome(profile, .released_after_failure, false);
}

const Owner = enum { observed, released, released_after_failure, cancelled, host_cancelled };

fn stagedGiftOutcome(profile: model.CaptpVersion, owner: Owner, success: bool) !void {
    const allocator = std.testing.allocator;
    var options = Host.Options.init(.unchecked, frame_cap);
    options.captp_version = profile;
    var exporter = test_host.init(allocator, @as([32]u8, @splat(0x31)), options);
    defer exporter.deinit();
    var gifter = test_host.init(allocator, @as([32]u8, @splat(0x32)), options);
    defer gifter.deinit();
    var recipient = test_host.init(allocator, @as([32]u8, @splat(0x33)), options);
    defer recipient.deinit();
    const hosts = [_]*Host{ &exporter, &gifter, &recipient };
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const g_to_e = try openPair(allocator, &gifter, &exporter, "127.0.0.1:7061", &dials);
    _ = try g_to_e.b.served.publish(&g_to_e.b.host.vat, "widget", Widget, .{});
    var widget_wire = CapturedRef{};
    try gifter.vowOn(try gifter.fetch(g_to_e.a, "widget"), .{ .ctx = &widget_wire, .func = CapturedRef.record });

    const g_to_r = try openPair(allocator, &gifter, &recipient, "127.0.0.1:7062", &dials);
    _ = try g_to_r.b.served.publish(&g_to_r.b.host.vat, "sink", Widget, .{});
    var sink_wire = CapturedRef{};
    try gifter.vowOn(try gifter.fetch(g_to_r.a, "sink"), .{ .ctx = &sink_wire, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &.{ g_to_e, g_to_r }, &dials);

    const widget = try gifter.liftCapability(g_to_e.a, try widget_wire.require());
    const sink = try gifter.liftCapability(g_to_r.a, try sink_wire.require());
    const recipient_answers = g_to_r.a.served.port.peer.session_state.outbound_answers.len();
    var sink_released = false;
    errdefer if (!sink_released) gifter.releaseCapability(sink, 1) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const nested = [_]driver.core.Value{.{ .tagged = .{
        .tag = "delegated",
        .value = &.{.{ .list = &.{.{ .capability = widget }} }},
    } }};
    var call: ?*Host.Call = null;
    defer if (call) |held| held.deinit();
    const staged_vow = if (owner == .cancelled) blk: {
        const id = gifter.vow_ids.next;
        call = try gifter.callCapability(allocator, g_to_r.a, sink, "poke", &nested, 1024);
        break :blk id;
    } else try gifter.queueSendValues(g_to_r.a, sink, "poke", &nested, arena.allocator());
    // A second staged send, so one unit of Host work cannot tell both vows
    // of their failure.
    const second_vow: ?u64 = if (owner == .released_after_failure)
        try gifter.queueSendValues(g_to_r.a, sink, "poke", &nested, arena.allocator())
    else
        null;
    var staged_reply = NestedCallCapture{};
    if (owner == .observed) try gifter.vowOn(staged_vow, .{ .ctx = &staged_reply, .func = NestedCallCapture.record });

    // Gift preparation owns the answer before a Session row exists. Removing
    // an observer must leave that notification available to its next owner.
    const port = &g_to_r.a.served.port;
    try std.testing.expect(@sizeOf(@TypeOf(port.peer.pending_send.peek().?.item.staged)) <= 32);
    const wire_vow = gifter.vows.get(staged_vow).?.vow;
    try std.testing.expect(port.peer.session_state.outbound_answers.getPtr(wire_vow.far.position) == null);
    try std.testing.expect(port.peer.canObserveAnswer(wire_vow.far));
    const listener = port.takeListener(&gifter.vat, wire_vow).?;
    try std.testing.expect(port.takeListener(&gifter.vat, wire_vow) == null);
    try port.on(&gifter.vat, wire_vow, listener);
    try std.testing.expectError(error.AlreadyListening, port.on(&gifter.vat, wire_vow, listener));

    // The accepted send owns the delayed occurrence after the caller releases
    // its last direct capability handle.
    try gifter.releaseCapability(widget, 1);
    try std.testing.expect((try gifter.capabilitySession(widget)) == g_to_e.a);

    var first_ticket: ?u64 = null;
    var gift_ticket: ?u64 = null;
    while (try harness.popAction(&gifter)) |action| switch (action) {
        .need_gift_id => |needed| {
            if (first_ticket == null) first_ticket = needed.ticket;
            gift_ticket = needed.ticket;
        },
        .flush => |peer_handle| {
            const session = if (peer_handle == g_to_e.a.peer_handle)
                g_to_e.a
            else if (peer_handle == g_to_r.a.peer_handle)
                g_to_r.a
            else
                continue;
            while (try session.takeOutbound()) |frame_value| {
                var frame = frame_value;
                frame.deinit();
            }
        },
        else => return error.UnexpectedAction,
    };
    try std.testing.expect(gift_ticket != null);
    try std.testing.expect((try gifter.capabilitySession(widget)) == g_to_e.a);

    if (owner == .host_cancelled) {
        // The staged batch holds the widget's last retain. Cancelling the Host
        // retires the batch, which queues that release for the pump.
        try std.testing.expectEqual(@as(?u64, 1), gifter.capabilities.retainCount(widget));
        gifter.beginClose(.cancel, 0);
        while (try gifter.nextAction()) |_| {}
        try std.testing.expect(gifter.capabilities.retainCount(widget) == null);
        return;
    }

    if (owner != .observed and owner != .released_after_failure) {
        if (call) |held| {
            held.deinit();
            call = null;
        } else {
            const held = try pressure.hold(port.peer);
            try std.testing.expectError(error.OutboundBackpressure, gifter.vowRelease(staged_vow));
            held.release();
            try std.testing.expect(gifter.vows.contains(staged_vow));
            try std.testing.expect(port.peer.canObserveAnswer(wire_vow.far));
            try gifter.vowRelease(staged_vow);
        }
        try std.testing.expectEqual(@as(usize, 0), gifter.vows.count());
        try std.testing.expect(!port.peer.canObserveAnswer(wire_vow.far));
    }
    if (success) {
        const gift_id = @as([32]u8, @splat(0x5a));
        try handoff_fixtures.heard(try gifter.provideGiftId(gift_ticket.?, &gift_id));
    } else if (owner == .released_after_failure) {
        // One unit of Host work per verb leaves a failure notice queued, so
        // a release meets a send that already failed and a vow not yet told.
        const quantum = gifter.opts.host_work_quantum;
        gifter.opts.host_work_quantum = 1;
        try std.testing.expect(first_ticket.? != gift_ticket.?);
        _ = try gifter.giftIdFailed(first_ticket.?);
        _ = try gifter.giftIdFailed(gift_ticket.?);
        const first_untold = !gifter.vows.get(staged_vow).?.settled;
        const second_untold = !gifter.vows.get(second_vow.?).?.settled;
        try std.testing.expect(first_untold or second_untold);
        const untold = if (first_untold) staged_vow else second_vow.?;
        const answer = gifter.vows.get(untold).?.vow.far;
        try std.testing.expect(!port.peer.canObserveAnswer(answer));
        try gifter.vowRelease(untold);
        gifter.opts.host_work_quantum = quantum;
        try gifter.vowRelease(if (first_untold) second_vow.? else staged_vow);
    } else {
        _ = try gifter.giftIdFailed(gift_ticket.?);
    }
    try std.testing.expectEqual(owner == .observed, staged_reply.broken);
    try std.testing.expect(!port.peer.canObserveAnswer(wire_vow.far));
    try std.testing.expectError(error.AlreadySettled, port.on(&gifter.vat, wire_vow, .{
        .ctx = &staged_reply,
        .func = NestedCallCapture.record,
    }));
    if (owner == .observed) try std.testing.expect(std.mem.find(u8, staged_reply.reason(), "EntropyUnavailable") != null);
    try std.testing.expect(!g_to_r.a.isTerminating());
    try std.testing.expect(g_to_r.a.sessionOpen());
    var deliveries: usize = 0;
    var releases: usize = 0;
    while (try harness.popAction(&gifter)) |action| switch (action) {
        .flush => |peer_handle| {
            const session = if (peer_handle == g_to_e.a.peer_handle)
                g_to_e.a
            else if (peer_handle == g_to_r.a.peer_handle)
                g_to_r.a
            else
                continue;
            while (try session.takeOutbound()) |frame_value| {
                var frame = frame_value;
                defer frame.deinit();
                if (session == g_to_r.a) {
                    const state = &port.peer.session_state;
                    const body = try glowcap.ocapn.codec.dispatch.decodeBodyForProfile(
                        state.codec,
                        state.captp_version,
                        frame.view(),
                    );
                    switch (body) {
                        .deliver => deliveries += 1,
                        .gc_answer => releases += 1,
                        else => {},
                    }
                }
            }
        },
        // The vow told before its release still reports its break, and a
        // one-unit drain yields with work remaining.
        .failed, .resume_work => if (owner != .released_after_failure) return error.UnexpectedAction,
        else => return error.UnexpectedAction,
    };
    try std.testing.expectEqual(@as(usize, @intFromBool(success)), deliveries);
    try std.testing.expectEqual(@as(usize, @intFromBool(success)), releases);
    try std.testing.expect((try gifter.capabilitySession(widget)) == null);
    try std.testing.expectEqual(@as(usize, 0), gifter.vows.count());
    try std.testing.expectEqual(@as(usize, 0), port.peer.pending_send_bytes);
    try std.testing.expectEqual(@as(usize, 0), port.peer.pending_send.reservations);
    try std.testing.expectEqual(
        recipient_answers,
        g_to_r.a.served.port.peer.session_state.outbound_answers.len(),
    );
    sink_released = true;
    try gifter.releaseCapability(sink, 1);
}
