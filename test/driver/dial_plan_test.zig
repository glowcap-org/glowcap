//! `driver_core.planDial` / `planAccept`: the pure transport dispatch,
//! designator validation, host:port resolution, and reachability decision the
//! bindings share. Every arm is covered here so a binding that routes through
//! the planner inherits proven behavior, and the borrow contract (plan views
//! alias the caller's input) is pinned so the collapse stays zero-copy.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const transport = glowcap.ocapn.model.transport;

const planDial = driver.core.planDial;
const planDialProfile = driver.core.planDialProfile;
const planAccept = driver.core.planAccept;
const Shape = driver.core.DialShape;

// A canonical 64-hex Ed25519 key designator, the clear-keyed-tcp / iroh designator.
const key_designator = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
// The same key as a sealed transport names it: the key, then the 64-hex
// fingerprint of the peer's ML-DSA-87 key (ADR-0082).
const sealed_designator = key_designator ++ "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";

test "planDial tcp: designator is the host:port" {
    const plan = try planDial(transport.tcp, "127.0.0.1:9000", "", .redeem);
    try std.testing.expectEqual(Shape.host_port, std.meta.activeTag(plan));
    try std.testing.expectEqualStrings("127.0.0.1", plan.host_port.host);
    try std.testing.expectEqual(@as(u16, 9000), plan.host_port.port);
}

test "provider profile plans an extension without a first-party symbol branch" {
    const plan = try planDialProfile(.{
        .symbol = "private-noise-stream",
        .designator_scheme = .key,
        .address_source = .direct_addresses_hint,
        .dial_shape = .host_port,
        .sealed_channel = true,
    }, sealed_designator, "10.0.0.8:4040", .redeem);
    try std.testing.expectEqual(Shape.host_port, std.meta.activeTag(plan));
    try std.testing.expectEqualStrings("10.0.0.8", plan.host_port.host);
    try std.testing.expectEqual(@as(u16, 4040), plan.host_port.port);
}

test "planDial tcp: bracketed IPv6 designator keeps its address" {
    const plan = try planDial(transport.tcp, "[::1]:9000", "", .redeem);
    try std.testing.expectEqualStrings("::1", plan.host_port.host);
    try std.testing.expectEqual(@as(u16, 9000), plan.host_port.port);
}

test "planDial tcp: a non-host:port designator is a typed refusal" {
    try std.testing.expectError(error.DesignatorNotHostPort, planDial(transport.tcp, key_designator, "", .redeem));
}

test "planDial clear-keyed-tcp: host:port rides the hint, the key stays the designator" {
    const hint = "10.0.0.5:8000";
    const plan = try planDial(transport.clear_keyed_tcp, key_designator, hint, .redeem);
    try std.testing.expectEqual(Shape.host_port, std.meta.activeTag(plan));
    try std.testing.expectEqualStrings("10.0.0.5", plan.host_port.host);
    try std.testing.expectEqual(@as(u16, 8000), plan.host_port.port);
    // Borrow contract: the resolved host aliases the caller's hint buffer, no copy.
    try std.testing.expect(plan.host_port.host.ptr == hint.ptr);
}

test "planDial clear-keyed-tcp: a multi-address hint dials the first entry, trimmed" {
    const plan = try planDial(transport.clear_keyed_tcp, key_designator, "10.0.0.1:1 , 10.0.0.2:2", .redeem);
    try std.testing.expectEqualStrings("10.0.0.1", plan.host_port.host);
    try std.testing.expectEqual(@as(u16, 1), plan.host_port.port);
}

test "planDial clear-keyed-tcp: no hint is MissingDirectAddressesHint" {
    try std.testing.expectError(error.MissingDirectAddressesHint, planDial(transport.clear_keyed_tcp, key_designator, "", .redeem));
}

test "planDial clear-keyed-tcp: a hint that is only separators is MissingDirectAddressesHint" {
    try std.testing.expectError(error.MissingDirectAddressesHint, planDial(transport.clear_keyed_tcp, key_designator, " ,x", .redeem));
}

test "planDial clear-keyed-tcp: a first entry that is not host:port is DesignatorNotHostPort" {
    try std.testing.expectError(error.DesignatorNotHostPort, planDial(transport.clear_keyed_tcp, key_designator, "notanaddress", .redeem));
}

test "planDial clear-keyed-tcp: a non-key designator is DesignatorNotPeerKey before host:port" {
    try std.testing.expectError(error.DesignatorNotPeerKey, planDial(transport.clear_keyed_tcp, "127.0.0.1:9000", "10.0.0.5:8000", .redeem));
}

test "planDial iroh: a non-key designator is DesignatorNotPeerKey" {
    try std.testing.expectError(error.DesignatorNotPeerKey, planDial(transport.iroh, "not-a-node-id", "", .{ .explicit = 1 }));
}

test "planDial iroh redeem: a hint takes the relay-less direct posture" {
    const hint = "1.2.3.4:5,6.7.8.9:10";
    const plan = try planDial(transport.iroh, key_designator, hint, .redeem);
    try std.testing.expectEqual(Shape.peer_id, std.meta.activeTag(plan));
    try std.testing.expectEqualStrings(hint, plan.peer_id.addresses);
    try std.testing.expect(plan.peer_id.addresses.ptr == hint.ptr); // verbatim, no copy
    try std.testing.expect(plan.peer_id.reach == .direct);
}

test "planDial iroh redeem: no hint takes the node's configured posture" {
    const plan = try planDial(transport.iroh, key_designator, "", .redeem);
    try std.testing.expectEqual(Shape.peer_id, std.meta.activeTag(plan));
    try std.testing.expect(plan.peer_id.reach == .configured);
}

test "planDial iroh connect: the caller's posture is used verbatim" {
    const plan = try planDial(transport.iroh, key_designator, "", .{ .explicit = 2 });
    try std.testing.expect(plan.peer_id.reach == .explicit);
    try std.testing.expectEqual(@as(u32, 2), plan.peer_id.reach.explicit);
}

test "planDial iroh connect: no posture is ReachabilityRequired" {
    try std.testing.expectError(error.ReachabilityRequired, planDial(transport.iroh, key_designator, "", .explicit_none));
}

test "planDial: an unknown transport is a typed refusal" {
    try std.testing.expectError(error.UnknownTransport, planDial("x-made-up", "whatever", "", .redeem));
    try std.testing.expectError(error.UnknownTransport, planDial(transport.inproc, "token", "", .redeem));
    try std.testing.expectError(error.UnknownTransport, planDial(transport.id, key_designator, "", .redeem));
}

test "planAccept tcp: signs the accepted address, no hint" {
    const plan = planAccept(.address, "", "127.0.0.1:5000");
    try std.testing.expectEqualStrings("127.0.0.1:5000", plan.designator);
    try std.testing.expectEqualStrings("", plan.direct_addresses_hint);
}

test "planAccept tcp: an absent accepted address signs the unreachable-client placeholder" {
    const plan = planAccept(.address, "", "");
    try std.testing.expectEqualStrings(driver.core.unreachable_client_designator, plan.designator);
    try std.testing.expectEqualStrings("", plan.direct_addresses_hint);
}

test "planAccept key scheme publishes the caller's complete address hint" {
    for ([_][]const u8{ "", "127.0.0.1:7000", "127.0.0.1:7000,[::1]:7001" }) |hint| {
        const plan = planAccept(.key, key_designator, hint);
        try std.testing.expectEqualStrings(key_designator, plan.designator);
        try std.testing.expectEqualStrings(hint, plan.direct_addresses_hint);
    }
}

test "planDial signaling and rendezvous use the built-in profile and require a key" {
    const routes = [_]struct { symbol: []const u8, shape: Shape, name: []const u8, other: []const u8 }{
        .{ .symbol = transport.webrtc, .shape = .signaling, .name = key_designator, .other = sealed_designator },
        .{ .symbol = transport.clear_keyed_relay, .shape = .rendezvous, .name = key_designator, .other = sealed_designator },
        .{ .symbol = transport.noise_relay, .shape = .rendezvous, .name = sealed_designator, .other = key_designator },
    };
    const postures = [_]driver.core.DialPosture{ .redeem, .{ .explicit = 3 }, .explicit_none };
    for (routes) |route| {
        for ([_][]const u8{ "", "1.2.3.4:5" }) |hint| {
            for (postures) |posture| {
                const plan = try planDial(route.symbol, route.name, hint, posture);
                try std.testing.expectEqual(route.shape, std.meta.activeTag(plan));
                // A name of the other profile's width is not this one's.
                try std.testing.expectError(
                    error.DesignatorNotPeerKey,
                    planDial(route.symbol, route.other, hint, posture),
                );
                try std.testing.expectError(
                    error.DesignatorNotPeerKey,
                    planDial(route.symbol, "not-a-key", hint, posture),
                );
            }
        }
    }
}

test "admitDial: a route bundle has no single channel to open" {
    var metadata = transport.Known.tcp.metadata();
    metadata.dial_shape = .route_bundle;
    try std.testing.expectError(error.UnknownTransport, driver.core.admitDial(metadata, "127.0.0.1:9000"));
}

test "admitDial: an address designator demands no key and seals nothing" {
    const admission = try driver.core.admitDial(transport.Known.tcp.metadata(), "127.0.0.1:9000");
    try std.testing.expect(!admission.sealed_channel);
    try std.testing.expect(admission.demanded == null);
}

test "admitDial: a key designator is the partner's durable key to demand" {
    const admission = try driver.core.admitDial(transport.Known.clear_keyed_tcp.metadata(), key_designator);
    const expected = glowcap.crypto.PeerKey.fromDesignator(key_designator).?;
    try std.testing.expect(std.mem.eql(u8, &admission.demanded.?.ed25519.bytes, &expected.bytes));
}

test "admitDial: a malformed key designator is refused before anything is minted" {
    try std.testing.expectError(error.InvalidAddress, driver.core.admitDial(transport.Known.clear_keyed_tcp.metadata(), "not-a-key"));
}

test "admitDial: a sealed transport says so" {
    const admission = try driver.core.admitDial(transport.Known.noise_tcp.metadata(), sealed_designator);
    try std.testing.expect(admission.sealed_channel);
    try std.testing.expect(admission.demanded.?.ml_dsa_fingerprint != null);
    try std.testing.expectError(error.InvalidAddress, driver.core.admitDial(transport.Known.noise_tcp.metadata(), key_designator));
    try std.testing.expectError(error.InvalidAddress, driver.core.admitDial(transport.Known.clear_keyed_tcp.metadata(), sealed_designator));
}
