//! `glowcap_host_session_open_pending_dial` and `glowcap_host_dialed`
//! refusals: each names its cause in the return code and leaves its out slot
//! as the caller set it.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");

const harness = @import("harness.zig");
const Dials = harness.Dials;
const Watches = harness.Watches;
const close_cancel = harness.close_cancel;
const drainActions = harness.drainActions;
const expectOk = harness.expectOk;
const newHost = harness.newHost;

/// A value no successful open produces, so a refusal that wrote the slot fails
/// the comparison.
const untouched: *cd.GlowcapHostSession = @ptrFromInt(0x1000);

/// Enliven a sturdyref on `host` and return the one DIAL action it issued.
fn issueDial(host: ?*cd.GlowcapHost, uri: []const u8) !harness.ParkedDial {
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_enliven(host, uri.ptr, uri.len, &vow));
    var dials = Dials{};
    var watches = Watches{};
    _ = try drainActions(&.{host}, &dials, &watches);
    try std.testing.expectEqual(@as(usize, 1), dials.len);
    return dials.items[0];
}

test "open_pending_dial on a terminating host returns CLOSED" {
    const host = try newHost(0x74);
    defer _ = cd.glowcap_host_release(host);
    const dial = try issueDial(host, "ocapn://127.0.0.1%3A7332.tcp/s/d2lkZ2V0");

    try expectOk(cd.glowcap_host_close(host, &close_cancel, 100));
    var phase: u32 = undefined;
    try expectOk(cd.glowcap_host_lifecycle_state(host, &phase));
    try std.testing.expect(phase == cd.GLOWCAP_LIFECYCLE_TERMINATING or phase == cd.GLOWCAP_LIFECYCLE_CLOSED);

    var session: ?*cd.GlowcapHostSession = untouched;
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &session));
    try std.testing.expectEqual(@as(?*cd.GlowcapHostSession, untouched), session);
}

test "open_pending_dial refuses a ticket whose dial already failed" {
    const host = try newHost(0x75);
    defer _ = cd.glowcap_host_release(host);
    const dial = try issueDial(host, "ocapn://127.0.0.1%3A7333.tcp/s/d2lkZ2V0");
    try expectOk(cd.glowcap_host_dial_failed(
        host,
        dial.ticket,
        dial.route_index,
        @backingInt(c.RouteFailure.peer_unreachable),
        "unreachable",
        11,
    ));

    var session: ?*cd.GlowcapHostSession = untouched;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &session));
    try std.testing.expectEqual(@as(?*cd.GlowcapHostSession, untouched), session);
}

test "open_pending_dial refuses a second session for one route" {
    const host = try newHost(0x76);
    defer _ = cd.glowcap_host_release(host);
    const dial = try issueDial(host, "ocapn://127.0.0.1%3A7334.tcp/s/d2lkZ2V0");

    var first: ?*cd.GlowcapHostSession = null;
    try expectOk(cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &first));
    defer _ = cd.glowcap_host_session_release(first);
    try std.testing.expect(first != null);

    var second: ?*cd.GlowcapHostSession = untouched;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &second));
    try std.testing.expectEqual(@as(?*cd.GlowcapHostSession, untouched), second);
}

test "dialed refusals leave out_adopted as the caller set it" {
    const host = try newHost(0x77);
    defer _ = cd.glowcap_host_release(host);
    const other = try newHost(0x78);
    defer _ = cd.glowcap_host_release(other);
    const dial = try issueDial(host, "ocapn://127.0.0.1%3A7335.tcp/s/d2lkZ2V0");

    var session: ?*cd.GlowcapHostSession = null;
    try expectOk(cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &session));
    defer _ = cd.glowcap_host_session_release(session);
    var foreign: ?*cd.GlowcapHostSession = null;
    try expectOk(harness.openAccepted(other, "tcp", 3, &foreign));
    defer _ = cd.glowcap_host_session_release(foreign);

    const unset: u8 = 0xa5;
    var adopted: u8 = unset;
    try std.testing.expectEqual(c.GLOWCAP_ERR_NULL_POINTER, cd.glowcap_host_dialed(host, dial.ticket, dial.route_index, null, &adopted));
    try std.testing.expectEqual(unset, adopted);
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_dialed(host, dial.ticket, dial.route_index, foreign, &adopted));
    try std.testing.expectEqual(unset, adopted);
    // The route's own session before its handshake completes.
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_dialed(host, dial.ticket, dial.route_index, session, &adopted));
    try std.testing.expectEqual(unset, adopted);
}
