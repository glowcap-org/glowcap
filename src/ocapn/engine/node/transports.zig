//! The transport facts a Node asks its Host for: what a transport's
//! designator means, and which transport carries a session.

const model = @import("model");
const crypto = @import("crypto");
const Node = @import("../node.zig").Node;
const PeerHandle = @import("../peer_handle.zig").PeerHandle;

/// Resolve Host-owned runtime transport facts without adding them to every
/// protocol Peer. A standalone Node uses built-in designator semantics and
/// has no physical-session carrier knowledge.
pub const Resolver = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        profile: *const fn (ctx: ?*anyopaque, transport: []const u8) ?model.transport.Metadata,
        session_transport: *const fn (ctx: ?*anyopaque, peer_handle: PeerHandle) ?[]const u8,
    };
};

pub fn sessionTransport(self: *const Node, peer_handle: PeerHandle) ?[]const u8 {
    const resolver = self.transport_resolver orelse return null;
    return resolver.vtable.session_transport(resolver.ctx, peer_handle);
}

/// The profile that says what `transport`'s designator means, or null for a
/// transport nothing here speaks.
pub fn profile(self: *const Node, transport: []const u8) ?model.transport.Metadata {
    const resolver = self.transport_resolver orelse {
        const known = model.transport.parseKnown(transport) orelse return null;
        return known.metadata();
    };
    return resolver.vtable.profile(resolver.ctx, transport);
}

/// The durable name a locator's designator carries under its transport's
/// profile, or null when it names no key.
pub fn durableName(self: *const Node, transport: []const u8, designator: []const u8) ?crypto.DurableName {
    return (profile(self, transport) orelse return null).durableName(designator);
}
