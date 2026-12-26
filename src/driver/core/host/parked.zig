//! A send with no session, waiting on a promise. It keeps the reply owner a
//! direct send would have used. When the promise settles it is delivered as
//! that direct send would have been: onto the local queue, or over the
//! settled capability's home session (ADR-0068). A direct send returns a
//! full actor queue to its caller. This one has no caller and waits for room.
const actors = @import("actors");
const engine = @import("engine");
const capability = @import("../capability.zig");
const host_mod = @import("../host.zig");
const local = @import("local_delivery.zig");
const delivery = @import("delivery.zig");
const foreign_forward = @import("foreign_forward.zig");
const routing = @import("capabilities/routing.zig");
const settlement = @import("../vows/settlement.zig");
const release = @import("../vows/release.zig");
const WorkAdmission = @import("admission.zig").WorkAdmission;
const Message = @import("../capability_promise/row.zig").Row.PendingOperation.OwnedMessage;

const Host = host_mod.Host;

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

    pub const Delivery = union(enum) {
        /// The session the delivery rides, or null for a local actor. The
        /// delivery owns the answer now, and a forward's box went with it.
        delivered: ?engine.PeerHandle,
        /// A local actor's queue is full and its turns will drain it. Nothing
        /// was committed.
        local_queue_full,
    };

    /// Deliver to what the promise settled to. A refusal commits nothing,
    /// so the operation stays queued for a retry or retires with the reason.
    /// `finishes_seen` is the count the operation kept when it queued.
    pub fn dispatch(self: *Parked, host: *Host, resolved: capability.Ref, message: *Message, finishes_seen: u64) !Delivery {
        const home = switch (try routing.applicationTarget(host, resolved)) {
            // The queue hands on to a promise still pending before it
            // dispatches, so a local chain ends at an actor here.
            .local => |to| home: {
                if (!try self.deliverLocal(host, to.actor, message)) return .local_queue_full;
                break :home null;
            },
            .session => |far| home: {
                try self.deliverFar(host, far.home, far.ref, message, finishes_seen);
                break :home far.home.peer_handle;
            },
        };
        self.answer = .none;
        return .{ .delivered = home };
    }

    /// Returns false when the actor's queue is full. A direct send returns
    /// that to a caller who can send again. Nobody is here to, so this
    /// operation waits for the actor's turns to make room.
    fn deliverLocal(self: Parked, host: *Host, actor: capability.Ref, message: *const Message) !bool {
        const verb = message.verb;
        const values = message.values;
        // Measured once here for the room check and the queue's own charge.
        const charge = try local.inputCharge(host, verb, values);
        if (host.vat.localRoom(charge) == .full) return false;
        switch (self.answer) {
            .row => |vow_id| try local.placeRowOnActor(host, answerRow(host, vow_id), self.producer, actor, verb, values, charge),
            .forward => |forward| try forward.deliverLocal(actor, verb, values, charge),
            .none => try local.tellActor(host, self.producer, actor, verb, values, charge),
        }
        return true;
    }

    fn deliverFar(self: Parked, host: *Host, home: *host_mod.HostSession, target: capability.Ref, message: *Message, finishes_seen: u64) !void {
        const lease = if (self.producer.lease) |*lease| lease else return error.NoPendingWork;
        const admission: WorkAdmission = .{ .queued = .{ .lease = lease, .finishes_seen = finishes_seen } };
        var storage = message.storage.promote(host.allocator);
        defer message.storage = storage.state;
        const arena = storage.allocator();
        switch (self.answer) {
            .row => |vow_id| {
                const row = answerRow(host, vow_id);
                const sent = try delivery.sendObservedValuesAdmitted(host, home, target, message.verb, message.values, arena, .{
                    .forward = .{ .ctx = row, .func = rowAnswer },
                }, admission);
                row.pending_cancel = .{ .infallible = .{ .owner = sent, .func = cancelRowAnswer } };
            },
            .forward => |forward| try forward.deliverFar(home, target, message.verb, message.values, arena, admission),
            .none => {
                try admission.check(host);
                const routed = try routing.routeQueued(host, home, target, finishes_seen);
                try host.checkOutboundAdmission(routed.session);
                try delivery.tellRouted(host, routed, message.verb, message.values, arena);
            },
        }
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
        switch (self.answer) {
            .forward => |forward| forward.fail(reason),
            .row, .none => {},
        }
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
fn cancelRowAnswer(host: *Host, vow_id: u64, sent: u64) void {
    release.cancelObserved(host, sent, answerRow(host, vow_id));
}

/// The row lives while its operation waits: releasing it withdraws the
/// operation first.
fn answerRow(host: *Host, vow_id: u64) *settlement.VowRow {
    return host.vows.get(vow_id) orelse unreachable;
}
