//! One session's projection of a Vat onto CapTP wire names.

const std = @import("std");
const engine = @import("engine");
const model = @import("model");
const ingress_mod = @import("ingress.zig");
const serve_mod = @import("serve.zig");
const vat_mod = @import("mod.zig");
const vows = @import("vows.zig");

const Vat = vat_mod.Vat;
const Ref = vat_mod.Ref;
const Vow = vat_mod.Vow;
const VowLocation = vat_mod.VowLocation;
const ListenerReservation = vat_mod.ListenerReservation;
const Message = vat_mod.Message;
const Delivery = vat_mod.Delivery;
const IngressId = vat_mod.IngressId;
const ResolveInterceptor = vat_mod.ResolveInterceptor;
const Listener = vat_mod.Listener;
const Outcome = vat_mod.Outcome;
const Error = vat_mod.Error;

/// One CapTP session's projection of a Vat: wire peer, export positions, and
/// far-vow settlement. A Port owns names and authority that exist only on that
/// session. The Vat owns the actor graph and turn machinery shared by every
/// Port attached to it.
pub const Port = struct {
    allocator: std.mem.Allocator,
    /// Borrowed from the Node that owns this session's Peer allocation.
    peer: *engine.Peer,
    /// Causal/admission identity in the Vat. Standalone Ports use `.local`.
    /// A multi-Port Host assigns one minted ingress per session.
    ingress: IngressId = .local,
    resolve_interceptor: ?ResolveInterceptor = null,
    /// Listener for a far send's vow, keyed by the question's identity in
    /// this Port's outbound answer namespace. Dense storage lets bulk failure
    /// pop one listener before each callback in O(1), while cancellation
    /// still sees the rest.
    far_listeners: std.array_hash_map.Auto(engine.OutboundAnswerTarget, Listener) = .empty,
    /// A bulk break consumes every answer minted before it, including sends
    /// without observers: a vow whose row stamp is at or below this watermark
    /// is broken. Fresh sends after the break may still be observed.
    far_broken_stamp: u64 = 0,
    /// The binding at each export position on this Port.
    exports: std.AutoHashMapUnmanaged(u64, Binding) = .empty,
    /// Canonical export position already projecting a local actor.
    reverse_exports: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    /// The position's actor and its chain of aliases on this Port. Only the
    /// canonical position can have been projected. Explicit aliases survive
    /// wire GC because a published name may still resolve to them.
    pub const Binding = struct {
        actor: u64,
        /// Next binding for the actor. The tail names its own position.
        next_alias: u64,
    };

    pub fn init(allocator: std.mem.Allocator, peer: *engine.Peer) Port {
        return .{ .allocator = allocator, .peer = peer };
    }

    /// Tear down this Port, releasing the export-binding root each projected
    /// actor held (ADR-0014): a session's closure releases exactly the
    /// retains that session held, never the actor itself.
    /// The heap bytes this Port's own tables hold, with each at its
    /// capacity. The Peer's are counted by `engine.Peer.heldBytes`.
    pub fn heldBytes(self: *const Port) usize {
        const held = @TypeOf(self.peer.session_state);
        return held.heldMapBytes(self.exports) + held.heldMapBytes(self.reverse_exports) +
            self.far_listeners.entries.capacity * (@sizeOf(engine.OutboundAnswerTarget) + @sizeOf(Listener) + @sizeOf(u32));
    }

    pub fn deinit(self: *Port, vat: *Vat) void {
        var bound = self.reverse_exports.keyIterator();
        while (bound.next()) |actor_id| vat.releaseActor(actor_id.*);
        vows.freeOwnedForwardContexts(vat, &self.far_listeners);
        self.far_listeners.deinit(self.allocator);
        self.exports.deinit(self.allocator);
        self.reverse_exports.deinit(self.allocator);
        const peer = self.peer;
        self.* = undefined;
        // The Peer is borrowed and outlives this Port, and a released session
        // still answers from it until its release returns.
        self.peer = peer;
    }

    /// Install (or clear) the fulfilled-reply interceptor for this session.
    pub fn setResolveInterceptor(self: *Port, interceptor: ?ResolveInterceptor) void {
        self.resolve_interceptor = interceptor;
    }

    /// Location-transparent eventual-send through this session projection,
    /// on this Port's ingress.
    pub fn send(self: *Port, vat: *Vat, target: Ref, msg: Message) Error!Vow {
        return switch (target) {
            .local => |id| .{ .local = try ingress_mod.enqueueLocal(vat, self.ingress, self, id, msg, .answered) },
            .far => |far| self.sendFarTo(vat, .{ .far = far }, msg),
        };
    }

    fn sendFarTo(self: *Port, vat: *Vat, target: model.Reference, msg: Message) Error!Vow {
        const answer = try self.peer.allocateAnswer();
        errdefer releaseReservedAnswer(self, answer);
        try farDeliverTo(vat, self, target, msg, answer.position);
        return .{ .far = answer };
    }

    /// `send` for a delivery whose arguments may be lent as views. The Port
    /// decides how it leaves (ADR-0064): arguments behind an owned slice go
    /// as that message, a far delivery whose views session validation
    /// counted no reference in leaves as freight, certified and encoded in
    /// place with nothing copied, views to a local actor are lent to the
    /// queue, whose clone is the one copy of their byte leaves, and any other
    /// views to a far actor are materialized once into the vat's allocator
    /// and freed when the wire has taken them.
    pub fn sendDelivery(self: *Port, vat: *Vat, target: Ref, delivery: Delivery) Error!Vow {
        if (delivery.args.ownedSlice()) |args| return self.send(vat, target, .{ .verb = delivery.verb, .args = args });
        switch (target) {
            .local => |id| return .{ .local = try enqueueLocalDelivery(vat, self, id, delivery, .answered) },
            .far => |far| {
                const answer = try self.peer.allocateAnswer();
                errdefer releaseReservedAnswer(self, answer);
                try farDeliverViews(vat, self, .{ .far = far }, delivery, answer.position);
                return .{ .far = answer };
            },
        }
    }

    /// `sendDelivery` with no answer.
    pub fn tellDelivery(self: *Port, vat: *Vat, target: Ref, delivery: Delivery) Error!void {
        if (delivery.args.ownedSlice()) |args| return self.tell(vat, target, .{ .verb = delivery.verb, .args = args });
        switch (target) {
            .local => |id| _ = try enqueueLocalDelivery(vat, self, id, delivery, .unanswered),
            .far => |far| try farDeliverViews(vat, self, .{ .far = far }, delivery, null),
        }
    }

    /// Promise-pipelined eventual-send through this Port's answer namespace.
    /// A vow whose question the session has dropped is settled as far as
    /// this Port can tell, so pipelining onto it is refused.
    pub fn sendToAnswer(self: *Port, vat: *Vat, answer: engine.OutboundAnswerTarget, msg: Message) Error!Vow {
        if (!self.peer.session_state.hasLiveOutboundAnswer(answer)) return error.AlreadySettled;
        return self.sendFarTo(vat, .{ .promise = .{ .answer_position = answer.position } }, msg);
    }

    /// Fire-and-forget eventual-send through this Port's answer namespace.
    pub fn tellToAnswer(self: *Port, vat: *Vat, answer: engine.OutboundAnswerTarget, msg: Message) Error!void {
        if (!self.peer.session_state.hasLiveOutboundAnswer(answer)) return error.AlreadySettled;
        return farDeliverTo(vat, self, .{ .promise = .{ .answer_position = answer.position } }, msg, null);
    }

    /// `send` with no answer.
    pub fn tell(self: *Port, vat: *Vat, target: Ref, msg: Message) Error!void {
        switch (target) {
            .local => |id| _ = try ingress_mod.enqueueLocal(vat, self.ingress, self, id, msg, .unanswered),
            .far => |far| try farDeliverTo(vat, self, .{ .far = far }, msg, null),
        }
    }

    /// Observe a local Vat vow or a far vow in this Port's answer namespace.
    pub fn on(self: *Port, vat: *Vat, vow: Vow, listener: Listener) Error!void {
        switch (vow) {
            .local => try vat.on(vow, listener),
            .far => |answer| {
                if (!self.farObservable(answer)) return error.AlreadySettled;
                const gop = try self.far_listeners.getOrPut(self.allocator, answer);
                if (gop.found_existing) return error.AlreadyListening;
                gop.value_ptr.* = listener;
            },
        }
    }

    /// Remove and return one pending vow listener without settling the vow.
    /// This is the lifetime inverse of `on`: callers that own the listener
    /// context can retire it while the underlying local turn or wire answer
    /// continues independently.
    pub fn takeListener(self: *Port, vat: *Vat, vow: Vow) ?Listener {
        return switch (vow) {
            .local => vat.takeListener(vow),
            .far => |answer| if (self.far_listeners.fetchSwapRemove(answer)) |entry| entry.value else null,
        };
    }

    /// Rollback removed the send before this notification. Its observer can
    /// still cancel through takeListener while another failure listener runs.
    pub fn breakRetracted(self: *Port, answer: engine.OutboundAnswerTarget, broken: engine.Broken) void {
        const entry = self.far_listeners.fetchSwapRemove(answer) orelse return;
        entry.value.func(entry.value.ctx, .{ .broken = broken });
    }

    /// Reserve the exact listener table a not-yet-committed send will use.
    /// Keeping this at the Port seam prevents Host and other adapters from
    /// reaching into Vat or per-session listener maps independently.
    pub fn reserveListener(self: *Port, vat: *Vat, location: VowLocation) Error!ListenerReservation {
        switch (location) {
            .local => try vows.reserveLocalListener(vat),
            .far => try self.far_listeners.ensureUnusedCapacity(self.allocator, 1),
        }
        return .{ .location = location };
    }

    /// Install into capacity reserved before the vow-producing operation.
    /// Fresh vows cannot already be listened on or settled until their caller
    /// drives the Vat/Port, so violating either assertion is an adapter bug.
    pub fn onReserved(
        self: *Port,
        vat: *Vat,
        reservation: ListenerReservation,
        vow: Vow,
        listener: Listener,
    ) void {
        switch (vow) {
            .local => |id| {
                std.debug.assert(reservation.location == .local);
                vows.onReservedLocal(vat, id, listener);
            },
            .far => |answer| {
                std.debug.assert(reservation.location == .far);
                std.debug.assert(self.farObservable(answer));
                std.debug.assert(!self.far_listeners.contains(answer));
                self.far_listeners.putAssumeCapacity(answer, listener);
            },
        }
    }

    /// Whether a far vow in this Port's answer namespace can still be
    /// observed: minted after the last bulk break, and neither settled nor
    /// consumed at the session.
    fn farObservable(self: *const Port, answer: engine.OutboundAnswerTarget) bool {
        return answer.row_id > self.far_broken_stamp and self.peer.canObserveAnswer(answer);
    }

    /// Dispatch one inbound event under this Port's causal ingress.
    pub fn serve(self: *Port, vat: *Vat, event: *engine.Event) !bool {
        const state = try ingress_mod.ingressState(vat, self.ingress);
        state.active_turns += 1;
        defer {
            state.active_turns -= 1;
            self.collectReleased(vat);
        }
        return serve_mod.serve(vat, self, event);
    }

    /// Dispose eligible positions at a turn boundary. A retained event or
    /// queued local message holds each projected actor it still names. A raw
    /// poll/serve loop can call this after disposing its final event. Served
    /// performs that collection as part of the same drive.
    pub fn collectReleased(self: *Port, vat: *Vat) void {
        const table = &self.peer.session_state.exports;
        if (!table.hasReleasedActor()) return;
        // best-effort: a closed ingress has handed its remaining bindings to Port teardown.
        const state = ingress_mod.ingressState(vat, self.ingress) catch return;
        if (state.active_turns != 0) return;
        while (table.takeReleasedActor()) |position| {
            _ = self.unbindExport(vat, position.int());
        }
    }

    pub fn settleFar(self: *Port, vat: *Vat, answer: engine.OutboundAnswerTarget, outcome: Outcome) Error!bool {
        return serve_mod.settleFar(vat, self, answer, outcome);
    }

    pub fn breakFarVows(self: *Port, message: []const u8) void {
        serve_mod.breakFarVows(self, message);
    }

    /// Bind an already-spawned local actor to export `position` so a partner's
    /// deliveries to that position run the actor (dispatched by `serve`). This
    /// is the numeric-position primitive. The by-name publish verb one layer
    /// up (`Served.publish`, `driver.Session.publish`) rides on it. Binding
    /// *reserves* the position, it does not grant it: the partner can address
    /// the actor only once its reference first marshals onto the wire, or
    /// after an explicit `peer.exportObject` grant (ADR-0027). Only a local
    /// actor can be bound, a far ref already lives elsewhere, so a far ref
    /// returns `NotLocal`.
    pub fn bindExport(self: *Port, vat: *Vat, actor: Ref, position: u64) !void {
        return self.bind(vat, actor, position, false);
    }

    fn bind(self: *Port, vat: *Vat, actor: Ref, position: u64, projected: bool) !void {
        const local_id = switch (actor) {
            .local => |a| a,
            .far => return error.NotLocal,
        };
        // Reject a collision before touching the peer: the export to actor map is
        // authority (it decides which local object a partner reaches), so a second
        // bind to the same position fails loud rather than orphaning the first.
        try self.reverse_exports.ensureUnusedCapacity(self.allocator, 1);
        const gop = try self.exports.getOrPut(self.allocator, position);
        if (gop.found_existing) return error.AlreadyPublished;
        // getOrPut inserted the key with an undefined value; if registering the
        // export fails, drop the half-inserted entry so the map never holds a
        // position the peer doesn't actually export.
        errdefer std.debug.assert(self.exports.remove(position));
        try self.peer.reserveExport(position);
        gop.value_ptr.* = .{ .actor = local_id, .next_alias = position };
        if (projected) self.peer.session_state.exports.markActorProjection(.from(position), self.peer.session_state.nextStoreStamp());
        if (self.reverse_exports.get(local_id)) |head| {
            const first = self.exports.getPtr(head).?;
            if (first.next_alias != head) gop.value_ptr.next_alias = first.next_alias;
            first.next_alias = position;
        } else {
            self.reverse_exports.putAssumeCapacity(local_id, position);
            // The actor's first binding on this Port is a rooting relationship
            // (ADR-0014), released by rollback of the last binding, the
            // partner's last release of a projected position, or Port teardown.
            vat.retainActor(local_id);
        }
    }

    /// The local `Ref` bound to wire export `position`, or null when no actor
    /// is exported there, the inverse of `bindExport`'s position-to-actor map.
    /// A surface that receives a near reference (which names an object by its
    /// wire export position, not its vat-local actor id) resolves it through
    /// here so a position is never mistaken for an actor id. `serve` resolves
    /// an inbound deliver's target the same way.
    pub fn refForExport(self: *const Port, position: u64) ?Ref {
        const binding = self.exports.get(position) orelse return null;
        return .{ .local = binding.actor };
    }

    pub const Projection = struct {
        near: model.NearRef,
        created: bool,
    };

    /// Undo a bind that never became shared with the partner. Dropping the
    /// actor's last binding on this Port also releases the export-binding
    /// root that bind took (ADR-0014).
    pub fn rollbackExport(self: *Port, vat: *Vat, actor: Ref, position: u64) void {
        const actor_id = switch (actor) {
            .local => |id| id,
            .far => unreachable,
        };
        const removed = self.unbindExport(vat, position) orelse unreachable;
        std.debug.assert(removed == actor_id);
    }

    /// Remove the position, releasing the actor root when its last alias goes.
    fn unbindExport(self: *Port, vat: *Vat, position: u64) ?u64 {
        const entry = self.exports.fetchRemove(position) orelse return null;
        const binding = entry.value;
        const actor_id = binding.actor;
        const canonical = self.reverse_exports.getPtr(actor_id).?;
        if (canonical.* == position) {
            if (binding.next_alias == position) {
                std.debug.assert(self.reverse_exports.remove(actor_id));
                vat.releaseActor(actor_id);
            } else canonical.* = binding.next_alias;
        } else {
            // A projected position is always first. Only explicit rollback
            // can remove a middle alias, and visits only this actor's chain.
            var previous = canonical.*;
            while (self.exports.get(previous).?.next_alias != position)
                previous = self.exports.get(previous).?.next_alias;
            self.exports.getPtr(previous).?.next_alias = if (binding.next_alias == position) previous else binding.next_alias;
        }
        self.peer.session_state.releaseUnsharedExport(.from(position));
        return actor_id;
    }

    /// Reuse or lazily mint this Port's canonical wire position for `actor`,
    /// reporting whether this call created the row. The receipt lets a caller
    /// whose larger transaction later fails roll back only authority it minted.
    pub fn prepareProjection(self: *Port, vat: *Vat, actor: Ref) !Projection {
        const actor_id = switch (actor) {
            .local => |id| id,
            .far => return error.NotLocal,
        };
        if (self.reverse_exports.get(actor_id)) |position| return .{
            .near = model.NearRef.object(position),
            .created = false,
        };
        _ = try engine.Event.Custody.link(&self.peer.session_state);
        return .{ .near = try self.bindFresh(vat, actor, true), .created = true };
    }

    /// Mint a position whose explicit owner retires the binding. Private
    /// pipeline forwarders belong to the answer that created them.
    pub fn bindOwnedExport(self: *Port, vat: *Vat, actor: Ref) !model.NearRef {
        return self.bindFresh(vat, actor, false);
    }

    fn bindFresh(self: *Port, vat: *Vat, actor: Ref, projected: bool) !model.NearRef {
        const position = try self.peer.exportNextObject();
        errdefer self.peer.session_state.releaseUnsharedExport(.from(position));
        try self.bind(vat, actor, position, projected);
        return model.NearRef.object(position);
    }

    /// Reuse or lazily mint this Port's canonical wire position for `actor`.
    pub fn projectActor(self: *Port, vat: *Vat, actor: Ref) !model.NearRef {
        return (try self.prepareProjection(vat, actor)).near;
    }
};

/// Views to a local actor are lent to the queue (`Delivery.lendMessage`): the
/// message's spines sit in an arena that ends with this call, and the queue's
/// clone is the one copy of its byte leaves.
fn enqueueLocalDelivery(vat: *Vat, port: *Port, id: u64, delivery: Delivery, answered: ingress_mod.Answer) Error!u64 {
    var arena = std.heap.ArenaAllocator.init(vat.allocator);
    defer arena.deinit();
    const message = try delivery.lendMessage(arena.allocator());
    return ingress_mod.enqueueLocal(vat, port.ingress, port, id, message, answered);
}

fn materialize(vat: *Vat, delivery: Delivery) Error!Message {
    return .{ .verb = delivery.verb, .args = delivery.args.toSliceDepth(vat.allocator, 0, .copied, .local) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.MalformedView => Error.MalformedView,
        error.ValueTooDeep => Error.ValueTooDeep,
    } };
}

/// Return the answer a far send reserved and never carried. The engine
/// admits a send in two steps: every fallible one runs first and leaves the
/// reservation untouched, and the one that installs the answer row cannot
/// fail. A send staged at the Node owns its answer from then on, and a row a
/// turn's retraction retires is retired by it. So the answer is the Port's
/// to return exactly while it is still reserved.
fn releaseReservedAnswer(port: *Port, answer: engine.OutboundAnswerTarget) void {
    const session_state = &port.peer.session_state;
    if (session_state.outbound_answers.reservedStamp(answer.position) == null) return;
    session_state.abandonOutboundAnswer(answer.position);
}

/// Inside a turn the Port enrolls before a far send, so the send is
/// retractable if the turn fails (ADR-0058), and an answered send reserves
/// the break its retraction fires.
fn enrollFarSend(vat: *Vat, port: *Port, answered: bool) Error!void {
    const peer = port.peer;
    if (vat.turn_depth != 0 and !peer.provisional.isOpen()) {
        try vat.enrollTurn(.{ .ctx = port, .commit = commitTurn, .abort = abortTurn });
        peer.openProvisional();
    }
    if (vat.turn_depth != 0 and answered) try @import("turn_commit.zig").reserveBreak(vat);
}

fn releaseBreakReservation(vat: *Vat, answered: bool) void {
    if (vat.turn_depth != 0 and answered) vat.turn_break_reservations -= 1;
}

/// The spine a far `op:deliver` is encoded from: the verb as a leading
/// symbol, then `count` arguments the caller fills in from `head`. `buf`
/// backs the common arity, and a longer spine comes from the vat's
/// allocator, which the caller frees when the spine outgrew `buf`.
fn verbSpine(comptime Elem: type, vat: *Vat, buf: []Elem, verb: ?[]const u8, count: usize) Error!struct { spine: []Elem, head: usize } {
    const has_verb = verb != null;
    const total = std.math.add(usize, count, @intFromBool(has_verb)) catch return error.MalformedView;
    const spine = if (total <= buf.len) buf[0..total] else try vat.allocator.alloc(Elem, total);
    if (verb) |method| spine[0] = .{ .symbol = method };
    return .{ .spine = spine, .head = @intFromBool(has_verb) };
}

/// Encode one far `op:deliver` while the caller's message is borrowed. The
/// outbound queue takes the one owned boundary clone. Only the verb-splice
/// spine is scratch.
fn farDeliverTo(vat: *Vat, port: *Port, target: model.Reference, msg: Message, answer: ?model.AnswerPosition) Error!void {
    const peer = port.peer;
    try enrollFarSend(vat, port, answer != null);
    errdefer releaseBreakReservation(vat, answer != null);
    var buf: [8]model.Argument = undefined;
    const spine = try verbSpine(model.Argument, vat, &buf, msg.verb, msg.args.len);
    defer if (spine.spine.len > buf.len) vat.allocator.free(spine.spine);
    for (msg.args, 0..) |argument, i| spine.spine[spine.head + i] = argument;
    peer.sendBorrowed(.{ .deliver = .{
        .target = target,
        .args = spine.spine,
        .answer = answer,
    } }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ValueTooDeep => error.ValueTooDeep,
        else => Error.SendRejected,
    };
}

/// `farDeliverTo` for a delivery lent as views. One session validation
/// counted no reference in leaves as freight (ADR-0064): the verb is
/// spliced ahead of the views in the same spine, and the peer certifies
/// and encodes the tree in place. Any other views are materialized once,
/// because the tree may name a reference the session must rewrite.
fn farDeliverViews(vat: *Vat, port: *Port, target: model.Reference, delivery: Delivery, answer: ?model.AnswerPosition) Error!void {
    if (delivery.reference_slots != 0) {
        const message = try materialize(vat, delivery);
        defer model.freeArgumentSlice(vat.allocator, message.args);
        return farDeliverTo(vat, port, target, message, answer);
    }
    const peer = port.peer;
    try enrollFarSend(vat, port, answer != null);
    errdefer releaseBreakReservation(vat, answer != null);
    var buf: [8]model.view.Argument = undefined;
    const count = delivery.args.len() catch return error.MalformedView;
    const spine = try verbSpine(model.view.Argument, vat, &buf, delivery.verb, count);
    defer if (spine.spine.len > buf.len) vat.allocator.free(spine.spine);
    var head = spine.head;
    var it = delivery.args.iterator();
    while (it.next() catch return error.MalformedView) |argument| : (head += 1) {
        if (head == spine.spine.len) return error.MalformedView;
        spine.spine[head] = argument;
    }
    if (head != spine.spine.len) return error.MalformedView;
    peer.sendFreight(target, .fromViews(spine.spine), answer) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ValueTooDeep => error.ValueTooDeep,
        else => Error.SendRejected,
    };
}

fn commitTurn(ctx: *anyopaque, vat: *Vat) void {
    _ = vat;
    const port: *Port = @ptrCast(@alignCast(ctx));
    port.peer.commitProvisional();
}

/// Retract the failed turn's far sends. The Vat notifies their listeners only
/// after every participant has undone its effects.
fn abortTurn(ctx: *anyopaque, vat: *Vat, _: engine.Broken) void {
    const port: *Port = @ptrCast(@alignCast(ctx));
    const Breaker = struct {
        port: *Port,
        vat: *Vat,
        fn retracted(erased: *anyopaque, answer: engine.OutboundAnswerTarget) void {
            const self: *@This() = @ptrCast(@alignCast(erased));
            if (self.port.far_listeners.contains(answer)) {
                self.vat.turn_breaks.appendAssumeCapacity(.{ .port = self.port, .answer = answer });
            }
        }
    };
    var breaker: Breaker = .{ .port = port, .vat = vat };
    port.peer.retractProvisional(&breaker, Breaker.retracted);
}
