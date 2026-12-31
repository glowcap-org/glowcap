//! Host-wide publication and select-or-dial capability enlivenment.

const std = @import("std");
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
/// a session still handshaking or finishing, waits until a new decision would
/// differ and then takes it. The wait re-decides at each of the pump's probe
/// checks, twice per wake, until the deadline. Each re-decision that consults
/// the exporter cache or the pending dials renders a dial plan and frees it, a
/// blocked one included. Every other refusal returns at once with nothing
/// committed. A known transport that no provider serves is not refused: the
/// decision commits a dial that fails with `UnknownTransport`. A timeout
/// detaches this wait and leaves any dial it started, or waited on, live.
///
/// `SessionAwaitingDispatch` means the selected session's accept owner must
/// publish its roots and call `attendSession` before the caller retries.
/// A session known to be unattended is refused before admitting the fetch.
/// A shared dial can select one later, after work has already been admitted.
pub fn enliven(self: *HostRuntime, sturdy: model.SturdyRef) !driver_core.Capability {
    self.enterDriver();
    defer self.leaveDriver();
    try self.refuseReentry();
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

/// Decide, wait until a new decision would differ from a blocked one, and
/// decide again, until the decision commits. No decision outlives the pump:
/// its blocker is copied out and the decision released before the Host runs.
fn admitEnliven(self: *HostRuntime, sturdy: model.SturdyRef, deadline: ?i64) !*driver_core.Host.Enliven {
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
        // A probe can end at once, its own decision refused, so the deadline
        // bounds each blocked decision and not only the pump's wait.
        if (deadline) |at| if (self.nowMs() >= at) return driver_core.Error.WaitTimedOut;
        var probe = BlockedProbe{ .runtime = self, .sturdy = sturdy, .blocker = blocker };
        try runtime.Internal.pumpUntilProbe(self, &probe, deadline);
    }
}

fn unattendedWire(self: *const HostRuntime, peer: engine.PeerHandle) bool {
    const wire = self.wires.get(peer) orelse return false;
    return !wire.closed and !wire.attended;
}

/// Waits until the decision for `sturdy` differs from the blocked one it
/// replaces. The decision is its own authority: a new blocker, no blocker, or
/// a refusal each ends the wait, and the caller's next decision takes it. The
/// probe owns no wire, so only the deadline or a runtime failure ends the
/// wait otherwise.
const BlockedProbe = struct {
    runtime: *HostRuntime,
    sturdy: model.SturdyRef,
    blocker: Blocker,

    pub fn done(self: *const BlockedProbe) bool {
        // tolerant: a refusal ends the wait and loses nothing, because the
        // caller's next decision meets it again and returns it.
        var decision = self.runtime.core.prepareEnlivenCapability(self.runtime.allocator, self.sturdy) catch return true;
        defer decision.deinit();
        const blocker = decision.blocker() orelse return true;
        return !std.meta.eql(blocker, self.blocker);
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
                break :blk wire.closed or !wire.link.output.unwritten();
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
