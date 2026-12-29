//! Explicit storage submission, activation coalescing, and commit installation.
const std = @import("std");
const core = @import("loam_core");
const driver = @import("driver_core");
const h = @import("attachment.zig");
const publication = @import("publication.zig");
const drive = @import("drive.zig");

pub fn prefetch(owner: *h.Attachment, ref: driver.Capability) !void {
    try owner.topLevel();
    const entry = try owner.entryFor(ref);
    const acquired = owner.store.acquire(entry.id) catch |err| switch (err) {
        error.PendingRead => return,
        else => return err,
    };
    switch (acquired) {
        .ready => |lease| try owner.store.release(lease),
        .read => |read| retainRead(owner, read, .store),
    }
}

/// Start the read for a record a preparation will need after the one it
/// waits on, so a backend that pays per transaction can serve several in
/// one turn. False once the Store keeps its remaining room for demand, or
/// when it cannot start one. Read-ahead never fails its caller, because the
/// demand step that follows has already taken its result.
pub fn readAhead(owner: *h.Attachment, id: core.ObjectId) bool {
    // tolerant: a refused read-ahead only ends the window, and the demand read
    // of that record reports the exact failure.
    const acquired = owner.store.acquireAhead(id) catch return false;
    switch (acquired) {
        .read => |read| retainRead(owner, read, .ahead),
        .held => {},
        .full => return false,
    }
    return true;
}

pub fn retainRead(owner: *h.Attachment, read: core.Read, reader: h.Reader) void {
    for (owner.reads) |*slot| if (slot.* == null) {
        slot.* = .{ .request = read, .reader = reader };
        owner.stats.loads += 1;
        return;
    };
    unreachable; // One slot per cache slot, which owns every pending read.
}

/// Submit the staged write, if one waits. A worker whose reads are full
/// takes only this.
pub fn nextWrite(owner: *h.Attachment) !?core.Batch {
    try owner.topLevel();
    const write = if (owner.writing) |*write| write else return null;
    if (write.submitted or write.uncertain) return null;
    write.submitted = true;
    return write.batch;
}

pub fn nextWork(owner: *h.Attachment) !?h.Work {
    if (try nextWrite(owner)) |batch| return .{ .write = batch };
    for (owner.reads) |*slot| if (slot.*) |*read| {
        if (!read.submitted) {
            read.submitted = true;
            return .{ .read = read.request };
        }
    };
    if (owner.discovery) |discovery| if (try discovery.nextWork()) |lookup| return .{ .lookup = lookup };
    return null;
}

pub fn completeLookup(owner: *h.Attachment, ticket: core.Ticket, result: core.NameResult) !void {
    try owner.topLevel();
    const discovery = owner.discovery orelse return error.StaleCompletion;
    return discovery.complete(ticket, result);
}

pub fn completeRead(owner: *h.Attachment, ticket: core.Ticket, result: core.ReadResult) !void {
    try owner.topLevel();
    const slot = for (owner.reads) |*slot| {
        if (slot.* != null and slot.*.?.submitted and std.meta.eql(slot.*.?.request.ticket, ticket)) break slot;
    } else return error.StaleCompletion;
    const id = slot.*.?.request.id;
    const reader = slot.*.?.reader;
    slot.* = null;
    // The preparation may own the Store completion. Dispatch exactly once,
    // then notify every consumer of this shared read before handling refusal.
    const prepared: ?usize = if (reader == .operation) reader.operation else null;
    const completion = if (prepared) |index| blk: {
        const op = &owner.operations[index];
        op.pending_read = false;
        break :blk op.call.?.preparation.?.completeRead(ticket, result);
    } else owner.store.completeRead(ticket, result);
    const failure: ?anyerror = if (completion) |_| null else |err| err;
    const discovery_reading = if (owner.discovery) |discovery| discovery.readFinished(id, failure) else false;
    const live_took = if (owner.options.live_scope) |scope| scope.readFinished(ticket, failure) else false;
    if (failure) |err| {
        if (prepared) |index| {
            const op = &owner.operations[index];
            if (err == error.StaleCompletion) {
                drive.reprepare(owner, op);
                return;
            }
            // The operation owns its read's failure and settles with it.
            op.failure = err;
            op.phase = .failed;
            return;
        }
        // tolerant: a failed read-ahead leaves nothing resident, and the
        // demand read that needs the record reports its exact failure.
        if (err == error.StaleCompletion or reader == .ahead) return;
        var taken = false;
        for (owner.operations) |*operation| {
            if ((operation.phase == .waiting or operation.phase == .disclosing) and operation.entry.id.eql(id)) {
                operation.failure = err;
                operation.phase = .failed;
                taken = true;
            }
        }
        // Each operation, discovery group, or live scope that took the
        // failure settles with it, so the completer hears of it only when
        // none did.
        if (!taken and !discovery_reading and !live_took) return err;
    }
}

pub fn completeWrite(owner: *h.Attachment, ticket: core.Ticket, outcome: core.Outcome) !void {
    try owner.topLevel();
    const writing = owner.writing orelse return error.StaleCompletion;
    if (!writing.submitted or writing.uncertain or !std.meta.eql(ticket, writing.batch.ticket)) return error.StaleCompletion;
    switch (outcome) {
        .committed, .unknown => try publication.fenceRetirements(owner, writing.batch),
        .unchanged => publication.releaseRetirements(owner, .release_fenced),
    }
    owner.store.completeWrite(ticket, outcome) catch |err| {
        // An install that cannot confirm locally leaves the batch uncertain;
        // fenced retirement custody survives for recovery.
        if (owner.store.phase == .uncertain) {
            owner.writing.?.uncertain = true;
            publication.releaseRetirements(owner, .keep_fenced);
        }
        return err;
    };
    switch (outcome) {
        // The fence applied; recovery now owns the transition.
        .unknown => {
            publication.releaseRetirements(owner, .keep_fenced);
            owner.writing.?.uncertain = true;
        },
        .committed => {
            publication.releaseRetirements(owner, .release_fenced);
            try finish(owner, null);
        },
        .unchanged => |err| try finish(owner, err),
    }
}

/// True while this attachment's own write is uncertain and waits for
/// `recoveryBatch` and `resolve`. A sibling's uncertain write is not this one.
pub fn awaitsRecovery(owner: *const h.Attachment) bool {
    return if (owner.writing) |writing| writing.uncertain else false;
}

pub fn recoveryBatch(owner: *h.Attachment) !core.Batch {
    try owner.topLevel();
    if (!awaitsRecovery(owner)) return error.WrongPhase;
    return owner.store.recoveryBatch();
}

pub fn resolve(owner: *h.Attachment, ticket: core.Ticket, resolution: core.Resolution) !void {
    try owner.topLevel();
    if (!awaitsRecovery(owner)) return error.WrongPhase;
    try owner.store.resolve(ticket, resolution);
    if (resolution == .committed) {
        publication.releaseRetirements(owner, .release_fenced);
        try finish(owner, null);
    } else {
        publication.restoreRetirements(owner);
        try finish(owner, error.WriteNotCommitted);
    }
}

fn finish(owner: *h.Attachment, failure: ?anyerror) !void {
    if (owner.writing.?.batch.collection != null) {
        owner.writing = null;
        const policy = &owner.collection.?;
        if (failure) |err| {
            // A cycle that never began swept nothing.
            if (owner.store.metadata.collection.phase == .idle) policy.swept = null;
            const refused = err == error.StorageCapacity;
            // A smaller step is tried at once. The smallest waits for a commit.
            if (policy.turn != .stopped) policy.turn = if (!refused) .blocked else if (policy.step > 1) .after_write else .no_room;
            if (refused) policy.step = @max(1, policy.step / 2);
            policy.failedAt(owner.store);
            try owner.store.pauseCollection();
            return err;
        }
        policy.seen_bytes = owner.store.metadata.record_bytes;
        if (owner.store.metadata.collection.phase == .idle) {
            policy.baseline = owner.store.metadata.record_bytes;
            policy.refusals = owner.store.refused_for_room;
            policy.step = policy.work;
        }
        return;
    }
    if (owner.collection) |*policy| if (policy.turn != .stopped) {
        // A cycle refused for room waits for a commit. A refused write gave
        // it no room.
        if (policy.turn != .no_room or policy.failed_at != owner.store.metadata.revision) policy.turn = .after_write;
    };
    if (owner.options.live_scope) |scope| scope.writeFinished(owner.writing.?.batch.ticket, failure);
    if (owner.writing.?.operation) |index| {
        const operation = &owner.operations[index];
        if (operation.call) |*call| if (call.references) |references| references.finish(owner.writing.?.batch.ticket, failure == null);
        if (failure) |err| {
            operation.failure = err;
            operation.phase = .failed;
        } else operation.phase = .settling;
    }
    owner.writing = null;
}

/// Submit a transaction the embedding staged directly (outside any call)
/// through the owned write lane, so its terminal outcome runs the same
/// publication-retirement fence as call-driven writes. The caller staged via
/// `store.begin()` and staging helpers. This prepares and claims the lane.
pub fn submit(owner: *h.Attachment) !core.Ticket {
    try owner.topLevel();
    if (owner.writing != null) return error.Busy;
    if (owner.options.live_scope) |scope| try scope.validateStaged();
    const ticket = try owner.store.prepare();
    owner.writing = .{ .batch = try owner.store.beginWrite(ticket), .operation = null };
    return ticket;
}

/// One bounded step between foreground writes, then spend idle turns
/// finishing the cycle. A refused batch cannot cause an idle retry loop.
///
/// A cycle is due when the records have grown by `growth`, and also when a
/// write to the store was refused for room, by this attachment or another:
/// a full store cannot grow, and a cycle is how its unreachable records give
/// their room back. Refusals start at most one cycle, and none while nothing
/// since the last cycle began could have left a record unreachable
/// (`Store.could_orphan`).
pub const Collection = struct {
    growth: u64,
    work: usize,
    /// The work limit of the next batch. A step refused for room halves it,
    /// so a store with less room than one whole step takes still collects.
    step: usize,
    baseline: u64,
    turn: enum { idle, after_write, blocked, no_room, stopped } = .idle,
    /// `Store.refused_for_room` when the last cycle finished.
    refusals: u64,
    /// `Store.could_orphan` when the last cycle began its trace.
    swept: ?u64 = null,
    /// The store's revision when a step last failed. A failed step is tried
    /// again once any attachment's commit has moved it.
    failed_at: u64 = 0,
    /// `Store.refused_for_room` when a step last failed. A step that failed
    /// for a cause other than room is also tried again once any attachment's
    /// write is refused for room.
    failed_refusals: u64 = 0,

    /// The record bytes after this schedule's last step, finished or
    /// failed. Fewer now means another write freed room, so a step that was
    /// halved is tried whole again.
    seen_bytes: u64 = 0,

    fn failedAt(self: *Collection, store: *const core.Store) void {
        self.failed_at = store.metadata.revision;
        self.failed_refusals = store.refused_for_room;
        self.seen_bytes = store.metadata.record_bytes;
    }

    pub fn due(self: Collection, store: *const core.Store) bool {
        const waits = self.failed_at == store.metadata.revision;
        if (self.turn == .no_room and waits) return false;
        if (self.turn == .blocked and waits and self.failed_refusals == store.refused_for_room) return false;
        return self.turn != .stopped and (store.metadata.collection.phase != .idle or
            (store.refused_for_room != self.refusals and self.swept != store.could_orphan) or
            store.metadata.record_bytes -| self.baseline >= self.growth);
    }
};

pub fn collectAfter(owner: *h.Attachment, baseline_bytes: u64, growth_bytes: u64, work_limit: usize) !void {
    try owner.topLevel();
    if (baseline_bytes > owner.store.metadata.record_bytes or growth_bytes == 0 or work_limit == 0) return error.InvalidLimits;
    if (owner.collection != null or owner.store.collection_scheduled) return error.Busy;
    owner.store.collection_scheduled = true;
    owner.collection = .{ .growth = growth_bytes, .work = work_limit, .step = work_limit, .baseline = baseline_bytes, .refusals = owner.store.refused_for_room };
}

/// Send no further collection batch. One already with the worker finishes,
/// and the cycle it leaves restarts from the current holders under the next
/// collector. A close calls this so it never runs a cycle to its end.
pub fn collectStop(owner: *h.Attachment) !void {
    try owner.topLevel();
    const policy = if (owner.collection) |*value| value else return;
    policy.turn = .stopped;
    retireStopped(owner);
}

/// A stopped policy leaves once the Store is idle. No scheduler remains to
/// drain the holder journal, so readers stop being charged to it.
fn retireStopped(owner: *h.Attachment) void {
    if (owner.store.phase != .idle) return;
    // Idle is the only refusal a pause has.
    owner.store.pauseCollection() catch unreachable;
    owner.store.collection_scheduled = false;
    owner.collection = null;
}

pub fn collectDue(owner: *h.Attachment) !bool {
    const policy = if (owner.collection) |*value| value else return false;
    const store = owner.store;
    if (policy.turn == .stopped) {
        retireStopped(owner);
        return false;
    }
    if (store.phase != .idle or !policy.due(store)) return false;
    // A half spent holder journal outranks the wait for a quiet turn: only a
    // batch retires it, and a full one refuses every reader.
    if (policy.turn != .after_write and !store.collectionPressed()) {
        if (owner.hasStorageWork()) return false;
        // Neither a forwarded call nor a parked observation promises a
        // future storage wake. The observation already released its working
        // set to admit concurrent reads. Its portrait stays pinned.
        if (owner.pending_bytes != 0) for (owner.operations) |*op| {
            if (op.phase == .free or (op.phase == .forwarded and op.forwarded.poll() == .pending)) continue;
            if (op.snapshot_revision == store.metadata.revision and op.concurrentRead() != null) continue;
            return false;
        };
    }
    policy.turn = .idle;
    if (store.metadata.record_bytes < policy.seen_bytes) policy.step = policy.work;
    const swept = policy.swept;
    // A trace starts after this batch when no cycle is running, or when
    // the batch erases the marks of one that starts over. A cycle that goes
    // on has its trace already.
    const phase = store.metadata.collection.phase;
    if (phase == .idle or phase == .clearing or store.restart_collection) policy.swept = store.could_orphan;
    const ticket = store.prepareCollection(policy.step) catch |err| {
        policy.swept = swept;
        policy.turn = .blocked;
        policy.failedAt(store);
        return err;
    };
    owner.writing = .{ .batch = try store.beginWrite(ticket), .operation = null };
    return true;
}
