//! A send with no session, waiting on a promise. It keeps the reply owner a
//! direct send would have used. When the promise settles it is delivered as
//! that direct send would have been: onto the local queue, or over the
//! settled capability's home session (ADR-0068). A direct send returns a
//! full actor queue to its caller. This one has no caller and waits for room.
const std = @import("std");
const actors = @import("actors");
const engine = @import("engine");
const capability = @import("../capability.zig");
const value_mod = @import("../value.zig");
const host_mod = @import("../host.zig");
const local = @import("local_delivery.zig");
const delivery = @import("delivery.zig");
const foreign_forward = @import("foreign_forward.zig");
const routing = @import("capabilities/routing.zig");
const settlement = @import("../vows/settlement.zig");
const release = @import("../vows/release.zig");

pub const Parked = struct {
    /// One reference, taken when the operation queues and given back when
    /// it leaves the queue.
    producer: *local.Producer,
    answer: Answer,

    pub const Answer = union(enum) {
        /// A send or a call. The producer settles through this Host row,
        /// which no session owns.
        row: u64,
        /// A forward. The turn's answer hears the producer's reply. The box
        /// is the queue's until the forward is delivered.
        forward: *foreign_forward.ForeignForward,
        /// Nothing the queue answers for: a tell, or an operation already
        /// delivered, whose delivery owns its answer.
        none,
    };

    /// The delivery owns the answer from here, and a forward's box went
    /// with it.
    pub fn delivered(self: *Parked) void {
        self.answer = .none;
    }

    pub const Delivery = union(enum) {
        /// The session the delivery rides, or null for a local actor.
        delivered: ?engine.PeerHandle,
        /// A local actor's queue is full and its turns will drain it. Nothing
        /// was committed.
        local_queue_full,
    };

    /// Deliver to what the promise settled to. A refusal commits nothing,
    /// so the operation stays queued for a retry or retires with the reason.
    pub fn dispatch(
        self: Parked,
        host: *host_mod.Host,
        resolved: capability.Ref,
        verb: ?[]const u8,
        values: []const value_mod.Value,
        arena: std.mem.Allocator,
    ) !Delivery {
        const far = switch (try routing.applicationTarget(host, resolved)) {
            .session => |far| far,
            .local => |to| {
                // The queue hands on to a promise still pending before it
                // dispatches, so the chain ends at an actor here.
                const actor: routing.LocalTarget = .{ .actor = to.actor };
                // A direct send returns a full queue to a caller who can
                // send again. Nobody is here to, so this one waits for room.
                if (host.vat.localRoom(try local.inputCharge(host, verb, values)) == .full) return .local_queue_full;
                switch (self.answer) {
                    .row => |vow_id| try local.placeRow(host, host.vows.get(vow_id) orelse unreachable, self.producer, actor, verb, values),
                    .forward => |forward| try forward.deliverLocal(actor.actor, verb, values),
                    .none => try local.tellFrom(host, self.producer, actor, verb, values),
                }
                return .{ .delivered = null };
            },
        };
        const lease = if (self.producer.lease) |*lease| lease else return error.NoPendingWork;
        const admission: @import("admission.zig").WorkAdmission = .{ .retained = lease };
        switch (self.answer) {
            .row => |vow_id| {
                const row = host.vows.get(vow_id) orelse unreachable;
                const sent = try delivery.sendObservedValuesAdmitted(host, far.home, far.ref, verb, values, arena, .{
                    .forward = .{ .ctx = row, .func = rowAnswer },
                }, admission);
                row.pending_cancel = .{ .infallible = .{ .owner = sent, .func = cancelRowAnswer } };
            },
            .forward => |forward| try forward.deliverFar(far.home, far.ref, verb, values, arena, admission),
            .none => {
                try admission.check(host);
                const routed = try host.routeCapability(far.home, far.ref, .any_target);
                try host.checkOutboundAdmission(routed.session);
                try delivery.tellRouted(host, routed, verb, values, arena);
            },
        }
        return .{ .delivered = far.home.peer_handle };
    }

    /// The Host row that hears the answer, for a send or a call.
    pub fn resultVow(self: Parked) ?u64 {
        return switch (self.answer) {
            .row => |vow_id| vow_id,
            .forward, .none => null,
        };
    }

    /// The promise broke, or settled to something no message reaches. A
    /// send's or a call's row hears it through the operation's result vow.
    pub fn failForward(self: Parked, reason: engine.Broken) void {
        if (self.answer == .forward) self.answer.forward.fail(reason);
    }
};

/// The answer to a delivery that went out over a session, read against that
/// session into the row's own reply.
fn rowAnswer(ctx: *anyopaque, home: ?engine.PeerHandle, resolution: actors.Resolution) void {
    const row: *settlement.VowRow = @ptrCast(@alignCast(ctx));
    const source = row.role.owning;
    settlement.settleRow(source.host, row, foreign_forward.reply(source, home, resolution));
}

/// A released row stops observing the session answer it waited for.
fn cancelRowAnswer(host: *host_mod.Host, vow_id: u64, sent: u64) void {
    release.cancelObserved(host, sent, host.vows.get(vow_id) orelse unreachable);
}
