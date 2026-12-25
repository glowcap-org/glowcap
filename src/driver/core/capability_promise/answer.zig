//! A partner's pending answer, passed as an argument, lifted to a Host
//! capability promise (ADR-0068).
//!
//! The row subscribes to the inbound answer through one retain on its payload
//! and the payload's `host_promise` mark, so the same question passed twice is
//! one capability and the stored resolution outlives the partner's GC of the
//! position. The Peer publishes one `promise_settled` Node action when the
//! settlement leaves, on a seat reserved at the first subscription, and the
//! Host follows the stored resolution chain to its end: a reference lifts as an
//! ordinary capability, data settles the row to data, a break breaks it, and a
//! further pending answer moves the subscription.

const std = @import("std");

const engine = @import("engine");
const actors = @import("actors");
const model = @import("model");

const capability = @import("../capability.zig");
const capability_lift = @import("../host/capabilities/lift.zig");
const capability_lower = @import("../host/capabilities/lower.zig");
const identity = @import("../host/capabilities/identity.zig");
const capability_promise = @import("../capability_promise.zig");
const operations = @import("operations.zig");
const promise_chain = @import("chain.zig");
const promise_values = @import("values.zig");
const promise_pressure = @import("pressure.zig");
const promise_projection = @import("projection.zig");
const promise_row = @import("row.zig");
const settled_data = @import("settled_data.zig");
const host_mod = @import("../host.zig");
const host_pump = @import("../host/pump.zig");
const PendingCancel = @import("../vows/settlement.zig").PendingCancel;
const value_mod = @import("../value.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const Row = promise_row.Row;
const Answer = Row.Origin.Answer;

/// The reason a send to a promise that settled to data breaks with: the one a
/// message to a non-object gets.
pub const uncallable_reason = @errorName(error.UncallableTarget);

/// Lift one answer reference inside a value the partner delivered. The answer
/// is one of this session's own open questions, named by its position.
pub fn lift(
    self: *Host,
    session: *HostSession,
    answer_position: model.AnswerPosition,
    custody: capability_lift.Custody,
    at: capability_lift.Nest,
) capability_lift.LiftError!Host.CapabilityLift {
    const peer = session.served.port.peer;
    const target = peer.session_state.answerTargetNamed(.{ .wire = answer_position }) orelse
        return error.InvalidReference;
    return liftTarget(self, session, target, custody, at);
}

/// Lift a reference to an export of ours that serves no actor. The one such
/// export is the local promise a projection stands for, whose virtual answer
/// is an inbound answer like any other: it lifts as a partner's question
/// does and settles when the projection resolves. Any other export is no
/// actor at all.
pub fn liftNearPromise(
    self: *Host,
    session: *HostSession,
    export_position: model.ExportPosition,
    custody: capability_lift.Custody,
    at: capability_lift.Nest,
) capability_lift.LiftError!Host.CapabilityLift {
    const peer = session.served.port.peer;
    const name = peer.session_state.answerForLocalPromiseExport(export_position) orelse return error.NoSuchActor;
    const target = peer.session_state.answerTargetNamed(name) orelse return error.InvalidReference;
    return liftTarget(self, session, target, custody, at);
}

/// An answer already settled lifts as what it settled to. One linked to a
/// promise is one capability with it: the promise subscribed to it, or the
/// promise that still owes it as a projection, in whatever state. Otherwise a
/// new promise subscribes.
fn liftTarget(
    self: *Host,
    session: *HostSession,
    target: engine.AnswerTarget,
    custody: capability_lift.Custody,
    at: capability_lift.Nest,
) capability_lift.LiftError!Host.CapabilityLift {
    const peer = session.served.port.peer;
    if (peer.session_state.answerPayloadForTarget(target)) |payload| {
        if (peer.session_state.answerPayloadStoredResolution(payload) != null)
            return liftSettled(self, session, target, engine.resolution_chain.followAnswer(peer, target, payload), custody, at);
        if (payload.hostPromise()) |promise| return capability_promise.retainShared(self, @fromBackingInt(promise));
    }
    return liftPending(self, session, target);
}

/// The lift of an answer whose chain already ends: a reference shortens to
/// the capability itself, data and a break lift as a settled promise, and a
/// chain that ends at another open question subscribes to that one. Data is
/// owned for a new row each time, at the depth the answer reference sits and
/// within the room of the lift that met it, so answers that hold one another
/// cannot make one lift deeper or larger than a value may be.
fn liftSettled(
    self: *Host,
    session: *HostSession,
    target: engine.AnswerTarget,
    outcome: engine.resolution_chain.Outcome,
    custody: capability_lift.Custody,
    at: capability_lift.Nest,
) capability_lift.LiftError!Host.CapabilityLift {
    const origin: Row.Origin = .{ .answer = .{ .peer_handle = session.peer_handle, .target = target, .payload = null } };
    switch (outcome) {
        .terminal => |terminal| switch (terminal.resolution) {
            .fulfill => |argument| switch (argument) {
                .reference => |reference| switch (reference) {
                    .near, .far, .routed => return identity.liftCapabilityTracked(self, session, reference),
                    // A chain ends at a promise only through a pending outcome.
                    .promise => unreachable,
                    .sturdy => return settledRow(self, session, origin, .{ .broken = Row.Failure.init(engine.Broken.unnamed(uncallable_reason)) }),
                    .broken => |broken| return settledRow(self, session, origin, .{ .broken = Row.Failure.init(engine.Broken.partner(broken.message)) }),
                },
                else => {
                    // A borrowed lift keeps the data's claims in its own
                    // transaction, so a failure that returns is undone by that
                    // lift. Only a refusal that becomes a broken row continues,
                    // and it undoes back to this mark first.
                    const nest: ?*capability_lift.CapabilityLiftReceipts = switch (custody) {
                        .borrowed => |receipts| receipts,
                        .partner, .queued => null,
                    };
                    const checkpoint = if (nest) |receipts| receipts.mark() else undefined;
                    var data = ownAnswerData(self, session, terminal.target.payload, argument, custody, at) catch |err| switch (err) {
                        // The bound fails the one call, as the bound on
                        // pending lifts does.
                        error.OutOfMemory, error.LiftedAnswerBytesExceeded => |refusal| return refusal,
                        // Data this Host cannot receive, such as an inline give
                        // a borrowed lift refuses or data past the lift's
                        // depth or room, breaks the promise.
                        else => {
                            if (nest) |receipts| receipts.undoFrom(self, checkpoint);
                            return settledRow(self, session, origin, .{ .broken = Row.Failure.init(engine.Broken.unnamed(@errorName(err))) });
                        },
                    };
                    errdefer if (nest != null) discardData(self, &data, origin.peer()) else releaseData(self, &data, origin.peer());
                    // The claims above may have used the room the outer lift
                    // reserved for this row's own receipt.
                    if (nest) |receipts| try receipts.ensureOne();
                    var lifted = try settledRow(self, session, origin, .{ .fulfilled_data = data });
                    lifted.provisional_data = nest != null;
                    return lifted;
                },
            },
            .@"break" => |reason| return settledRow(self, session, origin, .{ .broken = Row.Failure.init(engine.Broken.partner(reason.message)) }),
        },
        .terminal_break => |message| return settledRow(self, session, origin, .{ .broken = Row.Failure.init(engine.Broken.unnamed(message)) }),
        .pending => |next| return liftTarget(self, session, next, custody, at),
    }
}

/// What one row made for a settled answer takes from its session's
/// `max_lifted_answer_bytes`. A value can name one settled answer many times
/// in a few bytes each, and each mention is a row, so the rows are charged
/// whatever they settled to.
const settled_row_bytes = @sizeOf(Row);

/// A row that holds its settlement from the start. It subscribes to nothing,
/// and the application's retains are its lifetime. The session is charged for
/// the row here and for settled data it holds in `ownAnswerData`.
fn settledRow(self: *Host, session: *HostSession, origin: Row.Origin, state: Row.State) !Host.CapabilityLift {
    const session_state = &session.served.port.peer.session_state;
    const seat = try session_state.chargeHostData(settled_row_bytes);
    errdefer session_state.returnHostData(seat);
    const reservation = try capability_promise.reserveRow(self);
    var charged = origin.answer;
    charged.seat_charge = seat;
    return reservation.commit(self, .{ .origin = .{ .answer = charged }, .state = state });
}

/// Return the charge a settled answer's row took, as the row leaves.
pub fn returnSeat(self: *Host, answer: Answer) void {
    returnCharge(self, answer.peer_handle, answer.seat_charge);
}

/// Return `bytes` to the session that was charged them. A row can outlive
/// that session, whose count went with it.
fn returnCharge(self: *Host, origin_peer: engine.PeerHandle, bytes: u32) void {
    if (bytes == 0) return;
    const session = self.sessions.get(origin_peer) orelse return;
    session.served.port.peer.session_state.returnHostData(bytes);
}

/// Each session's count of lifted answer bytes is what the rows charged to
/// it hold: a settled answer's row, and the data a row settled to. Run at
/// the end of each Host verb in a test build.
pub fn checkCharges(self: *Host) void {
    if (comptime !@import("builtin").is_test) return;
    var sessions = self.sessions.valueIterator();
    while (sessions.next()) |session| {
        var held: u64 = 0;
        var rows = self.capability_promises.valueIterator();
        while (rows.next()) |row| {
            if (row.origin.peer() != session.*.peer_handle) continue;
            if (row.origin == .answer) held += row.origin.answer.seat_charge;
            held += switch (row.state) {
                .settling_data, .fulfilled_data => |data| data.charge,
                else => 0,
            };
        }
        std.debug.assert(held == session.*.served.port.peer.session_state.inbound_answers.host_data_bytes);
    }
}

/// Subscribe a new promise to a pending answer: the session's subscription,
/// which holds the bound and the payload retain, the Node seat, and the
/// registry row, each rolled back by a later refusal.
fn liftPending(
    self: *Host,
    session: *HostSession,
    target: engine.AnswerTarget,
) capability_lift.LiftError!Host.CapabilityLift {
    const peer = session.served.port.peer;
    const reservation = try capability_promise.reserveRow(self);
    const payload = try peer.session_state.subscribeHostPromise(target, @backingInt(reservation.id));
    errdefer peer.session_state.unsubscribeHostPromise(target, payload);
    try self.node.reservePromiseSettlement();
    errdefer self.node.releasePromiseSettlement();
    return reservation.commit(self, .{ .origin = .{ .answer = .{
        .peer_handle = session.peer_handle,
        .target = target,
        .payload = payload,
    } } });
}

/// Settle a pending promise from the answer it stands for, which has settled.
/// Memory pressure leaves the action retryable, and outbound pressure on the
/// work that follows waits as an inline give's settle does. Any other refusal
/// met before the row changes state breaks the promise with it, since
/// repeating the action could not change the answer.
pub fn settle(self: *Host, id: capability.PromiseId) !host_pump.ActionOutcome {
    const row = self.capability_promises.getPtr(id) orelse return .done;
    const answer = switch (row.origin) {
        .answer => |answer| answer,
        .inline_give, .vow => unreachable,
    };
    const session = self.sessions.get(answer.peer_handle) orelse return .done;
    const peer = session.served.port.peer;
    const payload = answer.payload orelse unreachable;
    switch (engine.resolution_chain.followAnswer(peer, answer.target, payload)) {
        .terminal => |terminal| switch (terminal.resolution) {
            .fulfill => |argument| switch (argument) {
                .reference => |reference| switch (reference) {
                    .near, .far, .routed => {
                        const lifted = identity.liftCapabilityTracked(self, session, reference) catch |err| {
                            if (host_pump.retriesLater(err)) return err;
                            return capability_promise.breakPromise(self, id, engine.Broken.unnamed(@errorName(err)));
                        };
                        row.state = .{ .settling = lifted };
                        self.commitCapabilityLift(lifted);
                        return capability_promise.fulfillLifted(self, id, lifted);
                    },
                    .promise => unreachable,
                    .sturdy => return capability_promise.breakPromise(self, id, engine.Broken.unnamed(uncallable_reason)),
                    .broken => |broken| return capability_promise.breakPromise(self, id, engine.Broken.partner(broken.message)),
                },
                else => return fulfillData(self, id, session, terminal.target.payload, argument),
            },
            .@"break" => |reason| return capability_promise.breakPromise(self, id, engine.Broken.partner(reason.message)),
        },
        .terminal_break => |message| return capability_promise.breakPromise(self, id, engine.Broken.unnamed(message)),
        .pending => |next| return moveSubscription(self, id, session, next) catch |err| {
            if (host_pump.retriesLater(err)) return err;
            return capability_promise.breakPromise(self, id, engine.Broken.unnamed(@errorName(err)));
        },
    }
}

/// A capability another session holds: its home, and the kind the home named
/// it under.
pub const RemoteTarget = struct {
    peer_handle: engine.PeerHandle,
    kind: model.RefKind,

    /// Null for a route whose home or import is gone.
    pub fn fromRoute(route: ?engine.Node.Routed) ?RemoteTarget {
        const found = route orelse return null;
        return .{ .peer_handle = found.peer_handle, .kind = found.target.far.kind };
    }
};

/// The remote capability `settle` will find `answer` settled to. Null while
/// the answer waits, and when it settled to anything no session holds.
pub fn settledTarget(self: *Host, answer: Answer) ?RemoteTarget {
    const session = self.sessions.get(answer.peer_handle) orelse return null;
    const payload = answer.payload orelse return null;
    const terminal = switch (engine.resolution_chain.followAnswer(session.served.port.peer, answer.target, payload)) {
        .terminal => |terminal| terminal,
        .terminal_break, .pending => return null,
    };
    if (terminal.resolution != .fulfill or terminal.resolution.fulfill != .reference) return null;
    const reference = terminal.resolution.fulfill.reference;
    return switch (reference) {
        .far, .routed => .fromRoute(self.node.routeReference(session.peer_handle, reference)),
        .near, .promise, .sturdy, .broken => null,
    };
}

/// The answer resolved to another of the session's open questions. One that
/// is this promise's own projection back to the partner closes a loop nothing
/// outside it settles, so the promise breaks. A pending promise linked to it
/// absorbs this row's work, and this row settles to it. A broken one that
/// still owes it as a projection breaks this row with its own reason.
/// Otherwise the subscription moves, with every fallible step before the row
/// changes, so a refusal leaves it subscribed where it was.
fn moveSubscription(
    self: *Host,
    id: capability.PromiseId,
    session: *HostSession,
    next: engine.AnswerTarget,
) !host_pump.ActionOutcome {
    const peer = session.served.port.peer;
    if (peer.session_state.answerPayloadForTarget(next)) |shared| if (shared.hostPromise()) |promise| {
        const linked: capability.PromiseId = @fromBackingInt(promise);
        const linked_row = self.capability_promises.getPtr(linked) orelse unreachable;
        switch (linked_row.state) {
            .pending, .settling, .settling_data => return fulfillWithPromise(self, id, linked),
            .breaking, .broken => |*held| {
                // The break may move the map, so the reason leaves the row first.
                const failure = held.*;
                return capability_promise.breakPromise(self, id, failure.broken());
            },
            // A fulfilled promise holds no projection, so no link names it.
            .fulfilled, .fulfilled_data => unreachable,
        }
    };
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    const answer = &row.origin.answer;
    try self.node.reservePromiseSettlement();
    errdefer self.node.releasePromiseSettlement();
    const next_payload = try peer.session_state.moveHostPromise(answer.target, answer.payload.?, next, @backingInt(id));
    answer.target = next;
    answer.payload = next_payload;
    return .done;
}

/// Settle `id` to the promise `target`, which stands for the same eventual
/// answer: queued operations and owed projections move to the target row and
/// `id` fulfills with a retain on it, so routing follows the chain. A target
/// that leads back to `id`, itself or through the data it is settling to,
/// breaks `id` before anything moves.
fn fulfillWithPromise(self: *Host, id: capability.PromiseId, target: capability.PromiseId) !host_pump.ActionOutcome {
    if (promise_chain.endRefusal(self, id, target, 0)) |message|
        return capability_promise.breakPromise(self, id, engine.Broken.unnamed(message));
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    const target_row = self.capability_promises.getPtr(target) orelse unreachable;
    std.debug.assert(target_row.state.isPending());
    try operations.reserveMove(self, row, target_row);
    try target_row.projections.ensureUnusedCapacity(self.allocator, row.projections.items.len);
    try capability_promise.settleAgain(self, target, target_row);
    const ref = try self.capabilities.retainTarget(self.allocator, .{ .deferred = target });
    target_row.abandoned = false;
    operations.moveQueuedReserved(self, id, row, target_row, target);
    for (row.projections.items) |projection| {
        target_row.projections.appendAssumeCapacity(projection);
        promise_projection.enter(self, target, projection);
    }
    row.projections.clearRetainingCapacity();
    capability_promise.finishOrigin(self, id, row);
    return capability_promise.completeFulfilled(self, id, ref);
}

/// Own the settled data under the origin session, then finish what was
/// queued against the promise. The data is held in the row across a park.
/// Data this Host cannot receive breaks the promise, as `liftSettled` does.
fn fulfillData(
    self: *Host,
    id: capability.PromiseId,
    session: *HostSession,
    stored: *const engine.AnswerPayload,
    argument: model.Argument,
) !host_pump.ActionOutcome {
    var room = settled_data.Room.forLift(self);
    const data = ownAnswerData(self, session, stored, argument, .partner, .{ .room = &room }) catch |err| {
        if (host_pump.retriesLater(err)) return err;
        return capability_promise.breakPromise(self, id, engine.Broken.unnamed(@errorName(err)));
    };
    const state = dataState(self, id, data);
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    row.state = state;
    if (state == .breaking) return capability_promise.resumeBreak(self, id);
    return finishData(self, id);
}

/// Own the settled data `stored` holds for one of `session`'s answers, and
/// charge the copy to the session. The partner chooses how often it names a
/// settled answer, and each row owns its copy, so the session's
/// `max_lifted_answer_bytes` bounds what the copies hold at once. The charge
/// is the one the session took to retain the resolution. It is taken before
/// the copy, because the copy owns the settled answers inside the data through
/// here as well, and each must see what the ones around it hold.
///
/// The data is read through the answer's promise at `at`, and the room there
/// is charged for the stored value before the copy, so a copy that fails costs
/// the lift as much as one it keeps.
fn ownAnswerData(
    self: *Host,
    session: *HostSession,
    stored: *const engine.AnswerPayload,
    argument: model.Argument,
    custody: capability_lift.Custody,
    at: capability_lift.Nest,
) !Row.SettledData {
    const state = &session.served.port.peer.session_state;
    const bytes = try state.chargeHostData(stored.resolution_charge);
    errdefer state.returnHostData(bytes);
    try at.room.read(&argument);
    var data = try ownData(self, session, argument, custody, at);
    data.charge = bytes;
    return data;
}

/// The state `id` takes for the data it is about to settle to: the data,
/// held until the pump finishes the settlement, or the break for data the
/// promise may not settle to (`settled_data.refusal`), with the data released.
/// Every data settlement of a row that already exists is staged through here,
/// before anything projects or fulfills with it. The release may add or
/// remove promise rows, so the row is fetched after.
pub fn dataState(self: *Host, id: capability.PromiseId, data: Row.SettledData) Row.State {
    var owned = data;
    const message = settled_data.refusal(self, id, &owned.value) orelse return .{ .settling_data = owned };
    const row = self.capability_promises.getPtr(id) orelse unreachable;
    releaseData(self, &owned, row.origin.peer());
    return .{ .breaking = Row.Failure.init(engine.Broken.unnamed(message)) };
}

/// Own `argument` under `session`: one arena holds the value, and every
/// capability inside it holds a Host retain. The vow origin stages its data
/// settlement through this. That data arrived in one frame and is copied once
/// per vow, so it takes no session charge and none of the room at `at`, which
/// is left for the settled answers the data names.
pub fn ownData(
    self: *Host,
    session: *HostSession,
    argument: model.Argument,
    custody: capability_lift.Custody,
    at: capability_lift.Nest,
) !Row.SettledData {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    // Before any retain is taken, so a refusal here has nothing to undo.
    const seat = try arena.allocator().create(Row.SettledData.Seat);
    const value = switch (custody) {
        .borrowed => |receipts| try capability_lift.ownNested(self, session, arena.allocator(), argument, receipts, at),
        .partner, .queued => try capability_lift.ownValueAt(self, session, arena.allocator(), argument, custody.input(), at),
    };
    return .{ .arena = arena, .value = value, .seat = seat };
}

/// Own a clone of `value` for a promise: a Host retain per capability inside
/// it, and one arena for the rest. The vow origin stages a completion its row
/// kept through this (ADR-0068), since the row keeps its own copy for a later
/// ask.
pub fn cloneData(self: *Host, value: value_mod.Value) !Row.SettledData {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const seat = try arena.allocator().create(Row.SettledData.Seat);
    var retained: std.ArrayList(capability.Ref) = .empty;
    errdefer promise_values.rollbackRetains(self, retained.items);
    const cloned = try promise_values.cloneValues(self, arena.allocator(), &.{value}, &retained);
    return .{ .arena = arena, .value = cloned[0], .seat = seat };
}

/// Give back what settled data owns: a Host retain per capability inside it
/// and the arena. Terminal, as every release of a settled row's holdings is.
/// `origin_peer` is the peer of the row's origin, which the caller reads
/// before the row leaves.
pub fn releaseData(self: *Host, data: *Row.SettledData, origin_peer: ?engine.PeerHandle) void {
    capability_lower.releaseValueCapabilitiesTerminal(self, &.{data.value});
    discardData(self, data, origin_peer);
}

/// Free settled data whose capabilities another owner releases, and return
/// its charge to the origin session that took it.
pub fn discardData(self: *Host, data: *Row.SettledData, origin_peer: ?engine.PeerHandle) void {
    if (data.charge != 0) returnCharge(self, origin_peer.?, data.charge);
    data.arena.deinit();
}

/// Break each queued send and tell, fulfill each queued listen, project the
/// data to every recipient owed it, then settle the row. Operations run first
/// because a fulfilled listen may pass the promise on and owe one more
/// projection. What outbound pressure refuses stays owed and waits on the
/// session that refused it, and a listener or recipient the data cannot be
/// lowered for hears the refusal as its break.
pub fn finishData(self: *Host, id: capability.PromiseId) !host_pump.ActionOutcome {
    var row = self.capability_promises.getPtr(id) orelse return .done;
    const value = row.state.settling_data.value;
    // A projection that ends its recipient's session runs listeners, and the
    // row still takes their operations, so both drains run until neither has
    // work left.
    while (true) {
        // Firing a vow may run an in-process listener that releases this promise
        // or rehashes the Host tables, so each operation is detached first and
        // the row refetched after.
        while (true) {
            row = self.capability_promises.getPtr(id) orelse return .done;
            if (!row.hasOperations()) break;
            const pending = &row.operations().unpoppedMut()[0];
            switch (pending.action) {
                .send, .tell => {
                    operations.releaseRetainedForSettle(self, pending) catch |err| {
                        switch (try promise_pressure.settleRefusal(self, id, null, pending.retainedMessage().?.values, err)) {
                            .waits => return .done,
                            // tolerant: no session's room admits the release,
                            // so it ends as any other refused release does
                            // (`operations.releaseRetainedForSettle`).
                            .lasting => operations.releaseRetainedCapabilitiesTerminal(self, pending),
                        }
                    };
                    row = self.capability_promises.getPtr(id) orelse return .done;
                    var owned = row.removeOperation(self, id, 0);
                    operations.failAnswer(self, &owned, engine.Broken.unnamed(uncallable_reason));
                    operations.finishTell(self, &owned);
                    owned.deinit();
                },
                .listen => {
                    const vow_id = pending.resultVow().?;
                    // A listener whose session left went with that session's vows.
                    const source = self.sessions.get(pending.source.peer() orelse unreachable) orelse {
                        row.advanceOperation(self, id);
                        continue;
                    };
                    var scratch = std.heap.ArenaAllocator.init(self.allocator);
                    defer scratch.deinit();
                    // An in-process listener takes its own retains during the
                    // fire, so the lowering is a local borrow, as a resolver's
                    // local settlement is.
                    var prepared = self.prepareValues(source, scratch.allocator(), &.{value}) catch |err| {
                        const refusal = switch (try promise_pressure.settleRefusal(self, id, source.peer_handle, &.{value}, err)) {
                            .waits => return .done,
                            .lasting => |cause| cause,
                        };
                        row.advanceOperation(self, id);
                        if (self.vows.contains(vow_id)) self.fireVow(vow_id, .{ .broken = engine.Broken.unnamed(@errorName(refusal)) });
                        continue;
                    };
                    defer prepared.deinit();
                    row.advanceOperation(self, id);
                    self.fireVow(vow_id, .{ .fulfilled = prepared.values[0] });
                    prepared.finishLocalBorrow();
                },
            }
        }
        var next = row.projections.items.len;
        while (capability_promise.nextOwedProjection(self, id, row, &next)) |owed| {
            projectData(self, owed.recipient, owed.projection, value) catch |err| {
                row = try capability_promise.refuseProjection(self, id, row, &next, owed.recipient, value, err) orelse return .done;
                continue;
            };
            _ = promise_projection.removeAt(self, id, row, next);
        }
        if (!row.hasOperations()) break;
    }
    // Each projection left waits on the session that refused it.
    if (row.projections.items.len != 0) return .done;
    capability_promise.finishOrigin(self, id, row);
    var data = row.state.settling_data;
    const origin_peer = row.origin.peer();
    if (capability_promise.prepareFulfillment(self, id, row)) {
        row.state = .{ .fulfilled_data = data };
    } else {
        releaseData(self, &data, origin_peer);
    }
    return .done;
}

/// Lower the data into the recipient's session and resolve the projection
/// with it. The prepared lowering rolls back on every refusal.
fn projectData(self: *Host, recipient: *HostSession, projection: Row.Projection, value: value_mod.Value) !void {
    var scratch = std.heap.ArenaAllocator.init(self.allocator);
    defer scratch.deinit();
    var prepared = try self.prepareValues(recipient, scratch.allocator(), &.{value});
    defer prepared.deinit();
    try recipient.served.port.peer.sendAnswerTargetResolutionCopying(
        projection.answer_target,
        .{ .fulfill = prepared.values[0] },
    );
    host_pump.markDirty(self, projection.peer_handle);
    _ = prepared.commit();
}

/// Observe settled data or a break: the vow carries the original outcome
/// before it is returned, so its completion is already queued for the
/// embedder. There is nothing left to cancel on it.
pub fn listenSettled(self: *Host, id: capability.PromiseId, source: *HostSession) !u64 {
    try self.admitSessionOperation(source);
    try self.checkSession(source);
    const row = self.capability_promises.getPtr(id) orelse return error.UnknownCapability;
    const value = switch (row.state) {
        .breaking, .broken => |*failure| return settledObservation(self, id, source, .{
            .broken = failure.broken(),
        }),
        .fulfilled_data => |data| data.value,
        else => unreachable,
    };
    var scratch = std.heap.ArenaAllocator.init(self.allocator);
    defer scratch.deinit();
    var prepared = try self.prepareValues(source, scratch.allocator(), &.{value});
    defer prepared.deinit();
    const vow_id = try settledObservation(self, id, source, .{ .fulfilled = prepared.values[0] });
    prepared.finishLocalBorrow();
    return vow_id;
}

fn settledObservation(self: *Host, id: capability.PromiseId, source: *HostSession, resolution: actors.Resolution) !u64 {
    const vow_id = try self.mintDeferredVow(source, .{
        .owner = @backingInt(id),
        .func = nothingToCancel,
        .terminal_func = nothingToCancelTerminal,
    });
    self.fireVow(vow_id, resolution);
    return vow_id;
}

fn nothingToCancel(_: *Host, _: u64, _: u64) PendingCancel.CancelError!void {}

fn nothingToCancelTerminal(_: *Host, _: u64, _: u64) void {}

/// Leave the answer's subscription: give back the Node seat if the settlement
/// never published, then the session's mark, count, and payload retain. Only
/// a held retain names its session: a row forgotten at teardown holds none,
/// and its session may be gone by the time the row is released.
fn unsubscribe(self: *Host, answer: *Answer) void {
    const payload = answer.payload orelse return;
    answer.payload = null;
    if (!payload.host_promise_notified) self.node.releasePromiseSettlement();
    const session = self.sessions.get(answer.peer_handle) orelse unreachable;
    session.served.port.peer.session_state.unsubscribeHostPromise(answer.target, payload);
}

/// A subscribed row reached its settlement or broke.
pub const finished = unsubscribe;
