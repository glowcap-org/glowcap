//! Host-wide publication and select-or-dial capability enlivenment.

const std = @import("std");
const model = @import("model");
const engine = @import("engine");
const driver_core = @import("driver_core");

const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;

/// Spawn `initial` once in the Host Vat and bind `name` as a Host-wide alias.
/// Fetching the name lazily projects that actor onto the requesting Port.
/// Exact gifts retain the actor target and do not consult this name again.
pub fn publish(
    self: *HostRuntime,
    name: []const u8,
    comptime Behavior: type,
    initial: Behavior,
) !void {
    self.enterDriver();
    defer self.leaveDriver();
    _ = try self.core.publish(name, driver_core.Hosting(Behavior), .{ .inner = initial });
}

/// Remove a host-wide alias without affecting already-issued capabilities.
pub fn unpublish(self: *HostRuntime, name: []const u8) !void {
    self.enterDriver();
    defer self.leaveDriver();
    return self.core.unpublish(name);
}

/// Resolve the sturdyref's peer to its live session or dial it, then enliven
/// under the same complete-peer check every enliven path shares.
/// An issued dial is joined under `Options.settle`. A timeout detaches this
/// wait while the shared dial and its other waiters remain live.
/// `SessionAwaitingDispatch` means the selected session's accept owner must
/// publish its roots and call `attendSession` before the caller retries.
/// A session known to be unattended is refused before admitting the fetch.
/// A shared dial can select one later, after work has already been admitted.
pub fn enliven(self: *HostRuntime, sturdy: model.SturdyRef) !driver_core.Capability {
    self.enterDriver();
    defer self.leaveDriver();
    try self.refuseReentry();
    try runtime.Internal.admitApplicationOperation(self);
    try prepareEnlivenPeer(self, sturdy.peer);
    const operation = try self.core.enlivenCapability(self.allocator, sturdy);
    defer operation.deinit();
    var probe = EnlivenProbe{ .runtime = self, .operation = operation };
    try runtime.Internal.pumpUntilProbe(self, &probe, self.budgetDeadline(self.opts.settle));
    return switch (operation.result()) {
        .ready => try operation.take(),
        .failed => |failed| failed.zig_dial_error orelse switch (failed.kind) {
            .broken => driver_core.Error.FetchBroken,
            .closed => driver_core.Error.ConnectionClosed,
        },
        // The pump stops a synchronous wait if the selected session is
        // waiting for its accept owner to begin dispatch.
        .pending => driver_core.Error.SessionAwaitingDispatch,
    };
}

fn prepareEnlivenPeer(self: *HostRuntime, peer: model.PeerLocator) !void {
    const profile = try self.core.transportProfile(peer.transport);
    if (profile.dial_shape == .route_bundle)
        return driver_core.Error.UnknownTransport;
    if (profile.designator_scheme == .key) {
        const own_designator = self.core.node.publicKey().toDesignator();
        if (std.mem.eql(u8, peer.designator, &own_designator)) return;
    }
    const direct = try self.core.concreteEnlivenSession(peer);
    if (direct) |session| if (session.sessionOpen())
        return requireAttended(self, session.peer_handle);
    // A cached exporter can retain a shell after its transport has closed.
    // Only a live exporter or a pending dial can serve this call.
    if (try self.core.node.existingConcreteRoute(peer)) |route| switch (route) {
        .pending => return,
        .open => |handle| if (self.core.sessionForPeer(handle)) |session| {
            if (session.lifecyclePhase() == .active and session.sessionOpen())
                return requireAttended(self, handle);
        },
    };
    if (direct == null) _ = try self.connectLocator(peer, .inherit);
}

fn requireAttended(self: *const HostRuntime, peer: engine.PeerHandle) !void {
    // The accept owner starts dispatch after publishing its local roots.
    if (unattendedWire(self, peer)) return error.SessionAwaitingDispatch;
}

fn unattendedWire(self: *const HostRuntime, peer: engine.PeerHandle) bool {
    const wire = self.wires.get(peer) orelse return false;
    return !wire.closed and !wire.attended;
}

const EnlivenProbe = struct {
    runtime: *HostRuntime,
    operation: *driver_core.Host.Enliven,

    pub fn done(self: *const EnlivenProbe) bool {
        return switch (self.operation.result()) {
            .failed => true,
            .pending => if (self.peer()) |handle| unattendedWire(self.runtime, handle) else false,
            .ready => blk: {
                const handle = self.peer() orelse break :blk true;
                const wire = self.runtime.wires.get(handle) orelse break :blk true;
                break :blk wire.closed or wire.link.pending == null;
            },
        };
    }

    pub fn peer(self: *const EnlivenProbe) ?engine.PeerHandle {
        return self.operation.fetchPeer();
    }

    pub fn resumeSkip(_: *EnlivenProbe) ?*driver_core.HostSession {
        return null;
    }
};
