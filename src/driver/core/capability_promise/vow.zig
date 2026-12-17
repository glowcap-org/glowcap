//! A public Host vow passed outbound as a capability (ADR-0068). The
//! application's handle to a pending answer is a vow, and a vow is not a
//! value. `vowCapability` turns one into a capability promise. The vow row
//! names the promise as its watcher, the fire stages the settlement on the
//! promise row, and the pump finishes it on the `promise_settled` seat
//! reserved when the promise was made. The promise lowers through the local
//! promise projection every pending promise uses, on the vow's own session
//! too: an answer position belongs to the peer that asked, and the partner
//! would read the open answer as a question of this Host's.
//!
//! A send between two actors of this Host rides no session. Its vow is a
//! promise all the same, one the Host owns: no session's close ends it, and
//! the local reply stages it as it publishes.

const std = @import("std");

const actors = @import("actors");
const engine = @import("engine");
const model = @import("model");

const capability = @import("../capability.zig");
const capability_lift = @import("../host/capabilities/lift.zig");
const capability_promise = @import("../capability_promise.zig");
const host_mod = @import("../host.zig");
const host_pump = @import("../host/pump.zig");
const local_completion = @import("../host/local_completion.zig");
const promise_answer = @import("answer.zig");
const promise_row = @import("row.zig");
const vow_completion = @import("../vows/completion.zig");
const vow_settlement = @import("../vows/settlement.zig");
const vow_release = @import("../vows/release.zig");
const value_mod = @import("../value.zig");
const vows = @import("../vows.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const Row = promise_row.Row;

/// The capability promise for a public vow this Host asked, over a session
/// or of one of its own actors, in any state the vow is in until its handle
/// is released. The same vow asked twice is one promise, retained once more.
/// A settled vow's promise is staged from the completion its row kept, or
/// from the drain when the completion is still queued.
pub fn vowCapability(self: *Host, vow_id: u64) !capability.Ref {
    const row = try vows.publicVow(self, vow_id);
    const peer_handle = row.peer();
    if (peer_handle) |handle| try self.checkSession(self.sessions.get(handle) orelse return error.NoSuchVow);
    if (row.watcher) |id| return (try capability_promise.retainShared(self, id)).ref;
    const reservation = try capability_promise.reserveRow(self);
    try self.node.reservePromiseSettlement();
    errdefer self.node.releasePromiseSettlement();
    const lifted = try reservation.commit(self, .{ .origin = .{ .vow = .{
        .peer_handle = peer_handle,
        .vow_id = vow_id,
    } } });
    row.watcher = reservation.id;
    if (row.completion != .none) stageHeld(self, reservation.id, row);
    return lifted.ref;
}

/// Stage the vow's settlement on its promise as the vow fires. Nothing may
/// refuse here, so a capability the Host cannot hold and data it cannot own
/// become the promise's break, and the pump finishes every case from the
/// seat the promise reserved. The lift or the copy may add a promise row,
/// so the row is fetched after them.
pub fn stage(self: *Host, id: capability.PromiseId, session: *HostSession, resolution: actors.Resolution) void {
    const state: Row.State = switch (resolution) {
        .fulfilled => |argument| switch (argument) {
            .reference => |*reference| liftedState(self, session, reference),
            else => if (promise_answer.ownData(self, session, argument, .partner)) |data|
                .{ .settling_data = data }
            else |err|
                .{ .breaking = Row.Failure.init(engine.Broken.unnamed(@errorName(err))) },
        },
        .broken => |reason| .{ .breaking = Row.Failure.init(reason) },
        .give => .{ .breaking = Row.Failure.init(engine.Broken.unnamed(vow_completion.give_reason)) },
    };
    publishStaged(self, id, state);
}

/// Stage the settlement a vow row kept after its drain (ADR-0068). The row
/// keeps its completion for a later ask, so a capability is retained for the
/// promise and data is cloned under the promise's own arena. Nothing may
/// refuse here either, so a clone the Host cannot own becomes the promise's
/// break, as does a capability the application released since the drain.
pub fn stageHeld(self: *Host, id: capability.PromiseId, row: *const vow_settlement.VowRow) void {
    publishStaged(self, id, switch (row.completion) {
        .none => unreachable,
        .failed => |failed| .{ .breaking = Row.Failure.init(.{ .detail = failed.message.bytes(), .cause = failed.cause }) },
        .fulfilled => |fulfilled| valueState(self, fulfilled.value),
    });
}

/// Stage a local reply on its vow's promise as the reply publishes. The
/// reply keeps its value for the application's completion, so the promise
/// takes its own retain or clone, under the rules of `stageHeld`.
pub fn stageLocal(self: *Host, id: capability.PromiseId, reply: value_mod.Reply) void {
    publishStaged(self, id, switch (reply) {
        .broken => |reason| .{ .breaking = Row.Failure.init(reason) },
        .fulfilled => |value| valueState(self, value),
    });
}

fn valueState(self: *Host, value: value_mod.Value) Row.State {
    return switch (value) {
        .capability => |ref| retainedState(self, ref),
        else => if (promise_answer.cloneData(self, value)) |data|
            .{ .settling_data = data }
        else |err|
            .{ .breaking = Row.Failure.init(engine.Broken.unnamed(@errorName(err))) },
    };
}

/// Whether the promise still waits for its vow's settlement to be staged: a
/// promise asked for after the fire, whose completion is still queued for
/// the drain.
pub fn awaitsStaging(self: *const Host, id: capability.PromiseId) bool {
    const row = self.capability_promises.get(id) orelse return false;
    return row.state == .pending and !row.origin.vow.seat_spent;
}

fn publishStaged(self: *Host, id: capability.PromiseId, state: Row.State) void {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    std.debug.assert(row.state == .pending and !row.origin.vow.seat_spent);
    row.state = state;
    row.origin.vow.seat_spent = true;
    self.node.publishPromiseSettled(@backingInt(id));
}

/// The capability a held completion names, retained for the promise. A row
/// an embedder drained holds no retain of its own, so one the application
/// released is gone and breaks the promise. A reference back to the promise
/// itself breaks at the settle, in `capability_promise.fulfillLifted`.
fn retainedState(self: *Host, ref: capability.Ref) Row.State {
    const target = self.capabilities.resolve(ref) orelse
        return .{ .breaking = Row.Failure.init(engine.Broken.unnamed(@errorName(error.UnknownCapability))) };
    const retained = self.capabilities.retain(self.allocator, target) catch |err|
        return .{ .breaking = Row.Failure.init(engine.Broken.unnamed(@errorName(err))) };
    return .{ .settling = .{ .ref = retained, .claimed_wire_retain = false } };
}

/// The capability a vow settled to, held until the pump finishes the
/// promise. A reference that leads back to the promise, such as its own
/// projection, breaks at the settle as a resolution cycle, with the lift
/// undone (`capability_promise.fulfillLifted`).
fn liftedState(self: *Host, session: *HostSession, reference: *const model.Reference) Row.State {
    const lifted = capability_lift.liftReference(self, session, .fromOwned(reference), .partner) catch |err|
        return .{ .breaking = Row.Failure.init(engine.Broken.unnamed(@errorName(err))) };
    self.commitCapabilityLift(lifted);
    return .{ .settling = lifted };
}

/// The `promise_settled` action for a vow origin: finish what the fire
/// staged. Memory or outbound pressure leaves the action retryable, as it
/// does for an answer.
pub fn settle(self: *Host, id: capability.PromiseId) !host_pump.ActionOutcome {
    const row = self.capability_promises.getPtr(id) orelse return .done;
    switch (row.state) {
        .settling => |lifted| return capability_promise.fulfillLifted(self, id, lifted),
        .settling_data => return promise_answer.finishData(self, id),
        .breaking => return capability_promise.resumeBreak(self, id),
        // The vow publishes only after staging.
        .pending => unreachable,
        .fulfilled, .fulfilled_data, .broken => return .done,
    }
}

/// The promise reached its settlement or broke: give back a seat that never
/// published, and let the vow row go on without a watcher. A row whose handle
/// the application already released has nothing left waiting for the fire,
/// so it retires as a released row does.
pub fn finished(self: *Host, id: capability.PromiseId, vow: *Row.Origin.Vow) void {
    releaseSeat(self, vow);
    const row = self.vows.get(vow.vow_id) orelse return;
    if (row.watcher != id) return;
    row.watcher = null;
    if (!row.handle_released or row.settled) return;
    const peer_handle = vow.peer_handle orelse return local_completion.releaseUnwatched(self, row);
    vow_release.retireUnwatched(self, row, self.sessions.get(peer_handle) orelse unreachable);
}

/// Host teardown: give back the seat a row still holds before the Node is
/// freed. The row itself goes with the map.
pub const forget = releaseSeat;

fn releaseSeat(self: *Host, vow: *Row.Origin.Vow) void {
    if (vow.seat_spent) return;
    self.node.releasePromiseSettlement();
    vow.seat_spent = true;
}

/// The vow moved to the session that owns its real send, so the promise
/// follows: that session's close is the one that ends both.
pub fn moved(self: *Host, id: capability.PromiseId, peer_handle: engine.PeerHandle) void {
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    row.origin.vow.peer_handle = peer_handle;
}
