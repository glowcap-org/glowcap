//! A refused `glowcap_host_session_open_dialed_locator` or
//! `glowcap_host_session_open_accepted` leaves the advertised locators and
//! their selection as they were before the call, so a retry meets the same
//! state and the same refusal.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");

const harness = @import("harness.zig");
const expectOk = harness.expectOk;
const Advertised = harness.Advertised;

const tcp = "tcp";
const tcp_designator = "127.0.0.1:7001";

/// A one-session Host holding that session, so every later open refuses at
/// the mint, after its locator default ran.
fn fullHost(seed: u8) !?*cd.GlowcapHost {
    const raw = try harness.newHost(seed);
    errdefer _ = cd.glowcap_host_release(raw);
    var limits = harness.sessionLimitOptions(0, 0, 0, 0);
    limits.max_sessions = 1;
    try expectOk(cd.glowcap_host_set_session_limits(raw, &limits));
    var held: ?*cd.GlowcapHostSession = null;
    try expectOk(harness.openAccepted(raw, tcp, tcp.len, &held));
    try expectOk(cd.glowcap_host_remove_advertised_locator(raw, tcp, tcp.len));
    return raw;
}

fn openDialedTcp(raw: ?*cd.GlowcapHost) i32 {
    var session: ?*cd.GlowcapHostSession = null;
    return harness.openDialed(raw, tcp, tcp.len, tcp_designator, tcp_designator.len, &session);
}

fn openAcceptedTcp(raw: ?*cd.GlowcapHost) i32 {
    var session: ?*cd.GlowcapHostSession = null;
    return harness.openAccepted(raw, tcp, tcp.len, &session);
}

/// Twice per verb: the refusal, then the state as it was before the call.
fn expectRefusedOpensRestore(raw: ?*cd.GlowcapHost) !void {
    const before = try Advertised.read(raw);
    inline for (.{ openDialedTcp, openAcceptedTcp }) |open| {
        for (0..2) |_| {
            try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, open(raw));
            try before.expectEqual(&try Advertised.read(raw));
        }
    }
}

test "a refused session open leaves an empty advertised catalog empty" {
    const raw = try fullHost(0x91);
    defer _ = cd.glowcap_host_release(raw);
    const empty: Advertised = .{ .tcp = .{}, .selected = .{} };
    try empty.expectEqual(&try Advertised.read(raw));
    try expectRefusedOpensRestore(raw);
}

test "a refused session open keeps another transport's selection and adds no route" {
    const raw = try fullHost(0x92);
    defer _ = cd.glowcap_host_release(raw);
    try harness.ensureAdvertisedLocator(raw, "clear-keyed-tcp");
    const before = try Advertised.read(raw);
    try std.testing.expect(before.tcp.slice() == null);
    try std.testing.expectEqualStrings("clear-keyed-tcp", before.selected.slice().?);
    try expectRefusedOpensRestore(raw);
}

test "a refused session open keeps a tcp route that was advertised and selected" {
    const raw = try fullHost(0x93);
    defer _ = cd.glowcap_host_release(raw);
    try harness.ensureAdvertisedLocator(raw, tcp);
    const before = try Advertised.read(raw);
    try std.testing.expect(before.tcp.slice() != null);
    try std.testing.expectEqualStrings(tcp, before.selected.slice().?);
    try expectRefusedOpensRestore(raw);
}

test "a refused session open keeps a tcp route that was advertised but not selected" {
    const raw = try fullHost(0x94);
    defer _ = cd.glowcap_host_release(raw);
    try harness.ensureAdvertisedLocator(raw, "clear-keyed-tcp");
    try harness.ensureAdvertisedLocator(raw, tcp);
    const before = try Advertised.read(raw);
    try std.testing.expect(before.tcp.slice() != null);
    try std.testing.expectEqualStrings("clear-keyed-tcp", before.selected.slice().?);
    try expectRefusedOpensRestore(raw);
}

test "a refused session open keeps a tcp route that was advertised while nothing was selected" {
    const raw = try fullHost(0x95);
    defer _ = cd.glowcap_host_release(raw);
    try harness.ensureAdvertisedLocator(raw, "clear-keyed-tcp");
    try harness.ensureAdvertisedLocator(raw, tcp);
    try expectOk(cd.glowcap_host_remove_advertised_locator(raw, "clear-keyed-tcp", "clear-keyed-tcp".len));
    const before = try Advertised.read(raw);
    try std.testing.expect(before.tcp.slice() != null);
    try std.testing.expect(before.selected.slice() == null);
    try expectRefusedOpensRestore(raw);
}
