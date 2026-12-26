//! A named send holds the capabilities it carries while its fetch is out,
//! so the caller may release its own handles as soon as the call returns.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const harness = @import("harness.zig");
const frame_cap = harness.frame_cap;
const Widget = harness.Widget;
const ParkedDial = harness.ParkedDial;
const CapturedRef = harness.CapturedRef;
const openPair = harness.openPair;
const pumpToQuiescence = harness.pumpToQuiescence;

const Outcome = struct {
    settled: bool = false,
    broken: bool = false,

    fn record(ctx: ?*anyopaque, resolution: glowcap.actors.Resolution) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx.?));
        self.settled = true;
        self.broken = resolution != .fulfilled;
    }
};

const Home = enum { same_session, other_session };

test "core host: a named send keeps its capability after the caller releases it" {
    for ([_]Home{ .same_session, .other_session }) |home| {
        for ([_]bool{ false, true }) |tell| try namedSend(home, tell);
    }
}

fn namedSend(home: Home, tell: bool) !void {
    const allocator = std.testing.allocator;
    const options = Host.Options.init(.unchecked, frame_cap);
    var client = test_host.init(allocator, @as([32]u8, @splat(0x61)), options);
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x62)), options);
    defer server.deinit();
    var other = test_host.init(allocator, @as([32]u8, @splat(0x63)), options);
    defer other.deinit();
    const hosts = [_]*Host{ &client, &server, &other };
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer dials.deinit(allocator);

    const to_server = try openPair(allocator, &client, &server, "127.0.0.1:7081", &dials);
    const to_other = try openPair(allocator, &client, &other, "127.0.0.1:7082", &dials);
    _ = try server.sessionPublish(to_server.b, "sink", Widget, .{});
    const gift_pair = switch (home) {
        .same_session => to_server,
        .other_session => to_other,
    };
    _ = try gift_pair.bh.sessionPublish(gift_pair.b, "widget", Widget, .{});
    var widget_wire = CapturedRef{};
    try client.vowOn(try client.fetch(gift_pair.a, "widget"), .{ .ctx = &widget_wire, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, &hosts, &.{ to_server, to_other }, &dials);
    const widget = try client.liftCapability(gift_pair.a, try widget_wire.require());

    var pending: driver.PendingSend = undefined;
    var outcome = Outcome{};
    const args = [_]driver.core.Value{.{ .capability = widget }};
    const terminal: glowcap.actors.Listener = .{ .ctx = &outcome, .func = Outcome.record };
    // A failed copy must release exactly the occurrences it reached,
    // even if the next handle belongs to a different Host.
    const foreign = try other.retainLocalCapability(try other.vat.spawn(Widget, .{}));
    defer other.releaseCapabilityTerminal(foreign);
    const invalid = [_]driver.core.Value{.{ .list = &.{ args[0], args[0], .{ .capability = foreign } } }};
    const before = client.capabilities.retainCount(widget);
    try std.testing.expectError(error.UnknownCapability, client.beginSendNamedValues(to_server.a, &pending, "sink", "poke", &invalid, terminal));
    try std.testing.expectEqual(before, client.capabilities.retainCount(widget));
    if (tell)
        try client.beginTellNamedValues(to_server.a, &pending, "sink", "poke", &args, terminal)
    else
        try client.beginSendNamedValues(to_server.a, &pending, "sink", "poke", &args, terminal);
    defer pending.deinit();
    try client.releaseCapability(widget, 1);

    try pumpToQuiescence(allocator, &hosts, &.{ to_server, to_other }, &dials);
    try std.testing.expect(outcome.settled);
    try std.testing.expect(!outcome.broken);
    try std.testing.expect(to_server.a.sessionOpen());
    try std.testing.expect(to_server.b.sessionOpen());
}
