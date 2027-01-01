//! OCapN transport symbols and the shared locator-hint name.
//!
//! These are locator vocabulary, not I/O: every netlayer resident and the
//! sans-io driver (`driver_core.vocab`) must use the same bytes. Residents
//! derive `transport_name` and locator posture from `Known.metadata`. Keeping
//! those facts here, under `model`, which both `net` and `driver_core` may
//! import, prevents parallel registries across the I/O ban.

const std = @import("std");

const crypto = @import("crypto");

/// What a transport's locator designator means. The locator vocabulary owns
/// this distinction because handshake admission and netlayer dispatch must
/// interpret the same transport symbol identically.
pub const DesignatorScheme = enum { address, key };

/// Where a host-port realization obtains its dial address. This is locator
/// grammar, not an I/O backend choice: TCP uses it, and an extension transport
/// with the same locator shape can use it without claiming to be TCP.
pub const AddressSource = enum { none, designator, direct_addresses_hint };

/// The host-integration shape required to open a locator. This classifies the
/// authority an adapter needs without selecting a concrete implementation.
pub const DialShape = enum { unsupported, host_port, peer_id, signaling, rendezvous, route_bundle };

/// How a transport presents CapTP frames to the host once the channel exists.
/// Byte streams need ADR-0012's outer Syrup byte-string envelope. Transports
/// that preserve message boundaries carry one bare codec frame per message.
pub const WireFraming = enum(u1) { byte_stream, message };

pub const Metadata = struct {
    symbol: []const u8,
    designator_scheme: DesignatorScheme,
    address_source: AddressSource = .none,
    dial_shape: DialShape = .unsupported,
    sealed_channel: bool = false,
    wire_framing: WireFraming = .byte_stream,
    /// Maximum single transport packet payload. Zero means the transport adds
    /// no packet cap below the session's frame cap.
    max_packet_bytes: usize = 0,

    pub fn eql(left: Metadata, right: Metadata) bool {
        return std.mem.eql(u8, left.symbol, right.symbol) and
            left.designator_scheme == right.designator_scheme and
            left.address_source == right.address_source and
            left.dial_shape == right.dial_shape and
            left.sealed_channel == right.sealed_channel and
            left.wire_framing == right.wire_framing and
            left.max_packet_bytes == right.max_packet_bytes;
    }

    /// The durable name `designator` carries under this profile, or null when
    /// the scheme names no key or the length is not the profile's (ADR-0082).
    /// A sealed profile takes a key and an ML-DSA fingerprint, and every
    /// other key profile takes a key alone. No other code parses a key
    /// designator.
    pub fn durableName(self: Metadata, designator: []const u8) ?crypto.DurableName {
        if (self.designator_scheme != .key) return null;
        const name = crypto.DurableName.fromDesignator(designator) orelse return null;
        if ((name.ml_dsa_fingerprint != null) != self.sealed_channel) return null;
        return name;
    }

    pub fn provesKeyDesignator(self: Metadata) bool {
        if (self.designator_scheme != .key) return false;
        return self.sealed_channel or self.dial_shape == .peer_id or self.dial_shape == .signaling;
    }
};

/// The transport symbols whose locator semantics glowcap defines. Extensions
/// remain legal at runtime, but the exhaustive metadata switch gives each
/// first-party symbol exactly one policy definition.
pub const Known = enum {
    tcp,
    onion,
    clear_keyed_tcp,
    inproc,
    iroh,
    clear_keyed_relay,
    webrtc,
    noise_tcp,
    noise_relay,
    id,

    pub fn metadata(self: Known) Metadata {
        return switch (self) {
            .tcp => .{ .symbol = "tcp", .designator_scheme = .address, .address_source = .designator, .dial_shape = .host_port },
            .onion => .{ .symbol = "onion", .designator_scheme = .address },
            .clear_keyed_tcp => .{ .symbol = "clear-keyed-tcp", .designator_scheme = .key, .address_source = .direct_addresses_hint, .dial_shape = .host_port },
            .inproc => .{ .symbol = "inproc", .designator_scheme = .address },
            .iroh => .{ .symbol = "iroh", .designator_scheme = .key, .dial_shape = .peer_id },
            .clear_keyed_relay => .{ .symbol = "clear-keyed-relay", .designator_scheme = .key, .dial_shape = .rendezvous },
            .webrtc => .{ .symbol = "webrtc", .designator_scheme = .key, .dial_shape = .signaling, .wire_framing = .message, .max_packet_bytes = 16 * 1024 },
            .noise_tcp => .{ .symbol = "noise-tcp", .designator_scheme = .key, .address_source = .direct_addresses_hint, .dial_shape = .host_port, .sealed_channel = true },
            .noise_relay => .{ .symbol = "noise-relay", .designator_scheme = .key, .dial_shape = .rendezvous, .sealed_channel = true },
            .id => .{ .symbol = "id", .designator_scheme = .key, .dial_shape = .route_bundle },
        };
    }
};

comptime {
    const values = std.enums.values(Known);
    for (values, 0..) |known, i| {
        const left = known.metadata();
        if (left.symbol.len == 0) @compileError("a transport symbol cannot be empty");
        for (values[i + 1 ..]) |other| {
            const right = other.metadata();
            if (std.mem.eql(u8, left.symbol, right.symbol))
                @compileError("transport metadata contains a duplicate symbol");
        }
    }
}

pub fn parseKnown(symbol: []const u8) ?Known {
    inline for (std.enums.values(Known)) |known| {
        if (std.mem.eql(u8, symbol, known.metadata().symbol)) return known;
    }
    return null;
}

pub const SymbolError = error{InvalidTransportSymbol};

/// Validate the OCapN peer-locator transport symbol. The locator grammar uses
/// the final `.` as its designator/transport separator and the Syrup form
/// explicitly forbids `.` inside the transport symbol.
/// A symbol is text on the wire, so bytes that are not UTF-8 are refused too.
pub fn validateSymbol(symbol: []const u8) SymbolError!void {
    if (symbol.len == 0 or std.mem.findScalar(u8, symbol, '.') != null or !std.unicode.utf8ValidateSlice(symbol))
        return error.InvalidTransportSymbol;
}

/// Expand the portable provider claim into this model's complete metadata.
/// Provider ABIs need only carry the locator-level facts every implementation
/// shares. First-party dial planning remains canonical here and extensions
/// retain the conservative defaults they declared.
pub fn metadataFromClaim(
    symbol: []const u8,
    designator_scheme: DesignatorScheme,
    sealed_channel: bool,
    wire_framing: WireFraming,
    max_packet_bytes: usize,
) (SymbolError || error{TransportSemanticsConflict})!Metadata {
    try validateSymbol(symbol);
    if (parseKnown(symbol)) |known| {
        const metadata = known.metadata();
        if (metadata.designator_scheme != designator_scheme or
            metadata.sealed_channel != sealed_channel or
            metadata.wire_framing != wire_framing or
            metadata.max_packet_bytes != max_packet_bytes)
            return error.TransportSemanticsConflict;
        return metadata;
    }
    return .{
        .symbol = symbol,
        .designator_scheme = designator_scheme,
        .sealed_channel = sealed_channel,
        .wire_framing = wire_framing,
        .max_packet_bytes = max_packet_bytes,
    };
}

/// Plain TCP: designator is `host:port` (cleartext conformance transport).
pub const tcp = Known.tcp.metadata().symbol;

/// Tor onion service: designator is the version 3 service id, without its
/// `.onion` suffix, which the locator's transport label supplies. The one
/// transport symbol the OCapN draft standardizes, and the one upstream Spritely
/// Goblins ships (ADR-0042).
///
/// The designator stays an address even though a version 3 service id encodes an
/// Ed25519 public key. Tor's rendezvous handshake proves the far end holds that
/// key, but what the key names is the rendezvous service. The CapTP peer is
/// whoever holds the local endpoint the service forwards to. ADR-0042 derives
/// this, and the pinned Goblins dials and is dialed on the same reading.
pub const onion = Known.onion.metadata().symbol;

/// Cleartext TCP. The Ed25519 key names the intended peer. It proves no
/// identity. The socket address rides the `direct-addresses` hint (ADR-0028).
pub const clear_keyed_tcp = Known.clear_keyed_tcp.metadata().symbol;

/// In-process pipes: designator is a switchboard name, no sockets.
pub const inproc = Known.inproc.metadata().symbol;

/// Iroh encrypted QUIC: designator is the endpoint node id (Ed25519 key).
pub const iroh = Known.iroh.metadata().symbol;

/// Cleartext relay rendezvous (ADR-0034). A peer holds a socket open at
/// the relay under an Ed25519 key. The relay uses that key for routing,
/// can read and change the stream, and provides no proof of peer identity.
pub const clear_keyed_relay = Known.clear_keyed_relay.metadata().symbol;

/// WebRTC DataChannel: designator is the peer's Ed25519 key, and the offer,
/// answer, and ICE candidates that bring the channel up ride a signaling
/// capability rather than a dialable address (ADR-0035).
pub const webrtc = Known.webrtc.metadata().symbol;

/// Noise-sealed TCP (ADR-0041). The designator combines the Ed25519 key
/// and ML-DSA-87 fingerprint (ADR-0082). The socket address rides the
/// `direct-addresses` hint. The handshake finishes before CapTP starts.
pub const noise_tcp = Known.noise_tcp.metadata().symbol;

/// Noise over a relay (ADR-0041). The designator is the same as for
/// `noise-tcp`. The relay routes on the Ed25519 key and forwards ciphertext.
/// The Host or completion backend owns the sealed channel.
pub const noise_relay = Known.noise_relay.metadata().symbol;

/// Transport-independent peer identity: the designator is the durable public
/// key and concrete carrier locators ride the transport-owned route hint below.
pub const id = Known.id.metadata().symbol;

/// Locator hint entry name that carries dial addresses when the designator is
/// a key (`clear-keyed-tcp`, `iroh`).
pub const hint_direct_addresses = "direct-addresses";

/// Locator hint entry name carrying an ordered, pipe-separated list of complete
/// peer URIs to try after the locator carrying this hint. Pipe is outside the
/// URI query safe set, so a pipe inside a nested locator remains percent-encoded
/// and cannot become a list boundary after outer URI decoding. The value is
/// routing advice, not peer identity: the recipient owns the fallback policy
/// and the exporter locator remains the signed authority for the redeem.
pub const hint_alt_locators = "alt-locators";

/// Id route-bundle hint. The name is transport-local: only `id` interprets it,
/// and `model.route_bundle` owns its parser.
pub const hint_via = "via";

/// Hint entry names that carry a peer's preferred wire profile: the CapTP
/// version as `CaptpVersion.hintToken`, the codec as `CodecId.hintToken`, and
/// the optional feature set as a comma-separated list of `FeatureSet` field
/// names. A token for a version or codec glowcap owns carries this build's
/// own-wire fingerprint (ADR-0001), and a token this build does not write
/// reads as the baseline on its axis.
///
/// They ride the locator a hello signs, the sender's own `acceptable_location`
/// beside `direct-addresses`, so a peer states its profile the same way it
/// states its addresses, and both ends do it symmetrically. On the locator a
/// dialer was handed they are read once, as knowledge rather than as a
/// preference: their presence on an onion address marks the acceptor as
/// glowcap (ADR-0042), and the settle still runs off the two hellos alone.
///
/// Three names because the axes are independent: a peer that understands one
/// settles that axis and takes the baseline on the other.
///
/// The version cannot go in the version field itself. A Goblins vat aborts on
/// any version string but its own, so stating a preference there would refuse
/// every partner that did not already share it. A hint is ignorable, which is
/// the property needed.
pub const hint_captp_version = "glowcap/captp-version";
pub const hint_codec = "glowcap/codec";
pub const hint_features = "glowcap/features";

pub fn isProfileHintName(name: []const u8) bool {
    return std.mem.eql(u8, name, hint_captp_version) or
        std.mem.eql(u8, name, hint_codec) or
        std.mem.eql(u8, name, hint_features);
}
