//! Locator resolution for the completion-backed relay transport, which selects
//! the relay target. The completion backend owns channel acquisition and
//! WebSocket I/O after resolution.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const tcp = @import("../../tcp.zig");
const route = @import("../route.zig");

const crypto = @import("crypto");
const transport_name = model.transport.keyed_relay;

/// Dial target for a completion loop that can keep ordinary TCP and relay
/// outbound dials on one backend.
pub const LoopConnectTarget = union(enum) {
    tcp: std.Io.net.IpAddress,
    keyed_relay: struct {
        /// The rendezvous id: the hex of the answering Host's Ed25519 key.
        designator: []const u8,
        relay: ?route.RelayUrl,
    },
};

/// Locator grammar for a relay completion loop. The deployment relay URL is
/// backend configuration rather than locator identity. A validated route hint
/// may select a different relay for one dial.
pub const DialResolver = struct {
    pub fn resolve(locator: model.PeerLocator) tcp.Error!LoopConnectTarget {
        if (relayProfile(locator.transport)) |profile| {
            return .{ .keyed_relay = .{
                .designator = rendezvousId(profile, locator.designator) orelse return error.InvalidAddress,
                .relay = route.relayHint(locator.hints) catch return error.InvalidAddress,
            } };
        }
        return .{ .tcp = try tcp.DialResolver.resolve(locator) };
    }
};

/// The profile of a transport a relay carries, or null for any other.
pub fn relayProfile(transport: []const u8) ?model.transport.Metadata {
    const known = model.transport.parseKnown(transport) orelse return null;
    return switch (known) {
        .keyed_relay, .noise_relay => known.metadata(),
        else => null,
    };
}

/// The id a relay routes `designator` by, or null when it is not the durable
/// name `profile` takes. A listener registers its Ed25519 key's hex and a
/// dialer asks for the same, so the id is the name's first 64 characters and
/// a relay learns nothing of a sealed name's fingerprint (ADR-0082).
pub fn rendezvousId(profile: model.transport.Metadata, designator: []const u8) ?[]const u8 {
    if (profile.durableName(designator) == null) return null;
    return designator[0..crypto.PeerKey.designator_len];
}
