//! Per-session projections of one Host-owned capability promise.
//!
//! A row lists each projection it still owes, and the projection's virtual
//! answer names the row back through its owed link, so the same promise coming
//! back is found from the session's own answer. `enter` sets the link as a
//! projection joins a row and `removeAt` clears it as one leaves, and no other
//! body changes either side.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const model = @import("model");

const capability = @import("../capability.zig");
const capability_promise = @import("../capability_promise.zig");
const host_mod = @import("../host.zig");
const Row = @import("row.zig").Row;

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

pub const Prepared = struct {
    reference: model.Reference,
    created: bool,
};

/// Project a Host promise onto one session. A promise awaiting its
/// settlement owes the projection to that settlement. One that already settled
/// or broke queues it again for the new projection
/// (`capability_promise.settleAgain`): the pump runs it after the surrounding
/// send commits, and a rollback leaves it nothing to tell.
/// The session owns the paired export/answer rows once a surrounding send
/// commits. `created` gives that transaction exact rollback authority until
/// then.
pub fn prepare(self: *Host, id: capability.PromiseId, session: *HostSession) !Prepared {
    const row = self.capability_promises.getPtr(id) orelse return error.UnknownCapability;
    switch (row.state) {
        .pending, .settling, .settling_data, .breaking, .broken => {},
        .fulfilled, .fulfilled_data => return error.PromiseNotPending,
    }
    for (row.projections.items) |projection| {
        if (projection.peer_handle == session.peer_handle) return .{
            .reference = .{ .near = model.NearRef.promise(projection.export_position.int()) },
            .created = false,
        };
    }
    try row.projections.ensureUnusedCapacity(self.allocator, 1);
    try capability_promise.settleAgain(self, id, row);
    const projection = try session.served.port.peer.session_state.allocateLocalPromiseProjection();
    row.projections.appendAssumeCapacity(.{
        .peer_handle = session.peer_handle,
        .export_position = projection.export_position,
        .answer_target = projection.answer_target,
    });
    enter(self, id, row.projections.items[row.projections.items.len - 1]);
    return .{
        .reference = .{ .near = model.NearRef.promise(projection.export_position.int()) },
        .created = true,
    };
}

/// Link a projection just listed on `id`'s row, or moved there from another
/// row, to `id` through its virtual answer.
pub fn enter(self: *Host, id: capability.PromiseId, projection: Row.Projection) void {
    const session = self.sessions.get(projection.peer_handle) orelse unreachable;
    session.served.port.peer.session_state.oweHostPromise(projection.answer_target, @backingInt(id));
}

/// Take the projection at `index` off `id`'s row and clear its link. The order
/// of the rest changes only at `index`, so taking the last keeps the newest
/// first order the settle walks. A recipient already gone has no answer left.
pub fn removeAt(self: *Host, id: capability.PromiseId, row: *Row, index: usize) Row.Projection {
    const removed = row.projections.swapRemove(index);
    if (self.sessions.get(removed.peer_handle)) |session|
        session.served.port.peer.session_state.releaseOwedHostPromise(removed.answer_target, @backingInt(id));
    return removed;
}

pub fn rollback(
    self: *Host,
    id: capability.PromiseId,
    session: *HostSession,
    export_position: model.ExportPosition,
) void {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    for (row.projections.items, 0..) |projection, index| {
        if (projection.peer_handle != session.peer_handle or projection.export_position != export_position) continue;
        const removed = removeAt(self, id, row, index);
        std.debug.assert(removed.peer_handle == session.peer_handle and removed.export_position == export_position);
        session.served.port.peer.session_state.abandonLocalPromiseProjection(export_position);
        return;
    }
    unreachable;
}

/// Whether a promise that settled or broke still has to tell `session`. Its
/// projection leaves the promise's row when the settlement is sent, so the
/// answer holds from the settling until then, whichever session it waits on.
pub fn owesSettlement(self: *const Host, session: *const HostSession) bool {
    var owed = session.served.port.peer.session_state.owedHostPromises();
    while (owed.next()) |link| {
        const row = self.capability_promises.getPtr(@fromBackingInt(link.promise)) orelse unreachable;
        if (row.state != .pending) return true;
    }
    return false;
}

/// Forget projections whose session is being released, read from that
/// session's own answers while they are alive. The session owns and frees its
/// export/answer rows. This removes only the Host's route to them. Each
/// promise's search is over its own recipients, as `prepare`'s is.
pub fn forgetSession(self: *Host, peer_handle: engine.PeerHandle) void {
    const session = self.sessions.get(peer_handle) orelse unreachable;
    var owed = session.served.port.peer.session_state.owedHostPromises();
    while (owed.next()) |link| {
        const id: capability.PromiseId = @fromBackingInt(link.promise);
        const row = self.capability_promises.getPtr(id) orelse unreachable;
        for (row.projections.items, 0..) |projection, index| {
            if (projection.peer_handle != peer_handle or projection.export_position != link.export_position) continue;
            _ = removeAt(self, id, row, index);
            break;
        } else unreachable;
    }
}

/// Test builds check, where a Host verb ends, that every projection a row
/// lists is linked to that row and every owed link names a row that lists it.
pub fn checkLinks(self: *Host) void {
    if (comptime !builtin.is_test) return;
    var rows = self.capability_promises.iterator();
    while (rows.next()) |entry| for (entry.value_ptr.projections.items) |projection| {
        const session = self.sessions.get(projection.peer_handle) orelse unreachable;
        const payload = session.served.port.peer.session_state.answerPayloadForTarget(projection.answer_target) orelse unreachable;
        std.debug.assert(payload.host_link == .owed and payload.host_promise == @backingInt(entry.key_ptr.*));
    };
    var sessions = self.sessions.valueIterator();
    while (sessions.next()) |session| {
        var owed = session.*.served.port.peer.session_state.owedHostPromises();
        while (owed.next()) |link| {
            const row = self.capability_promises.getPtr(@fromBackingInt(link.promise)) orelse unreachable;
            for (row.projections.items) |projection| {
                if (projection.peer_handle == session.*.peer_handle and projection.export_position == link.export_position) break;
            } else unreachable;
        }
    }
}
