//! Fixed storage work slots between an attachment and the application's backend.
const std = @import("std");
const foundation = @import("foundation");
const core = @import("loam_core");
const CarriedError = foundation.CarriedError;
const Attachment = @import("attachment.zig").Attachment;

/// Moves an attachment's storage work through slots the application owns.
/// The worker borrows its slot memory and owns no backend and no thread.
/// `next`, `complete`, and `release` run on the attachment's owner. `run`
/// reads only its slot and the backend, so it may run on another thread
/// between `next` and `complete` when the owner joins it before completing
/// (`bench/loam/worker_pool.zig` drives four slots that way). `drive` needs
/// one free slot. The C attachment reserves `cache_slots + 1`. Reads and
/// lookups hold engine read transactions, so the worker admits at most
/// `readers` of them at once and still offers the write. Recovery runs alone
/// so a disk engine can refresh failed connections under exclusive ownership.
/// These limits count only this worker's slots, so an attachment uses one
/// worker at a time.
pub const Worker = struct {
    pub const Request = union(enum) { read: core.Read, write: core.Batch, lookup: core.NameLookup, recover: core.Batch };
    pub const Result = union(enum) { read: core.ReadResult, write: core.Outcome, lookup: core.NameResult, recover: core.Resolution, failed: anyerror };

    /// `Result` as a slot holds it. `run` may execute in another archive's
    /// compilation, whose error numbering differs from the one `complete`
    /// runs in, so each failure is carried by name.
    pub const Carried = union(enum) {
        read: union(enum) { found: @FieldType(core.ReadResult, "found"), missing, failed: CarriedError },
        write: union(enum) { committed: core.Committed, unchanged: CarriedError, unknown },
        lookup: union(enum) { found: core.ObjectId, missing, failed: CarriedError },
        recover: core.Resolution,
        failed: CarriedError,

        /// Carry `result` as the writer's compilation numbers its failures.
        pub fn carry(result: Result) Carried {
            return switch (result) {
                .read => |read| .{ .read = switch (read) {
                    .found => |found| .{ .found = found },
                    .missing => .missing,
                    .failed => |err| .{ .failed = .of(err) },
                } },
                .write => |outcome| .{ .write = switch (outcome) {
                    .committed => |meta| .{ .committed = meta },
                    .unchanged => |err| .{ .unchanged = .of(err) },
                    .unknown => .unknown,
                } },
                .lookup => |lookup| .{ .lookup = switch (lookup) {
                    .found => |id| .{ .found = id },
                    .missing => .missing,
                    .failed => |err| .{ .failed = .of(err) },
                } },
                .recover => |resolution| .{ .recover = resolution },
                .failed => |err| .{ .failed = .of(err) },
            };
        }

        /// This result with each failure as the reader's compilation numbers it.
        pub fn land(self: Carried) Result {
            return switch (self) {
                .read => |read| .{ .read = switch (read) {
                    .found => |found| .{ .found = found },
                    .missing => .missing,
                    .failed => |carried| .{ .failed = landed(carried) },
                } },
                .write => |outcome| .{ .write = switch (outcome) {
                    .committed => |meta| .{ .committed = meta },
                    .unchanged => |carried| .{ .unchanged = landed(carried) },
                    .unknown => .unknown,
                } },
                .lookup => |lookup| .{ .lookup = switch (lookup) {
                    .found => |id| .{ .found = id },
                    .missing => .missing,
                    .failed => |carried| .{ .failed = landed(carried) },
                } },
                .recover => |resolution| .{ .recover = resolution },
                .failed => |carried| .{ .failed = landed(carried) },
            };
        }

        /// The ordinal when this compilation wrote the failure, else the
        /// storage contract's member of that name. Engines compile only
        /// against `core.backend.Failure`, so a name outside it breaks the
        /// invariant between archives built from one source, and it reports
        /// an engine that stopped admitting work.
        fn landed(carried: CarriedError) anyerror {
            if (carried.local()) |err| return err;
            return carried.within(core.backend.Failure) orelse error.StorageFailure;
        }
    };

    /// One submitted request and its result. A slot borrows the request's
    /// buffers from the Store until `Worker.release` frees it.
    pub const Slot = struct {
        /// Zero marks a free slot. Only the owner compares this identity.
        /// The executor never needs a pointer back to the attachment.
        origin: usize = 0,
        request: Request = undefined,
        /// Written only by `settle`. `Worker.run` and the C ABI read whether a
        /// result exists, and only `Carried.land` turns its failure back into
        /// an error.
        result: ?Carried = null,
        completed: bool = false,

        /// Executors that take requests directly own admission and retirement.
        /// Use `Worker.next` when the worker owns the slot pool.
        pub fn init(attachment: *const Attachment, request: Request) Slot {
            return .{ .origin = @intFromPtr(attachment), .request = request };
        }

        pub fn active(self: *const Slot) bool {
            return self.origin != 0;
        }

        /// Record the result of this slot's request. Every writer goes
        /// through here, so the slot never holds a Zig error value.
        pub fn settle(self: *Slot, result: Result) void {
            self.result = .carry(result);
        }

        comptime {
            foundation.refuseErrorValues(Slot);
        }
    };

    slots: []Slot,
    /// The most taken slots that hold a read transaction, the engine's
    /// `readerCapacity` or fewer.
    readers: usize,
    active: usize = 0,
    reading: usize = 0,
    recovering: bool = false,

    /// `readers` must be at least one, so reads and recovery can run.
    pub fn init(slots: []Slot, readers: usize) Worker {
        std.debug.assert(readers != 0);
        for (slots) |*slot| slot.* = .{};
        return .{ .slots = slots, .readers = readers };
    }

    /// Whether `next` takes recovery regardless of what the attachment reports.
    pub const Recovery = enum { when_uncertain, forced };

    /// Take the next request into a free slot, or return null when the
    /// attachment has none. Recovery is taken when forced or when the
    /// attachment's own write is uncertain, and only while no other slot is
    /// active. Until recovery resolves, every request is the recovery batch,
    /// so ordinary work waits. A full worker is `error.Busy`, and so is one
    /// holding `readers` reads when the attachment has no write to offer.
    pub fn next(self: *Worker, attachment: *Attachment, recover: Recovery) !?*Slot {
        try attachment.topLevel();
        const recovery = recover == .forced or attachment.awaitsRecovery();
        if (self.recovering or (recovery and self.active != 0)) return error.Busy;
        const slot = for (self.slots) |*slot| {
            if (!slot.active()) break slot;
        } else return error.Busy;
        const request: Request = if (recovery)
            .{ .recover = try attachment.recoveryBatch() }
        else if (self.reading == self.readers)
            .{ .write = try attachment.nextWrite() orelse return error.Busy }
        else if (try attachment.nextWork()) |work| switch (work) {
            .read => |value| .{ .read = value },
            .write => |value| .{ .write = value },
            .lookup => |value| .{ .lookup = value },
        } else return null;
        slot.* = .init(attachment, request);
        self.recovering = recovery;
        self.active += 1;
        if (request != .write) self.reading += 1;
        return slot;
    }

    /// Execute a taken slot against `backend`, a pointer to a type with the
    /// four operations `core.backend` derives: `read`, `commit`, `lookup`,
    /// and `recover`. A recovery failure becomes the slot's `.failed` result
    /// for `complete` to return.
    pub fn run(slot: *Slot, backend: anytype) !void {
        comptime core.backend.checkBackend(@TypeOf(backend));
        if (!slot.active() or slot.completed or slot.result != null) return error.StaleCompletion;
        slot.settle(switch (slot.request) {
            .read => |request| .{ .read = backend.read(request) },
            .write => |batch| .{ .write = backend.commit(batch) },
            .lookup => |request| .{ .lookup = backend.lookup(request) },
            .recover => |batch| if (backend.recover(batch)) |resolution| .{ .recover = resolution } else |err| .{ .failed = core.backend.failure(err) },
        });
    }

    /// Install a run slot's result through `completeRead`, `completeWrite`,
    /// `completeLookup`, or `resolve`. Tickets can coincide across stores.
    /// Only the submitting attachment can consume this slot, even when
    /// installing its result fails.
    pub fn complete(self: *Worker, slot: *Slot, attachment: *Attachment) !void {
        if (!self.holds(slot) or slot.origin != @intFromPtr(attachment) or slot.completed) return error.StaleCompletion;
        try attachment.topLevel();
        const result = (slot.result orelse return error.WorkerNotRetired).land();
        slot.completed = true;
        switch (result) {
            .read => |value| try attachment.completeRead(slot.request.read.ticket, value),
            .write => |value| try attachment.completeWrite(slot.request.write.ticket, value),
            .lookup => |value| try attachment.completeLookup(slot.request.lookup.ticket, value),
            .recover => |value| try attachment.resolve(slot.request.recover.ticket, value),
            .failed => |err| return err,
        }
    }

    /// Free a completed slot and its borrow of the request. A slot that has not
    /// completed is `error.Busy`.
    pub fn release(self: *Worker, slot: *Slot) !void {
        if (!self.holds(slot) or !slot.active()) return error.StaleCompletion;
        if (!slot.completed) return error.Busy;
        self.active -= 1;
        self.recovering = false;
        if (slot.request != .write) self.reading -= 1;
        slot.* = .{};
    }

    /// Run every request the attachment has on this thread until `next`
    /// returns null.
    pub fn drive(self: *Worker, attachment: *Attachment, backend: anytype) !void {
        while (try self.next(attachment, .when_uncertain)) |slot| {
            run(slot, backend) catch unreachable; // `next` just filled this slot.
            const installed = self.complete(slot, attachment);
            // `next` passed the top-level check on this stack, so `complete` consumed the slot.
            self.release(slot) catch unreachable;
            try installed;
        }
    }

    /// The position of `slot` in this worker's slot memory, or null when the
    /// slot belongs to another worker.
    pub fn indexOf(self: *const Worker, slot: *const Slot) ?usize {
        const first = @intFromPtr(self.slots.ptr);
        const at = @intFromPtr(slot);
        if (at < first or at >= first + self.slots.len * @sizeOf(Slot)) return null;
        return (at - first) / @sizeOf(Slot);
    }

    fn holds(self: *const Worker, slot: *const Slot) bool {
        return self.indexOf(slot) != null;
    }
};
