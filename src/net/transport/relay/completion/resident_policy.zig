//! `clear-keyed-relay` and `noise-relay` over `Inner`, the platform's own policy,
//! as the transport policy `net.completion_resident.Resident` takes.
//!
//! Both relay symbols ride the same rendezvous socket. `noise-relay` is
//! sealed by the byte-fed Host on both halves (ADR-0041). A relay listener is
//! the backend's one registration, so its designator is the registered key,
//! which must be the identity of the Host it serves, and its locator names
//! the backend's relay as the rendezvous hint. Every other symbol passes to
//! `Inner` against the wrapped platform backend.

const std = @import("std");

const crypto = @import("crypto");
const model = @import("model");
const netlayer = @import("../../../netlayer.zig");
const route = @import("../route.zig");
const target = @import("target.zig");

pub fn ResidentPolicy(comptime Backend: type, comptime Inner: type) type {
    return struct {
        fn isRelay(transport: []const u8) bool {
            return target.relayProfile(transport) != null;
        }

        pub fn resolve(locator: model.PeerLocator) !Backend.ConnectTarget {
            if (!isRelay(locator.transport)) return .{ .tcp = try Inner.resolve(locator) };
            return target.DialResolver.resolve(locator);
        }

        /// The listener registers the listening Host's key. Empty asks for
        /// the Host's name. Anything else must be it.
        pub fn listenTarget(backend: *const Backend, transport: []const u8, listen: netlayer.ListenConfig) !Backend.ListenTarget {
            if (!isRelay(transport)) return .{ .platform = try Inner.listenTarget(&backend.platform, transport, listen) };
            if (backend.registration.config == null) return error.RelayRegistrationNotConfigured;
            const identity = listen.identity orelse return error.InvalidAddress;
            var storage: [crypto.DurableName.max_designator_len]u8 = undefined;
            if (listen.designator.len != 0 and !std.mem.eql(u8, listen.designator, identity.writeDesignator(&storage))) return error.InvalidAddress;
            return .{ .relay = identity.ed25519 };
        }

        pub fn localLocator(
            backend: *Backend,
            fd: Backend.Fd,
            transport: []const u8,
            identity: ?crypto.DurableName,
            allocator: std.mem.Allocator,
        ) !model.PeerLocator {
            switch (try backend.listenerAddress(fd)) {
                .relay => {},
                .platform => return Inner.localLocator(&backend.platform, fd, transport, identity, allocator),
            }
            if (backend.registration.config == null) return error.RelayRegistrationNotConfigured;
            const relay = backend.relay orelse return error.NoRendezvousConfigured;
            var storage: [crypto.DurableName.max_designator_len]u8 = undefined;
            const designator = (identity orelse return error.InvalidAddress).writeDesignator(&storage);
            const hints = [_]model.HintEntry{.{
                .name = route.rendezvous_relay_hint,
                .value = .{ .string = relay.routes.advertisedRelayUrlText() },
            }};
            return model.clonePeerLocator(allocator, .{
                .transport = transport,
                .designator = designator,
                .hints = .{ .entries = &hints },
            });
        }

        /// A relay listener may name any valid relay that forwards to its
        /// registered key, under its Host's own name.
        pub fn canonicalizeLocator(
            backend: *Backend,
            fd: Backend.Fd,
            transport: []const u8,
            identity: ?crypto.DurableName,
            allocator: std.mem.Allocator,
            candidate: model.PeerLocator,
        ) !model.PeerLocator {
            if (!isRelay(transport)) return Inner.canonicalizeLocator(&backend.platform, fd, transport, identity, allocator, candidate);
            model.validatePeerLocator(candidate) catch return error.InvalidAddress;
            if (backend.registration.config == null) return error.RelayRegistrationNotConfigured;
            var storage: [crypto.DurableName.max_designator_len]u8 = undefined;
            const designator = (identity orelse return error.InvalidAddress).writeDesignator(&storage);
            if (!std.mem.eql(u8, candidate.transport, transport) or !std.mem.eql(u8, candidate.designator, designator)) return error.InvalidAddress;
            _ = route.relayHint(candidate.hints) catch return error.InvalidAddress;
            return model.clonePeerLocator(allocator, candidate);
        }
    };
}
