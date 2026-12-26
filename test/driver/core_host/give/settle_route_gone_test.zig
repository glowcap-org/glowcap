//! An inline give whose exporter answered the withdraw, and whose settle the
//! recipient's Node lane has not run yet. Whatever stops the settle's lift
//! never clears, so the settle breaks the promise, its waiter hears the
//! refusal's name, the queue moves on, and the recipient's later verbs on
//! other sessions run.
const std = @import("std");
const glowcap = @import("glowcap");
const fixture = @import("settle_fixture.zig");
const driver = glowcap.driver;
const Fixture = fixture.Fixture;

/// Run a later verb on another session, which runs the settle, and hold
/// the promise to the break its waiter heard.
fn expectBrokenAfterProbe(f: *Fixture, reason: []const u8) !void {
    const all = f.hosts();
    const probe = try fixture.fetchHeld(&f.recipient, &all, &.{f.r_to_g}, &f.dials, f.r_to_g.a, "probe");
    defer f.recipient.releaseCapability(probe, 1) catch unreachable;
    try std.testing.expect(f.promiseIs(.broken));
    try std.testing.expect(!f.recipient.node.hasAction());
    try std.testing.expect(fixture.Keeper.heard.broken);
    try std.testing.expectEqualStrings(reason, fixture.Keeper.heard.brokenReason());
}

test "core host: an inline give whose exporter closed after answering its withdraw breaks, and the Host moves on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try driver.core.testing.condemn(&f.recipient, f.dialed, .normal_shutdown, "exporter closed");
    try expectBrokenAfterProbe(&f, "SessionCondemned");
}

test "core host: an inline give whose exporter session is released before its settle breaks with the route gone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.recipient.releaseSession(f.dialed);
    try expectBrokenAfterProbe(&f, "UnknownCapability");
}

test "core host: an inline give whose route names a held import under the other kind condemns its exporter" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The recipient already holds the route's import as a promise, as if the
    // exporter had named that position under the other kind.
    const position = f.recipient.node.routeCapability(f.route_id).?.target.far.import_position;
    const conflicting = try f.recipient.liftCapability(f.dialed, .{ .far = .{ .import_position = position, .kind = .promise } });
    defer f.recipient.releaseCapability(conflicting, 1) catch unreachable;
    try expectBrokenAfterProbe(&f, "ImportKindConflict");
    // The route and its import have no Host row to release them, so the
    // exporter's session is condemned and its teardown does.
    try std.testing.expect(f.dialed.lifecyclePhase().condemned());
}
