//! `webrtc` as the transport policy `net.completion_resident.Resident` takes
//! over `webrtc.Backend`.
//!
//! A WebRTC listener is the backend's signaling inbox, so it has no address.
//! Its locator is the identity a signaling authority admits dialers under,
//! the key of the Host it serves, and it carries no hints: a dialer reaches
//! it through its own configured signaling, never through the locator.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const net = @import("net");
const signaling = @import("backend/signaling.zig");

const crypto = @import("crypto");

pub fn ResidentPolicy(comptime Backend: type) type {
    return struct {
        fn isWebrtc(transport: []const u8) bool {
            return std.mem.eql(u8, transport, model.transport.webrtc);
        }

        pub const resolve = signaling.DialResolver.resolve;

        /// Empty asks for the Host's key. Anything else must be it.
        pub fn listenTarget(_: *const Backend, transport: []const u8, config: net.netlayer.ListenConfig) !Backend.ListenTarget {
            if (!isWebrtc(transport)) return error.UnknownTransport;
            const identity = config.identity orelse return error.InvalidAddress;
            var storage: [crypto.DurableName.max_designator_len]u8 = undefined;
            if (config.designator.len != 0 and !std.mem.eql(u8, config.designator, identity.writeDesignator(&storage)))
                return error.InvalidAddress;
        }

        pub fn localLocator(
            _: *Backend,
            _: Backend.Fd,
            transport: []const u8,
            identity: ?crypto.DurableName,
            allocator: std.mem.Allocator,
        ) !model.PeerLocator {
            var storage: [crypto.DurableName.max_designator_len]u8 = undefined;
            const designator = (identity orelse return error.InvalidAddress).writeDesignator(&storage);
            return model.clonePeerLocator(allocator, .hintless(transport, designator));
        }

        /// The listener answers only to its Host's key.
        pub fn canonicalizeLocator(
            _: *Backend,
            _: Backend.Fd,
            transport: []const u8,
            identity: ?crypto.DurableName,
            allocator: std.mem.Allocator,
            candidate: model.PeerLocator,
        ) !model.PeerLocator {
            var storage: [crypto.DurableName.max_designator_len]u8 = undefined;
            const expected = (identity orelse return error.InvalidAddress).writeDesignator(&storage);
            return net.netlayer.canonicalizeFixedLocator(allocator, candidate, transport, expected);
        }
    };
}
