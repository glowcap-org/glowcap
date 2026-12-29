//! Constant-time ownership accounting for one Peer's retained outbound work.
//!
//! Pending semantic carriers, Node-held Passable transactions, and encoded
//! frames share one Peer waterline of in-flight outbound work. The transfer
//! helpers move a charge between those owners without an uncharged or
//! double-charged interval.
//!
//! Session-retained sent-answer resolutions sit outside it. A
//! stored resolution is durable table state that lives with its answer row,
//! forever, on a session whose partner sends no `op:gc-answers`. Counting it
//! here would saturate the waterline of every long V1.0 session after a few
//! dozen answered calls. The store answers to the
//! session's answer-row and retained-byte caps (`InboundAnswerCapExceeded` and
//! `RetainedAnswerCapExceeded`). `transferPendingToAnswerStore` is where a
//! settlement's stored share leaves flow accounting and enters that separately
//! bounded durable owner.
//!
//! The waterline gates admission only. A transfer, completing work a
//! reservation already admitted, always proceeds, because retained state can
//! shrink only through completion: a sent answer's stored resolution releases
//! when its carrier encodes, so a waterline that refused transfers while the
//! store was saturated would deadlock, with sixteen concurrently
//! staged answers holding the budget closed against the encodes that would
//! have drained them. Memory stays bounded without gating completion: every
//! staged byte was admitted under the waterline, a completion converts those
//! bytes to encoded frames at no more than one message's encoding expansion,
//! and new producers stay refused until the transport drains.
//!
//! The answer to a call this Peer served is a completion too (`Admission`).
//! Its bound is kept before the call runs: input stops at the waterline, and
//! the serving layer takes no queued call while outbound is at it, so the
//! answers made past the line are those of calls already running. A
//! settlement whose sender parks and retries it stays a producer.

const std = @import("std");
const model = @import("model");
const semantic = @import("../../outbound.zig");
const engine = @import("../../mod.zig");
const Peer = engine.Peer;

/// One pending queue seat and the charge reserved with it. Published or
/// canceled on the same unwind path.
pub const PendingReservation = struct { charge: usize };

/// Which side of the waterline a carrier arrives on.
pub const Admission = enum {
    /// New work, refused at the waterline and when it alone exceeds the
    /// budget, before it costs anything.
    producer,
    /// The end of work this Peer already accepted, whose sender keeps no
    /// retry: the answer to a call it served, and the handshake a session
    /// cannot open without. Pressure never refuses it, because the work
    /// behind it already ran and nothing can run it again. Its bytes answer
    /// to the owner that admitted the work: an answer's resolution to the
    /// session's answer rows and retained-byte cap, where
    /// `transferPendingToAnswerStore` moves it.
    completion,
};

/// The class `message` is admitted under when its sender asked for `asked`.
/// Two kinds are completions whoever sends them. A hello is the handshake a
/// session cannot open without. A release (`op:gc-export`, `op:gc-answer`)
/// frees what the partner holds for this side, so refusing it would keep
/// that state alive for as long as the queue stays full. It returns retains
/// the partner sent, so the partner's own sends bound how many there are.
pub fn admissionOf(message: std.meta.Tag(model.Message), asked: Admission) Admission {
    return switch (message) {
        .start_session, .gc_export, .gc_answer => .completion,
        else => asked,
    };
}

/// A complete carrier's charge admitted while Node projects its foreign
/// Passable tree, before it has a queue seat.
pub const InlinePassableStagingReservation = struct { charge: usize };

/// Exact admission charge while one answer settlement is split across a fixed
/// pending carrier and an owned Session resolution. The carrier type is passed
/// explicitly so this budget owner, rather than an enqueue caller, remains the
/// authority for the representation's fixed charge.
pub const AnswerSettlementCharge = struct {
    total: usize,
    resolution: usize,
    carrier: usize,
};

pub fn answerSettlementCharge(
    comptime Carrier: type,
    resolution_charge: usize,
) !AnswerSettlementCharge {
    const carrier_charge = @sizeOf(Carrier);
    return .{
        .total = std.math.add(usize, carrier_charge, resolution_charge) catch
            return error.MalformedView,
        .resolution = resolution_charge,
        .carrier = carrier_charge,
    };
}

/// Measure one staged carrier once at admission. Store-backed carriers are
/// POD. Owned messages account for their retained model bytes.
pub fn pendingCharge(item: semantic.Outbound) !usize {
    return switch (item) {
        .answer_release => @sizeOf(@TypeOf(item)),
        .message => |message| model.measureMessageOwnedBytes(message),
        .encoded => |sent| sent.charge(),
        .settled_answer => |settled| settled.reservation_charge,
        .listener_fire => @sizeOf(@TypeOf(item)),
        // The staged carrier's bytes stay charged to its Node staging
        // reservation until the batch fills this row.
        .staged => 0,
    };
}

/// Reserve shared outbound budget and one queue seat before protocol state
/// commits. The result must be published or canceled on the same unwind path.
pub fn reservePending(self: *Peer, item: semantic.Outbound) !PendingReservation {
    const admission: Admission = switch (item) {
        .message => |message| admissionOf(message, .producer),
        // The carrier an `op:gc-answer` leaves as, a release like the
        // message is (`admissionOf`).
        .answer_release => .completion,
        else => .producer,
    };
    return reservePendingCharged(self, try pendingCharge(item), admission);
}

/// Reserve a pending seat for a carrier whose charge the caller already
/// measured: the inventoried send path, whose inventory carries the tree's
/// bytes.
pub fn reservePendingCharged(self: *Peer, charge: usize, admission: Admission) !PendingReservation {
    if (admission == .producer) try admitProducer(self, charge);
    return reserveSeat(self, charge);
}

/// Admission has succeeded. Claim storage and bytes together, including
/// when another producer has used the space a batch preflight observed.
pub fn reserveSeat(self: *Peer, charge: usize) !PendingReservation {
    const total = std.math.add(usize, self.pending_send_bytes, charge) catch
        return error.OutboundBackpressure;
    try self.pending_send.reserve(self.allocator);
    self.pending_send_bytes = total;
    return .{ .charge = charge };
}

/// Refuse a producer of `charge` bytes before it costs anything: for good
/// when the whole budget cannot hold it, and until a drain when it arrives
/// at the waterline.
pub fn admitProducer(self: *const Peer, charge: usize) !void {
    if (charge > self.outbound_budget) return error.OutboundTooLarge;
    try checkWaterline(self);
}

/// Admit a complete carrier while Node projects its foreign Passable tree.
pub fn reserveInline(self: *Peer, charge: usize, admission: Admission) !InlinePassableStagingReservation {
    if (admission == .producer) try admitProducer(self, charge);
    self.pending_send_bytes = std.math.add(usize, self.pending_send_bytes, charge) catch
        return error.OutboundBackpressure;
    return .{ .charge = charge };
}

pub fn cancelInline(self: *Peer, reservation: InlinePassableStagingReservation) void {
    releaseCharge(self, reservation.charge);
}

/// Lower the pending charge by `charge`. Every decrement of
/// `pending_send_bytes` runs here: a carrier leaving the queue for the wire, a
/// reservation canceled, a row retracted or withdrawn, and a charge moved to
/// the answer store. A latched Peer that falls under its budget here reports
/// relief (`latchRelief`).
pub fn releaseCharge(self: *Peer, charge: usize) void {
    std.debug.assert(self.pending_send_bytes >= charge);
    self.pending_send_bytes -= charge;
    if (self.relief_latched) relieveUnderBudget(self, .flush);
}

/// An encoded frame left the queue for the transport (`Peer.takeOutbound`).
/// A latched Peer that falls under its budget here clears the latch and
/// gives the seat back, and queues nothing, because this drain is the write
/// a relief's `.flush` would ask for, and its writer places the session's
/// input after it.
pub fn releaseDrained(self: *Peer) void {
    if (self.relief_latched) relieveUnderBudget(self, .drained);
}

/// Latch the relief edge when the Host refuses input for outbound pressure.
/// Only a saturated Peer latches (`saturated`): under its budget there is no
/// relief to wait for, and the refusal latches and reserves nothing. The Node
/// reserves the action seat the edge will take, so the refusal fails with
/// `OutOfMemory` before it commits anything. A latch already set reserves
/// nothing. A Peer with no Node has no one to tell and latches nothing. The
/// latch clears when a lowered charge takes the Peer under its budget, which
/// queues the Node's `.flush` for this session, when a drain does, which
/// gives the seat back, and when the Node forgets the Peer, which also gives
/// the seat back.
pub fn latchRelief(self: *Peer) error{OutOfMemory}!void {
    if (self.relief_latched or !saturated(self)) return;
    const services = self.node_services.get() orelse return;
    try services.reserveRelief();
    self.relief_latched = true;
}

const Relief = enum { flush, drained };

fn relieveUnderBudget(self: *Peer, relief: Relief) void {
    if (saturated(self)) return;
    self.relief_latched = false;
    // `detachNodeServices` clears the latch before it drops the services.
    const services = self.node_services.get() orelse unreachable;
    switch (relief) {
        .flush => services.outboundRelieved(),
        .drained => services.releaseRelief(),
    }
}

/// Transfer an already-charged Node staging carrier into pending storage.
pub fn transferInline(
    self: *Peer,
    staged: InlinePassableStagingReservation,
    item: semantic.Outbound,
    admission: Admission,
) !PendingReservation {
    const charge = try pendingCharge(item);
    if (admission == .producer and charge > self.outbound_budget)
        return error.OutboundTooLarge;
    // The staged producer finishes across the waterline (see the module doc):
    // this commit converts an admitted inline reservation into its pending
    // carrier, and refusing it here is how a saturated queue deadlocked
    // against its own drain. Only a producer's single-item ceiling remains.
    try self.pending_send.reserve(self.allocator);
    errdefer self.pending_send.cancelReservation();
    if (charge > staged.charge) {
        self.pending_send_bytes = std.math.add(
            usize,
            self.pending_send_bytes,
            charge - staged.charge,
        ) catch return error.OutboundBackpressure;
    } else {
        releaseCharge(self, staged.charge - charge);
    }
    return .{ .charge = charge };
}

/// Move the owned-resolution portion into Session storage without changing
/// the aggregate waterline or measuring the payload again.
pub fn transferPendingToAnswerStore(self: *Peer, reservation: *PendingReservation, store_charge: usize) void {
    std.debug.assert(reservation.charge >= store_charge);
    reservation.charge -= store_charge;
    releaseCharge(self, store_charge);
}

/// Refuse a new producer once all retained outbound work reaches the waterline.
pub fn checkWaterline(self: *const Peer) !void {
    const current = std.math.add(usize, self.pending_send_bytes, self.outbound.weight()) catch
        return error.OutboundBackpressure;
    if (current >= self.outbound_budget) return error.OutboundBackpressure;
}

/// Whether retained outbound work has reached this peer's waterline. This is
/// the signal an adapter parks new inbound on: every applied frame can only
/// add replies behind the saturation, and the byte-fed Host's feed admission
/// already refuses at the same line. Draining encoded frames is what clears
/// it. The relief latch reads it both ways (`latchRelief`).
pub fn saturated(self: *const Peer) bool {
    return queuedBytes(self) >= self.outbound_budget;
}

/// Reserve the queue seat of a release its caller may ask for much later,
/// with no charge. The seat leaves only when the answer it names arrives, so
/// a charge held meanwhile would count every call in flight against the
/// waterline and refuse the input that answers them. `chargeDeferred` charges
/// the carrier when it is queued.
pub fn reserveSeatUncharged(self: *Peer) !PendingReservation {
    try self.pending_send.reserve(self.allocator);
    return .{ .charge = 0 };
}

/// Charge a carrier whose seat `reserveSeatUncharged` held, as it is queued.
/// A release is the end of accepted work and is never refused (`Admission`).
pub fn chargeDeferred(self: *Peer, item: semantic.Outbound) PendingReservation {
    // `pendingCharge` fails only when measuring an owned message overflows.
    const charge = pendingCharge(item) catch unreachable;
    self.pending_send_bytes +|= charge;
    return .{ .charge = charge };
}

/// Constant-time aggregate of pending carriers and encoded frames. Durable
/// sent resolutions answer to the session's table bounds, not this flow
/// waterline. Host and adapters use this without re-walking payloads.
pub fn queuedBytes(self: *const Peer) usize {
    return std.math.add(usize, self.pending_send_bytes, self.outbound.weight()) catch
        std.math.maxInt(usize);
}
