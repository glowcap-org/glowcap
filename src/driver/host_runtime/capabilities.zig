//! Host-wide publication and select-or-dial capability enlivenment.

const std = @import("std");
const builtin = @import("builtin");
const model = @import("model");
const engine = @import("engine");
const driver_core = @import("driver_core");

const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;
const Blocker = driver_core.Host.EnlivenBlocker;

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

/// Enliven `sturdy` through the core's select-or-dial decision: this Host's
/// own publication, a live session to its peer, or a dial the Host stages and
/// shares with every waiter for that peer. The whole call is bounded by
/// `Options.settle`, including any connect and handshake it waits on.
///
/// A decision blocked by another plan's pending dial for the same peer, or by
/// a session still handshaking or finishing, waits for exactly that blocker
/// and decides again. Every other refusal returns at once with nothing
/// committed. A timeout detaches this wait while a shared dial and its other
/// waiters remain live.
///
/// `SessionAwaitingDispatch` means the selected session's accept owner must
/// publish its roots and call `attendSession` before the caller retries.
/// A session known to be unattended is refused before admitting the fetch.
/// A shared dial can select one later, after work has already been admitted.
pub fn enliven(self: *HostRuntime, sturdy: model.SturdyRef) !driver_core.Capability {
    self.enterDriver();
    defer self.leaveDriver();
    try self.refuseReentry();
    // Whether a provider serves the transport is a registry fact the
    // decision does not read, so it refuses here with nothing committed.
    _ = try self.core.transportProfile(sturdy.peer.transport);
    const deadline = self.budgetDeadline(self.opts.settle);
    const operation = try admitEnliven(self, sturdy, deadline);
    defer operation.deinit();
    var probe = EnlivenProbe{ .runtime = self, .operation = operation };
    try runtime.Internal.pumpUntilProbe(self, &probe, deadline);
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

/// Decide, wait out a blocker until `deadline`, and decide again, until the
/// decision commits. No decision outlives the pump: its blocker is copied
/// out and the decision released before the Host runs.
fn admitEnliven(self: *HostRuntime, sturdy: model.SturdyRef, deadline: ?i64) !*driver_core.Host.Enliven {
    var cleared: ?Blocker = null;
    while (true) {
        try runtime.Internal.admitApplicationOperation(self);
        const blocker = blocked: {
            var decision = try self.core.prepareEnlivenCapability(self.allocator, sturdy);
            defer decision.deinit();
            break :blocked decision.blocker() orelse {
                if (decision.selectedSession()) |session| {
                    // The accept owner starts dispatch after publishing its
                    // local roots.
                    if (unattendedWire(self, session.peer_handle)) return error.SessionAwaitingDispatch;
                }
                return decision.commit();
            };
        };
        // A blocker clears only when the facts it names change, so the next
        // decision cannot name it again.
        if (cleared) |previous| {
            const repeated = std.meta.eql(previous, blocker);
            if (comptime builtin.optimize == .debug) std.debug.assert(!repeated);
            if (repeated) return blocker.refusal();
        }
        var probe = BlockedProbe{ .runtime = self, .blocker = blocker };
        try runtime.Internal.pumpUntilProbe(self, &probe, deadline);
        cleared = blocker;
    }
}

fn unattendedWire(self: *const HostRuntime, peer: engine.PeerHandle) bool {
    const wire = self.wires.get(peer) orelse return false;
    return !wire.closed and !wire.attended;
}

/// Waits until a decision's blocker clears. It owns no wire, so only the
/// deadline or a runtime failure ends the wait early.
const BlockedProbe = struct {
    runtime: *HostRuntime,
    blocker: Blocker,

    pub fn done(self: *const BlockedProbe) bool {
        return self.runtime.core.enlivenBlockerCleared(self.blocker);
    }

    pub fn peer(_: *const BlockedProbe) ?engine.PeerHandle {
        return null;
    }

    pub fn resumeSkip(_: *BlockedProbe) ?*driver_core.HostSession {
        return null;
    }
};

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
