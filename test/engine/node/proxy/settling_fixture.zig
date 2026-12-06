//! A Node over one home peer that imported two promises, and relays of them
//! to recipients: the fixture of the settling-listener tests of the Node.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const codec = glowcap.ocapn.codec;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;
const Node = engine.Node;

const openKeyedSessionWithCounterpart = @import("../harness.zig").openKeyedSessionWithCounterpart;

/// The home's promise every relay below settles through.
pub const settled_pos: u64 = 4;
/// The home's second promise, shortened onto `settled_pos`.
pub const shortened_pos: u64 = 6;

pub const Fixture = struct {
    node: Node,
    home: engine.PeerHandle,
    counterpart: engine.Peer,
    /// The shortening listener of `shortened_pos`.
    shortened_shortening: model.ExportPosition,

    pub fn init(self: *Fixture, allocator: std.mem.Allocator, seed: u8) !void {
        self.node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(seed)));
        errdefer self.node.deinit();
        self.home = try self.node.registerPeer(.{ .captp_version = .next });
        self.counterpart = try openKeyedSessionWithCounterpart(
            allocator,
            &self.node,
            self.node.peer(self.home).?,
            @as([crypto.seed_bytes]u8, @splat(seed + 1)),
        );
        const home = self.homePeer();
        try home.session_state.registerImport(.from(settled_pos));
        try engine.listen.ensureShorteningListener(home, .from(settled_pos));
        try home.session_state.registerImport(.from(shortened_pos));
        self.shortened_shortening = home.session_state.exports.nextPosition();
        try engine.listen.ensureShorteningListener(home, .from(shortened_pos));
        _ = try self.drainHome();
    }

    pub fn deinit(self: *Fixture) void {
        self.counterpart.deinit();
        self.node.deinit();
    }

    pub fn homePeer(self: *Fixture) *engine.Peer {
        return self.node.peer(self.home).?;
    }

    /// Step the home and discard its frames, counting settling listens.
    pub fn drainHome(self: *Fixture) !usize {
        const home = self.homePeer();
        while ((try home.step()) != .idle) {}
        var settling: usize = 0;
        while (home.takeOutbound()) |frame_in| {
            var frame = frame_in;
            defer frame.deinit();
            const body = try codec.syrup.decodeBodyForProfile(.next, frame.view());
            if (body == .listen and body.listen.mode == .settling_only) settling += 1;
        }
        return settling;
    }

    /// Relay the home's promise at `wire_pos` to a fresh recipient and
    /// return the recipient and its projection.
    pub fn relay(self: *Fixture, wire_pos: u64) !struct { engine.PeerHandle, model.ExportPosition } {
        const route = try self.node.enrollForeign(self.home, model.FarRef.promise(wire_pos));
        return self.relayRoute(route.routed.id);
    }

    pub fn relayRoute(self: *Fixture, route: model.CapabilityRouteId) !struct { engine.PeerHandle, model.ExportPosition } {
        const recipient = try self.node.registerPeer(.{});
        const projected = (try self.node.proxyForeignPromiseFulfill(recipient, route)).?;
        const projection: model.ExportPosition = .from(projected.near.export_position.int());
        // Hold the projection as the partner would once its message is sent.
        self.node.peer(recipient).?.session_state.exports.retain(projection);
        return .{ recipient, projection };
    }

    pub fn settledIncarnation(self: *Fixture) glowcap.ocapn.session.PromiseIncarnation {
        return self.homePeer().session_state.shorteningIncarnationForImport(.from(settled_pos)).?;
    }

    /// The partner delivers `deliver` to the home.
    pub fn recvDeliver(self: *Fixture, allocator: std.mem.Allocator, target: u64, args: []const model.Argument) !void {
        var frame = try codec.syrup.encodeMessageForProfile(allocator, .next, .{ .deliver = .{
            .target = .{ .far = model.FarRef.object(target) },
            .args = args,
        } });
        defer frame.deinit();
        try self.homePeer().recvBorrowed(frame.view());
    }

    /// The partner settles the promise at `settled_pos` through `listener`
    /// and the Host hands the callback to the Node. False when no proxy
    /// heard it.
    pub fn settle(self: *Fixture, allocator: std.mem.Allocator, listener: model.ExportPosition) !bool {
        const args = [_]model.Argument{ .{ .symbol = "fulfill" }, .{ .bytes = "settled" } };
        try self.recvDeliver(allocator, listener.int(), &args);
        // A callback the session consumes surfaces nothing to hand on.
        var event = self.homePeer().pollEvent() orelse return false;
        defer event.deinit();
        const resolution = try engine.events.resolutionFromResolverCallback(event.wireView().deliver.args);
        return self.node.claimProjectedProxyListenerFire(allocator, self.home, listener.int(), resolution);
    }

    /// The partner releases its one mention of `listener`.
    pub fn releaseMention(self: *Fixture, listener: model.ExportPosition) !void {
        try self.homePeer().session_state.recordRecv(.{ .gc_export = .{
            .positions = &.{listener.int()},
            .deltas = &.{1},
        } });
    }
};
