//! Per-session projections of one Host-owned capability promise.
//!
//! A row lists each projection it still owes, and the projection's virtual
//! answer names the row and its slot there back through its owed link. The
//! same promise coming back is found from the session's own answer, and a
//! projection leaves without a search of the other recipients. `enter` sets
//! the link as a projection joins a row. `removeAt` clears it as one leaves
//! and rewrites the slot of the one projection that moves into its place. No
//! other body changes a link.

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
    position: model.ExportPosition,
    /// Only the send that created the projection owns its reservation.
    created: ?capability_promise.Settlement = null,
};

/// The send owns the new projection and its wake together. Reusing an
/// existing projection transfers neither.
pub const Receipt = struct {
    session: *HostSession,
    promise_id: capability.PromiseId,
    export_position: model.ExportPosition,
    settlement: capability_promise.Settlement,

    pub fn commit(self: Receipt, host: *Host) void {
        self.settlement.commit(host, self.promise_id);
    }

    pub fn rollback(self: Receipt, host: *Host) void {
        self.settlement.cancel(host);
        withdraw(host, self.promise_id, self.session, self.export_position);
    }
};

/// The list is cheap to scan. For large fan-outs, a session with few
/// projections can answer from its own links instead. Each link costs
/// several table lookups, so keep short walks on the contiguous list.
fn existing(row: *const Row, id: capability.PromiseId, session: *HostSession) ?model.ExportPosition {
    const recipients = row.projections.items;
    // Compare create and reuse with bench-promise-projection -- --fanout.
    const scan_ratio = 96;
    var owed = session.served.port.peer.session_state.owedHostPromises();
    // With no local projections a session cannot be on any recipient list.
    if (owed.upperBound() <= recipients.len / scan_ratio) {
        var found: ?model.ExportPosition = null;
        var first = recipients.len;
        while (owed.next()) |link| {
            if (link.promise != @backingInt(id) or link.index >= first) continue;
            // Two promises can shorten to the same row. Preserve the
            // row's choice of export when the session holds both.
            first = link.index;
            found = link.export_position;
        }
        return found;
    }
    for (recipients) |projection| {
        if (projection.peer_handle == session.peer_handle) return projection.export_position;
    }
    return null;
}

pub fn prepare(self: *Host, id: capability.PromiseId, row: *Row, session: *HostSession) !Prepared {
    std.debug.assert(row.state.awaitsSettlement() or row.state == .broken);
    if (existing(row, id, session)) |position| return .{ .position = position };
    try row.projections.ensureUnusedCapacity(self.allocator, 1);
    const settlement = try capability_promise.Settlement.reserve(self, row);
    errdefer settlement.cancel(self);
    const projection = try session.served.port.peer.session_state.allocateLocalPromiseProjection();
    enter(self, id, row, .{
        .peer_handle = session.peer_handle,
        .export_position = projection.export_position,
        .answer_target = projection.answer_target,
    });
    return .{ .position = projection.export_position, .created = settlement };
}

/// Append into reserved space, including when one promise shortens to another.
pub fn enter(self: *Host, id: capability.PromiseId, row: *Row, projection: Row.Projection) void {
    const index = row.projections.items.len;
    row.projections.appendAssumeCapacity(projection);
    linkAt(self, id, row, index);
}

fn linkAt(self: *Host, id: capability.PromiseId, row: *const Row, index: usize) void {
    const projection = row.projections.items[index];
    const session = self.sessions.get(projection.peer_handle) orelse unreachable;
    session.served.port.peer.session_state.oweHostPromise(projection.answer_target, @backingInt(id), index);
}

/// Take the projection at `index` off `id`'s row and clear its link. The last
/// projection moves into its place and its link takes the new slot. The order
/// of the rest changes only at `index`, so taking the last keeps the newest
/// first order the settle walks. A recipient already gone has no answer left.
pub fn removeAt(self: *Host, id: capability.PromiseId, row: *Row, index: usize) Row.Projection {
    const removed = row.projections.swapRemove(index);
    if (index < row.projections.items.len) linkAt(self, id, row, index);
    if (self.sessions.get(removed.peer_handle)) |session|
        session.served.port.peer.session_state.releaseOwedHostPromise(removed.answer_target, @backingInt(id));
    return removed;
}

fn withdraw(
    self: *Host,
    id: capability.PromiseId,
    session: *HostSession,
    export_position: model.ExportPosition,
) void {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    const state = &session.served.port.peer.session_state;
    const link = state.owedHostPromise(export_position) orelse unreachable;
    std.debug.assert(link.promise == @backingInt(id));
    const removed = removeAt(self, id, row, link.index);
    std.debug.assert(removed.peer_handle == session.peer_handle and removed.export_position == export_position);
    state.abandonLocalPromiseProjection(export_position);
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
/// export/answer rows. Each link names its exact slot, even
/// when several projections on this session now belong to one promise.
pub fn forgetSession(self: *Host, peer_handle: engine.PeerHandle) void {
    const session = self.sessions.get(peer_handle) orelse unreachable;
    var owed = session.served.port.peer.session_state.owedHostPromises();
    while (owed.next()) |link| {
        const id: capability.PromiseId = @fromBackingInt(link.promise);
        const row = self.capability_promises.getPtr(id) orelse unreachable;
        const removed = removeAt(self, id, row, link.index);
        std.debug.assert(removed.peer_handle == peer_handle and removed.export_position == link.export_position);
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
            const projection = row.projections.items[link.index];
            std.debug.assert(projection.peer_handle == session.*.peer_handle and projection.export_position == link.export_position);
        }
    }
}
