//! Host transport semantics and advertised-route configuration.
//!
//! The Host retains the state. This internal owner validates immutable
//! transport profiles and projects/selects the complete locators its sessions
//! advertise. The supported verbs remain direct aliases on `Host`.

const std = @import("std");

const model = @import("model");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const dial_plan = @import("../dial_plan.zig");
const sessions = @import("../sessions.zig");
const vocab = @import("../vocab.zig");
const admission = @import("admission.zig");

const Host = host_mod.Host;
const HostError = host_mod.HostError;
const crypto = @import("crypto");
const sealed = @import("sealed");

/// Complete one advertised locator with this Host's profile and identity
/// policy, returning caller-owned storage. This is the preparation edge
/// used when another owner must project the exact value the Host retains.
pub fn prepareAdvertisedLocator(
    self: *Host,
    allocator: std.mem.Allocator,
    locator: model.PeerLocator,
) !model.PeerLocator {
    var hint_storage: engine.Peer.HelloHints = .{};
    defer hint_storage.deinit(self.allocator);
    const complete = try borrowPreparedAdvertisedLocator(self, locator, &hint_storage);
    return model.clonePeerLocator(allocator, complete);
}

/// Internal preparation borrows input bytes and caller-owned hint scratch
/// through Node retention. No input is used after the Node replaces its row.
/// Its single deep copy therefore also protects aliased catalog input.
/// Public owned preparation copies because its result outlives both borrows.
pub fn borrowPreparedAdvertisedLocator(
    self: *Host,
    locator: model.PeerLocator,
    hint_storage: *engine.Peer.HelloHints,
) !model.PeerLocator {
    try admission.admitConfigurationMutation(self);
    const profile = try self.transportProfile(locator.transport);
    if (profile.dial_shape == .route_bundle) return error.UnknownTransport;
    if (profile.designator_scheme == .key)
        try sessions.refuseUnheldIdentity(self, profile, locator.designator);
    return hint_storage.extend(self.allocator, locator, .{
        .captp_version = self.opts.captp_version,
        .codec = self.opts.codec,
        .features = self.opts.features,
    }, false);
}

/// Retain an already prepared locator without changing acceptable-location
/// policy. The caller retains ownership. The node deep-copies it.
pub fn retainPreparedAdvertisedLocator(self: *Host, locator: model.PeerLocator) !void {
    try admission.admitConfigurationMutation(self);
    try self.node.retainAdvertisedLocator(locator);
}

/// Complete and retain a route without selecting it.
pub fn retainAdvertisedLocator(self: *Host, locator: model.PeerLocator) !void {
    var hint_storage: engine.Peer.HelloHints = .{};
    defer hint_storage.deinit(self.allocator);
    const complete = try borrowPreparedAdvertisedLocator(self, locator, &hint_storage);
    try self.node.retainAdvertisedLocator(complete);
}

/// Publish and select this node's complete acceptable location. The node
/// retains snapshots for other transports so deployment policy can select
/// a different route later (ADR-0028).
pub fn setAdvertisedLocator(self: *Host, locator: model.PeerLocator) !void {
    var hint_storage: engine.Peer.HelloHints = .{};
    defer hint_storage.deinit(self.allocator);
    const complete = try borrowPreparedAdvertisedLocator(self, locator, &hint_storage);
    try self.node.setAdvertisedLocator(complete);
}

/// Retain the dial-only default for `transport` once, if an adapter has
/// not already supplied a complete locator. This does not displace an
/// acceptable location already selected for another transport. It becomes
/// the selection only when the node has none. Key transports use this
/// node's public key. Address transports use the unreachable-client
/// placeholder. A reachable adapter must publish its complete locator.
pub fn ensureAdvertisedLocator(self: *Host, transport: []const u8) !void {
    try admission.admitConfigurationMutation(self);
    return ensureDialAdvertisedLocator(self, transport);
}

/// Supply the default for an already-admitted dial effect.
pub fn ensureDialAdvertisedLocator(self: *Host, transport: []const u8) !void {
    const profile = try self.transportProfile(transport);
    if (profile.dial_shape == .route_bundle) return error.UnknownTransport;
    var key_designator: [crypto.DurableName.max_designator_len]u8 = undefined;
    const designator = switch (profile.designator_scheme) {
        .key => (try ownDurableName(self, profile)).writeDesignator(&key_designator),
        .address => vocab.unreachable_client_designator,
    };
    var hint_storage: engine.Peer.HelloHints = .{};
    defer hint_storage.deinit(self.allocator);
    const complete = try hint_storage.extend(self.allocator, .hintless(transport, designator), .{
        .captp_version = self.opts.captp_version,
        .codec = self.opts.codec,
        .features = self.opts.features,
    }, false);
    try self.node.ensureAdvertisedLocator(complete);
}

/// Ensure an accepted session will have an acceptable location without
/// displacing deployment policy. Resolves what this accept would sign
/// (`dial_plan.planAccept`), completes it, and retains it, selecting it only
/// when nothing is selected yet. An explicitly set advertised locator (a
/// rendezvous route carrying its relay hint, a published address) is the
/// deployment's claim of reachability. An accept that overwrote it with the
/// listener-derived fallback would strip the hints a handoff recipient needs
/// to dial this peer back.
pub fn ensureAcceptAdvertisedLocator(
    self: *Host,
    scheme: model.transport.DesignatorScheme,
    server_designator: []const u8,
    accepted_local_addr: []const u8,
    transport: []const u8,
) !void {
    if ((try self.transportProfile(transport)).dial_shape == .route_bundle)
        return error.UnknownTransport;
    const plan = dial_plan.planAccept(scheme, server_designator, accepted_local_addr);
    var hint_buf: [1]model.HintEntry = undefined;
    const candidate: model.PeerLocator = .{
        .transport = transport,
        .designator = plan.designator,
        .hints = model.Hints.forDirectAddresses(plan.direct_addresses_hint, &hint_buf),
    };
    var hint_storage: engine.Peer.HelloHints = .{};
    defer hint_storage.deinit(self.allocator);
    const complete = try borrowPreparedAdvertisedLocator(self, candidate, &hint_storage);
    try self.node.ensureAdvertisedLocator(complete);
}

/// What an open's locator default can add to the advertised catalog: the
/// route for its transport and, when none was selected, the selection.
pub const AdvertisedBaseline = struct {
    transport: []const u8,
    had_transport: bool,
    had_selection: bool,

    pub fn capture(self: *const Host, transport: []const u8) AdvertisedBaseline {
        return .{
            .transport = transport,
            .had_transport = self.advertisedLocator(transport) != null,
            .had_selection = self.acceptableLocator() != null,
        };
    }

    /// Take back what the default added after a refused open.
    pub fn restore(baseline: AdvertisedBaseline, self: *Host) void {
        if (!baseline.had_transport) self.node.removeAdvertisedLocator(baseline.transport);
        if (!baseline.had_selection) self.node.clearAdvertisedSelection();
    }
};

/// Stop retaining a locator for `transport`. If it was selected, the node
/// has no acceptable location until one is explicitly set or ensured.
/// Another retained route is never selected by map iteration order.
/// Already-open sessions keep the hello snapshot they signed when opened.
pub fn removeAdvertisedLocator(self: *Host, transport: []const u8) error{ ReenteredHost, WrongThread, HostClosing }!void {
    try admission.admitConfigurationMutation(self);
    self.node.removeAdvertisedLocator(transport);
}

/// Retire a route while unwinding or closing the driver operation that
/// owned it. Unlike the application verb above, terminal cleanup remains
/// legal after Host admission is sealed.
pub fn retireAdvertisedLocator(self: *Host, transport: []const u8) void {
    admission.assertOwner(self);
    self.node.removeAdvertisedLocator(transport);
}

/// Select a complete locator already retained for `transport`. This is the
/// allocation-free policy operation used when a host has several active
/// listener routes. Returns false when no such route is retained.
pub fn selectAdvertisedLocator(self: *Host, transport: []const u8) HostError!bool {
    try admission.admitConfigurationMutation(self);
    return self.node.selectAdvertisedLocator(transport);
}

/// Borrow this node's published locator for `transport`.
pub fn advertisedLocator(self: *const Host, transport: []const u8) ?model.PeerLocator {
    return self.node.advertisedLocator(transport);
}

/// Define the complete semantics of a transport for this Host. Definitions
/// are immutable and live until Host teardown. Provider occupancy belongs
/// to the I/O-owning driver, so removing a provider cannot erase semantics
/// from a still-live session. Repeating the same definition is idempotent.
pub fn defineTransport(
    self: *Host,
    profile: model.transport.Metadata,
) error{ OutOfMemory, TransportSemanticsConflict, InvalidTransportName, WrongThread }![]const u8 {
    var canonical: [1][]const u8 = undefined;
    try defineTransports(self, &.{profile}, &canonical);
    return canonical[0];
}

/// Define a package's transport semantics as one transaction. Validation,
/// map capacity, and owned symbol bytes are complete before the first
/// profile becomes visible. `canonical` receives Host-owned names.
pub fn defineTransports(
    self: *Host,
    profiles: []const model.transport.Metadata,
    canonical: [][]const u8,
) error{ OutOfMemory, TransportSemanticsConflict, InvalidTransportName, WrongThread }!void {
    try admission.checkOwnerIfClaimed(self);
    std.debug.assert(canonical.len == profiles.len);
    const Addition = struct {
        profile: model.transport.Metadata,
        owned_symbol: ?[]u8 = null,
    };
    const additions = try self.allocator.alloc(Addition, profiles.len);
    defer self.allocator.free(additions);
    var addition_count: usize = 0;

    for (profiles) |profile| {
        model.transport.validateSymbol(profile.symbol) catch return error.InvalidTransportName;
        if (profile.sealed_channel and profile.symbol.len > sealed.max_transport_bytes)
            return error.InvalidTransportName;
        if (model.transport.parseKnown(profile.symbol)) |known| {
            const known_profile = known.metadata();
            if (!known_profile.eql(profile)) return error.TransportSemanticsConflict;
            continue;
        }
        if (self.transport_profiles.get(profile.symbol)) |existing| {
            if (!existing.eql(profile)) return error.TransportSemanticsConflict;
            continue;
        }
        var already_added = false;
        for (additions[0..addition_count]) |addition| {
            if (!std.mem.eql(u8, addition.profile.symbol, profile.symbol)) continue;
            if (!addition.profile.eql(profile)) return error.TransportSemanticsConflict;
            already_added = true;
            break;
        }
        if (already_added) continue;
        additions[addition_count] = .{ .profile = profile };
        addition_count += 1;
    }

    const map_additions = std.math.cast(u32, addition_count) orelse return error.OutOfMemory;
    try self.transport_profiles.ensureUnusedCapacity(self.allocator, map_additions);
    var owned_count: usize = 0;
    errdefer for (additions[0..owned_count]) |addition| self.allocator.free(addition.owned_symbol.?);
    for (additions[0..addition_count]) |*addition| {
        addition.owned_symbol = try self.allocator.dupe(u8, addition.profile.symbol);
        owned_count += 1;
    }
    for (additions[0..addition_count]) |addition| {
        var owned_profile = addition.profile;
        owned_profile.symbol = addition.owned_symbol.?;
        self.transport_profiles.putAssumeCapacity(owned_profile.symbol, owned_profile);
    }
    for (profiles, canonical) |profile, *name| {
        if (model.transport.parseKnown(profile.symbol)) |known| {
            name.* = known.metadata().symbol;
        } else {
            name.* = self.transport_profiles.get(profile.symbol).?.symbol;
        }
    }
}

pub fn transportProfile(self: *const Host, transport: []const u8) HostError!model.transport.Metadata {
    if (self.transport_profiles.get(transport)) |profile| return profile;
    if (model.transport.parseKnown(transport)) |known| return known.metadata();
    return error.UnknownTransport;
}

/// This Host's durable name as a key transport's profile writes it: its
/// sealed name on a sealed profile and its Ed25519 key on any other.
pub fn ownDurableName(self: *Host, profile: model.transport.Metadata) std.mem.Allocator.Error!crypto.DurableName {
    std.debug.assert(profile.designator_scheme == .key);
    if (!profile.sealed_channel) return self.node.publicKey().name();
    return (try @import("../sessions/secrets.zig").sealedIdentity(self)).key.name();
}

pub fn designatorScheme(self: *const Host, transport: []const u8) HostError!model.transport.DesignatorScheme {
    return (try transportProfile(self, transport)).designator_scheme;
}

/// Borrow the route subsequent hellos advertise, independent of the
/// transport carrying those sessions.
pub fn acceptableLocator(self: *const Host) ?model.PeerLocator {
    return self.node.acceptableLocator();
}
