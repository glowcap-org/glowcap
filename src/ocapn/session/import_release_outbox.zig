//! Local holds on imports named by stored resolutions, canonical raw-route
//! copies, or the consumers of settling listeners. Each owner reserves its release batch
//! before taking the hold, so retirement only queues the release.
const std = @import("std");
const model = @import("model");
const session = @import("mod.zig");

pub const Outbox = struct {
    head: ?*Batch = null,
    tail: ?*Batch = null,
    active_batches: usize = 0,

    pub fn removeHead(self: *Outbox, owner: *session.Session) void {
        const batch = self.head orelse unreachable;
        self.head = batch.next;
        if (self.head == null) self.tail = null;
        batch.destroy(owner);
    }

    /// Live payloads and import identity memos queue their batches before this walk.
    pub fn deinit(self: *Outbox, owner: *session.Session) void {
        while (self.head != null) self.removeHead(owner);
        std.debug.assert(self.active_batches == 0);
        owner.allocator.destroy(self);
        owner.import_release_outbox = null;
    }
};

/// One owner's local holds: a stored resolution takes one per far import it
/// names. A canonical raw-route copy keeps one under its identity memo, and a
/// settling listener's consumers one on its promise (`prepareForListener`).
/// `ImportTable.hold` takes each hold. A stored resolution's and a raw-route
/// copy's batch settles at the drain into the retains released meanwhile. A
/// listener's batch settles when it is given back (`giveBackHold`), and the
/// drain only emits what it owes. The
/// batch for the mentions a forwarded reply introduced also parks the
/// session's retain on each behind that hold (`ImportTable.parkForResolution`):
/// no caller releases them, so they leave with the resolution. A payload's
/// value batch chains its introduced one, so one slot readies both.
pub const Batch = struct {
    outbox: *Outbox,
    next: ?*Batch = null,
    chained: ?*Batch = null,
    /// Whether `take` also parks the session's own retain on each position.
    parks: bool,
    /// A settling listener's hold, allocated as one `ListenerHold`. A claim
    /// owns one per promise row whose listener has a consumer, and a V1.0
    /// Node listener one for its promise's row, so at most `max_imports`. A
    /// hold given back with a release owed waits in the outbox for the
    /// drain, and each such hold carries a retain the partner
    /// granted by a mention and the application released meanwhile, so those
    /// are bounded by the mentions admitted between two drains. A session at
    /// its outbound waterline admits no input, and the step drains whenever it
    /// is not. None charges the retained-answer budget or `Outbox.active_batches`.
    listener: bool = false,
    /// One position per mention, then after `settle` the wire release:
    /// `live` entries with a nonzero delta each.
    positions: []u64,
    deltas: []u64,
    live: usize,
    settled: bool = false,
    charge: usize,

    /// Final owner retirement queues an effect without allocating or calling
    /// an engine. The heap outbox remains stable if its Session value moves.
    pub fn ready(self: *Batch) void {
        if (self.chained) |chained| chained.ready();
        if (self.outbox.tail) |tail| tail.next = self else self.outbox.head = self;
        self.outbox.tail = self;
    }

    /// The hold for a value about to be stored, or null for one naming no far
    /// import. Named cost: one cold outbox and one batch plus two exact wire
    /// arrays per stored resolution naming a far import. A canonical Host
    /// copy of a raw route uses one one-import batch under its home memo.
    /// Live and ready batches share twice max_inbound_answers and the retained-answer
    /// byte budget. Final payload release only links the batch, so a drain
    /// refused for encoding or backpressure retries without losing it.
    pub fn prepareForValue(owner: *session.Session, value: model.Argument) !?*Batch {
        var mentions: usize = 0;
        _ = model.anyReference(&.{value}, &mentions, countFarMention);
        const batch = (try allocate(owner, false, mentions)) orelse return null;
        var fill: Fill = .{ .owner = owner, .positions = batch.positions };
        if (model.anyReference(&.{value}, &fill, fillFarMention)) {
            batch.destroy(owner);
            return error.InvalidReference;
        }
        std.debug.assert(fill.next == mentions);
        return batch;
    }

    /// The hold and parked retains for the mentions one forwarded reply
    /// introduced, or null for one introducing none. `mentions` repeats a
    /// position once per retain.
    pub fn prepareForIntroduced(owner: *session.Session, mentions: []const model.ImportPosition) !?*Batch {
        const batch = (try allocate(owner, true, mentions.len)) orelse return null;
        for (mentions, batch.positions, batch.deltas) |mention, *position, *delta| {
            position.* = mention.int();
            delta.* = 1;
        }
        return batch;
    }

    /// The hold a settling listener's consumers keep on its promise's row.
    /// Named cost: one allocation holding the batch and its one-entry
    /// release, plus the session's cold outbox on first use. The first
    /// consumer's attach takes it where a listen can still fail. The last
    /// consumer leaves, or the callback is consumed, inside verbs that cannot
    /// fail, and the release held back meanwhile must still reach the wire.
    /// The session has no other carrier for a retain it releases with no
    /// prepared message, so without this one that release would be lost. It
    /// lives until the drain emits its release, or is freed at once when
    /// nothing was held back. A claim owns at most one per promise row, a
    /// V1.0 Node listener one for the row its proxy keys on
    /// (`installNodeSettlingResolver`), and `Batch.listener` states the bound
    /// on those given back.
    pub fn prepareForListener(owner: *session.Session, position: model.ImportPosition) !*Batch {
        const outbox = try outboxOf(owner);
        const hold = try owner.allocator.create(ListenerHold);
        hold.* = .{ .batch = .{
            .outbox = outbox,
            .parks = false,
            .listener = true,
            .positions = &hold.position,
            .deltas = &hold.delta,
            .live = 1,
            .charge = 0,
        }, .position = .{position.int()} };
        return &hold.batch;
    }

    const ListenerHold = struct { batch: Batch, position: [1]u64, delta: [1]u64 = .{0} };

    fn outboxOf(owner: *session.Session) !*Outbox {
        if (owner.import_release_outbox) |outbox| return outbox;
        const outbox = try owner.allocator.create(Outbox);
        outbox.* = .{};
        owner.import_release_outbox = outbox;
        return outbox;
    }

    fn allocate(owner: *session.Session, parks: bool, mentions: usize) !?*Batch {
        if (mentions == 0) return null;
        const arrays = std.math.mul(usize, mentions, 2 * @sizeOf(u64)) catch return error.RetainedAnswerCapExceeded;
        const charge = std.math.add(usize, @sizeOf(Batch), arrays) catch return error.RetainedAnswerCapExceeded;
        const total = std.math.add(usize, owner.retained_sent_answer_bytes, charge) catch return error.RetainedAnswerCapExceeded;
        if (total > owner.limits.max_retained_sent_answer_bytes) return error.RetainedAnswerCapExceeded;
        const outbox = try outboxOf(owner);
        // Shared bound for stored payloads (up to two each) and canonical raw
        // route pins. Pins spend this existing cap rather than grow a new one.
        if (outbox.active_batches >= 2 *| owner.limits.max_inbound_answers) return error.QueueCapExceeded;
        const batch = try owner.allocator.create(Batch);
        errdefer owner.allocator.destroy(batch);
        const positions = try owner.allocator.alloc(u64, mentions);
        errdefer owner.allocator.free(positions);
        const deltas = try owner.allocator.alloc(u64, mentions);
        batch.* = .{ .outbox = outbox, .parks = parks, .positions = positions, .deltas = deltas, .live = mentions, .charge = charge };
        outbox.active_batches += 1;
        owner.retained_sent_answer_bytes = total;
        return batch;
    }

    fn countFarMention(mentions: *usize, reference: model.Reference) bool {
        if (isHeldFarMention(reference)) mentions.* += 1;
        return false;
    }

    const Fill = struct { owner: *session.Session, positions: []u64, next: usize = 0 };

    /// Records each far mention, stopping at one this session does not hold.
    fn fillFarMention(fill: *Fill, reference: model.Reference) bool {
        if (!isHeldFarMention(reference)) return false;
        if (!fill.owner.holdsImport(reference.far.import_position)) return true;
        fill.positions[fill.next] = reference.far.import_position.int();
        fill.next += 1;
        return false;
    }

    /// The partner bootstrap is permanently addressable and carries no row.
    fn isHeldFarMention(reference: model.Reference) bool {
        return reference == .far and reference.far.import_position.int() != session.bootstrap_position;
    }

    /// Take what the batch keeps: the commit, after every fallible step.
    pub fn take(batch: *Batch, owner: *session.Session) void {
        for (batch.positions) |position| {
            owner.imports.hold(.from(position));
            if (batch.parks) owner.imports.parkForResolution(.from(position));
        }
    }

    /// Give the holds back and keep what they owed: the retains released or
    /// parked while the resolution held each row, zero where another hold
    /// remains. Infallible and idempotent, so a drain refused after it
    /// retries the wire part alone.
    pub fn settle(batch: *Batch, owner: *session.Session) void {
        if (batch.settled) return;
        batch.settled = true;
        var live: usize = 0;
        for (batch.positions) |position| {
            const owed = owner.imports.releaseHold(.from(position));
            if (owed == 0) continue;
            batch.positions[live] = position;
            batch.deltas[live] = owed;
            live += 1;
        }
        batch.live = live;
    }

    /// The settled release, empty when every row stays held or nothing was
    /// held back. The import table holds back any entry naming a row another
    /// hold keeps by then (`ImportTable.releaseSessionHeld`).
    pub fn release(batch: *const Batch) model.GcExport {
        std.debug.assert(batch.settled);
        return .{ .positions = batch.positions[0..batch.live], .deltas = batch.deltas[0..batch.live] };
    }

    /// Free an uncommitted preparation, an emitted effect, or teardown work.
    pub fn destroy(batch: *Batch, owner: *session.Session) void {
        if (batch.listener) return batch.destroyListener(owner.allocator);
        std.debug.assert(owner.retained_sent_answer_bytes >= batch.charge);
        owner.retained_sent_answer_bytes -= batch.charge;
        std.debug.assert(batch.outbox.active_batches != 0);
        batch.outbox.active_batches -= 1;
        owner.allocator.free(batch.positions);
        owner.allocator.free(batch.deltas);
        owner.allocator.destroy(batch);
    }

    /// A settling listener's consumer is done with its hold. A release made
    /// meanwhile stayed off the wire, and the outbox now carries it, which
    /// retires the row once it records. A hold that kept nothing back is
    /// freed here.
    pub fn giveBackListener(batch: *Batch, owner: *session.Session) void {
        std.debug.assert(batch.listener);
        batch.settle(owner);
        if (batch.live == 0) batch.destroy(owner) else batch.ready();
    }

    /// Free a settling listener's hold, which charged nothing.
    pub fn destroyListener(batch: *Batch, allocator: std.mem.Allocator) void {
        std.debug.assert(batch.listener);
        // `prepareForListener` allocated the batch inside its `ListenerHold`.
        const hold: *ListenerHold = @alignCast(@fieldParentPtr("batch", batch));
        allocator.destroy(hold);
    }

    /// The shared exact wire arrays for an admitted import mention record. The
    /// caller owns the resulting message and reserves its outbound seat separately.
    pub fn messageForMentions(allocator: std.mem.Allocator, mentions: []const model.ImportPosition) !?model.Message {
        if (mentions.len == 0) return null;
        const positions = try allocator.alloc(u64, mentions.len);
        errdefer allocator.free(positions);
        const deltas = try allocator.alloc(u64, mentions.len);
        for (mentions, positions, deltas) |mention, *position, *delta| {
            position.* = mention.int();
            delta.* = 1;
        }
        return .{ .gc_export = .{ .positions = positions, .deltas = deltas } };
    }
};
