//! `glowcap_host_session_open_pending_dial` and `glowcap_host_dialed`
//! refusals: each names its cause in the return code and leaves its out slot
//! as the caller set it. A refusal for lack of memory leaves the action open:
//! the same call succeeds later, and `glowcap_host_dial_failed` settles it now.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");

const harness = @import("harness.zig");
const CountingHost = @import("../../support/c_abi_counting_alloc.zig").CountingHost;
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

/// A Host that takes its memory from `counting`.
fn newCountedHost(counting: *CountingHost, out_context: *?*c.GlowcapContext) !?*cd.GlowcapHost {
    const spec = counting.spec();
    try expectOk(c.glowcap_context_new_with_allocator(&spec, out_context));
    const seed = harness.hostSeed(0x79);
    var host: ?*cd.GlowcapHost = null;
    try expectOk(cd.glowcap_host_new_in(out_context.*, &seed, seed.len, harness.frame_cap, 1, c.GLOWCAP_CODEC_SYRUP, c.GLOWCAP_CAPTP_V1_0, c.GLOWCAP_FEATURE_FULL, 0, 1, &host));
    return host;
}

test "a dial refused for memory is settled by dial_failed, which breaks its waiter" {
    var counting: CountingHost = .{};
    var context: ?*c.GlowcapContext = null;
    defer c.glowcap_context_release(context);
    const host = try newCountedHost(&counting, &context);
    defer _ = cd.glowcap_host_release(host);

    const uri = "ocapn://127.0.0.1%3A7336.tcp/s/d2lkZ2V0";
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_enliven(host, uri, uri.len, &vow));
    var dials = Dials{};
    var watches = Watches{};
    var broken: harness.CapturedSettle = .{};
    watches.add(host, vow, &broken);
    _ = try drainActions(&.{host}, &dials, &watches);
    const dial = dials.items[0];

    counting.fail_allocations = true;
    var session: ?*cd.GlowcapHostSession = untouched;
    const opened = cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &session);
    // Giving the last route up needs no memory of its own.
    const failed = cd.glowcap_host_dial_failed(host, dial.ticket, dial.route_index, @backingInt(c.RouteFailure.peer_unreachable), "no memory", 9);
    counting.fail_allocations = false;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, opened);
    try std.testing.expectEqual(@as(?*cd.GlowcapHostSession, untouched), session);
    try expectOk(failed);

    _ = try drainActions(&.{host}, &dials, &watches);
    try std.testing.expectEqual(.failed, broken.kind);
}

test "each dial call refused for memory succeeds when it is made again" {
    var counting: CountingHost = .{};
    var context: ?*c.GlowcapContext = null;
    defer c.glowcap_context_release(context);
    const host = try newCountedHost(&counting, &context);
    defer _ = cd.glowcap_host_release(host);
    const partner = try newHost(0x7a);
    defer _ = cd.glowcap_host_release(partner);
    const dial = try issueDial(host, "ocapn://127.0.0.1%3A7337.tcp/s/d2lkZ2V0");

    var session: ?*cd.GlowcapHostSession = untouched;
    counting.fail_allocations = true;
    const refused_open = cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &session);
    counting.fail_allocations = false;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, refused_open);
    try expectOk(cd.glowcap_host_session_open_pending_dial(host, dial.ticket, dial.route_index, &session));
    try harness.setAdvertisedLocator(partner, harness.tcpLocator("127.0.0.1:7337"));
    var accepted: ?*cd.GlowcapHostSession = null;
    try expectOk(harness.openAccepted(partner, "tcp", 3, &accepted));
    const hosts = [_]?*cd.GlowcapHost{ host, partner };
    const pair: harness.Pair = .{ .a = session, .b = accepted };
    var dials = Dials{};
    var watches = Watches{};
    try harness.pump(&hosts, &.{pair}, &dials, &watches);

    const unset: u8 = 0xa5;
    var adopted: u8 = unset;
    counting.fail_allocations = true;
    const refused = cd.glowcap_host_dialed(host, dial.ticket, dial.route_index, session, &adopted);
    counting.fail_allocations = false;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, refused);
    try std.testing.expectEqual(unset, adopted);
    try expectOk(cd.glowcap_host_dialed(host, dial.ticket, dial.route_index, session, &adopted));
    try std.testing.expectEqual(@as(u8, 1), adopted);
}
