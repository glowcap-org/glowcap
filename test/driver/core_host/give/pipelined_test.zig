//! A send or tell through a promise holds the capability it carries from
//! another session until the message leaves, as a direct send does.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");
const handoff_fixtures = @import("../../../support/handoff_fixtures.zig");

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

test "core host: a pipelined send keeps its capability after the caller releases it" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        for ([_]bool{ false, true }) |tell| try pipelinedGift(profile, tell);
    }
}

/// Deliveries the gifter put on its recipient session since the last call.
fn drain(gifter: *Host, to_recipient: *driver.core.HostSession, ticket: *?u64) !usize {
    var deliveries: usize = 0;
    while (try harness.popAction(gifter)) |action| switch (action) {
        .need_gift_id => |needed| ticket.* = needed.ticket,
        .flush => |peer_handle| {
            const session = gifter.sessions.get(peer_handle) orelse continue;
            while (try session.takeOutbound()) |frame_value| {
                var frame = frame_value;
                defer frame.deinit();
                if (session != to_recipient) continue;
                const state = &session.served.port.peer.session_state;
                const body = try glowcap.ocapn.codec.dispatch.decodeBodyForProfile(state.codec, state.captp_version, frame.view());
                if (body == .deliver) deliveries += 1;
            }
        },
        .failed => return error.PipelinedSendBroke,
        else => return error.UnexpectedAction,
    };
    return deliveries;
}

fn pipelinedGift(profile: model.CaptpVersion, tell: bool) !void {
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

    const g_to_e = try openPair(allocator, &gifter, &exporter, "127.0.0.1:7071", &dials);
    _ = try g_to_e.b.served.publish(&g_to_e.b.host.vat, "widget", Widget, .{});
    var widget_wire = CapturedRef{};
    try gifter.vowOn(try gifter.fetch(g_to_e.a, "widget"), .{ .ctx = &widget_wire, .func = CapturedRef.record });
    const g_to_r = try openPair(allocator, &gifter, &recipient, "127.0.0.1:7072", &dials);
    _ = try g_to_r.b.served.publish(&g_to_r.b.host.vat, "sink", Widget, .{});
    var sink_wire = CapturedRef{};
    try gifter.vowOn(try gifter.fetch(g_to_r.a, "sink"), .{ .ctx = &sink_wire, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &.{ g_to_e, g_to_r }, &dials);

    const widget = try gifter.liftCapability(g_to_e.a, try widget_wire.require());
    const sink = try gifter.liftCapability(g_to_r.a, try sink_wire.require());
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // The recipient is not pumped, so this send's answer stays a promise.
    var ticket: ?u64 = null;
    const base = try gifter.queueSendValues(g_to_r.a, sink, "poke", &.{}, arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), try drain(&gifter, g_to_r.a, &ticket));

    const nested = [_]driver.core.Value{.{ .capability = widget }};
    const piped: ?u64 = if (tell) none: {
        try gifter.vowTellValues(base, "poke", &nested, arena.allocator());
        break :none null;
    } else try gifter.queueVowSendValues(base, "poke", &nested, arena.allocator());

    // The message waits for a gift id. The caller's handle goes first.
    try gifter.releaseCapability(widget, 1);
    try std.testing.expectEqual(@as(usize, 0), try drain(&gifter, g_to_r.a, &ticket));
    const gift_id = @as([32]u8, @splat(0x5a));
    try handoff_fixtures.heard(try gifter.provideGiftId(ticket.?, &gift_id));
    try std.testing.expectEqual(@as(usize, 1), try drain(&gifter, g_to_r.a, &ticket));
    try std.testing.expect(g_to_r.a.sessionOpen());

    if (piped) |vow| try gifter.vowRelease(vow);
    try gifter.vowRelease(base);
    try gifter.releaseCapability(sink, 1);
}
