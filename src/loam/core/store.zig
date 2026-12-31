//! The portable Store: bounded staging, checked phase transitions, and
//! resolution against adapter-reported outcomes. Backends execute the emitted
//! batch inside their own atomic transaction. This type owns no I/O.
const std = @import("std");
const records = @import("loam_records");
const transaction = @import("transaction.zig");
const residency = @import("residency.zig");
const collection = @import("collection.zig");
const retention = @import("retention.zig");
const custody = @import("collection_custody.zig");
const Schedule = @import("schedule.zig").Schedule;

pub const Store = struct {
    allocator: std.mem.Allocator,
    metadata: transaction.Metadata,
    cache: residency.Cache,
    retentions: retention.Registry,
    collection_work: ?collection.Request = null,
    collector: ?custody.Custody = null,
    restart_collection: bool = false,
    /// What the writer declared the staged batch removes.
    removal: transaction.Batch.Removal = .none,
    /// Each staged row keeps the view decoded when it was staged, so composing
    /// onto it and evaluating the batch never re-validate the envelope and its
    /// checksum.
    changes: []transaction.Mutation,
    /// Indices into `changes` ascending by object id, so staging finds a
    /// record it already staged by binary search. Preparing the batch puts
    /// `changes` itself in this order, the order `transaction.Batch` keeps.
    order: []usize,
    count: usize = 0,
    staged_bytes: usize = 0,
    /// Advances with every transition of the phase, the ticket, the committed
    /// metadata, or the staged set, so a reader that checked itself against
    /// the store can tell that nothing it checked has moved, without reading
    /// any of it back. Every assignment to those fields advances it.
    state_generation: u64 = 0,
    /// Counts each event that could have left a record unreachable: a
    /// committed batch that is no collection step, and the end of a lease, a
    /// pending read or a retention that a collection cycle kept as a root. A
    /// collection that began at the current count has nothing new to find.
    could_orphan: u64 = 0,
    /// Counts each write, other than a collection step, that the engine
    /// refused for room. Whoever schedules collection for this store reads
    /// it, whichever attachment made the write.
    refused_for_room: u64 = 0,
    /// The engine's last answer to a write said the store is near its soft
    /// limit: a commit reported it, or the write was refused for room.
    near_full: bool = false,
    /// Where the last commit left the store against its size limits. Null
    /// until a commit of this opening says, and under an executor that
    /// keeps no size account.
    size: ?@import("size.zig").Standing = null,
    /// The collection one attachment scheduled for this store. One does at
    /// a time, because a schedule counts growth and refusals from its own
    /// last cycle.
    schedule: ?Schedule = null,
    /// The newest read or lease, and the newest retention, when the last
    /// collection cycle ended. A holder that began later kept nothing from
    /// that cycle.
    cycle_end: struct { reads: u64 = 0, retentions: u64 = 0 } = .{},
    limits: Limits,
    sequence: u64 = 0,
    object_sequence: u64 = 0,
    creation_floor: u64 = 0,
    retain_committed: bool = false,
    ticket: ?transaction.Ticket = null,
    phase: Phase = .idle,

    pub const Phase = enum { idle, staging, prepared, writing, uncertain };
    pub const Limits = struct {
        records: records.Limits = .{},
        cache_slots: usize = 64,
        /// Records a walk may start reading before it needs them. Each holds a
        /// cache slot and its record's bytes until demand pins it, so the
        /// slots and budget must cover demand plus this depth.
        read_ahead: usize = 8,
        max_leases: usize = 128,
        resident_bytes: usize = 4 * 1024 * 1024,
        max_changes: usize = 64,
        staging_bytes: usize = 4 * 1024 * 1024,
        max_retentions: usize = 128,
        max_collection_roots: usize = 4096,

        /// The most roots the batch that begins a trace can capture: every
        /// retention, and every cached record with its strong edges. A
        /// `max_collection_roots` below this can refuse that batch.
        pub fn captureRoots(limits: Limits) error{InvalidLimits}!usize {
            const edges = std.math.add(usize, limits.records.max_edges, 1) catch return error.InvalidLimits;
            const cached = std.math.mul(usize, limits.cache_slots, edges) catch return error.InvalidLimits;
            return std.math.add(usize, limits.max_retentions, cached) catch error.InvalidLimits;
        }

        /// These limits with a work list that takes the batch that begins a
        /// trace and `window` more roots for readers that arrive while the
        /// trace runs. The list grows only as it is used.
        pub fn withCollectionWindow(limits: Limits, window: usize) error{InvalidLimits}!Limits {
            var sized = limits;
            sized.max_collection_roots = std.math.add(usize, try limits.captureRoots(), window) catch return error.InvalidLimits;
            return sized;
        }
    };

    /// Validate a Store configuration without opening or claiming a backend.
    pub fn validateConfiguration(schemas: []const records.Schema, limits: Limits) !void {
        if (limits.max_changes == 0 or schemas.len == 0) return error.InvalidLimits;
        for (schemas, 0..) |schema, i| {
            if (schema.version == 0) return error.UnsupportedSchema;
            for (schemas[0..i]) |prior| if (prior.id == schema.id and prior.version == schema.version) return error.DuplicateSchema;
        }
        try residency.Cache.validateLimits(limits.cache_slots, limits.max_leases, limits.resident_bytes, limits.records);
    }

    /// Schemas are borrowed until deinit. Metadata comes from an exclusively
    /// claimed backend, and the store continues the sequence that metadata
    /// last committed. Two live Stores over one claim are invalid.
    pub fn init(allocator: std.mem.Allocator, metadata: transaction.Metadata, schemas: []const records.Schema, limits: Limits) !Store {
        if (metadata.incarnation == 0) return error.InvalidLimits;
        try validateConfiguration(schemas, limits);
        var cache = try residency.Cache.init(allocator, limits.cache_slots, limits.read_ahead, limits.max_leases, limits.resident_bytes, limits.records, schemas);
        errdefer cache.deinit() catch unreachable;
        var retentions = try retention.Registry.init(allocator, limits.max_retentions);
        errdefer retentions.deinit(allocator) catch unreachable;
        const changes = try allocator.alloc(transaction.Mutation, limits.max_changes);
        errdefer allocator.free(changes);
        const order = try allocator.alloc(usize, limits.max_changes);
        return .{ .allocator = allocator, .metadata = metadata, .sequence = metadata.last_sequence, .cache = cache, .retentions = retentions, .changes = changes, .order = order, .limits = limits };
    }

    /// Refuses while a worker, lease or application outcome owns Store memory.
    /// Once a collection worker has returned, closing can leave its outcome
    /// unknown. A new exclusive opening reads committed metadata and clears
    /// any unfinished trace. No application receipt depends on that choice.
    pub fn deinit(self: *Store) !void {
        if (self.phase != .idle and !(self.phase == .uncertain and self.collection_work != null)) return error.Busy;
        for (self.retentions.entries) |entry| if (entry.sequence != 0) return error.Busy;
        try self.cache.deinit();
        try self.retentions.deinit(self.allocator);
        if (self.collector) |*work| work.deinit();
        self.allocator.free(self.changes);
        self.allocator.free(self.order);
        self.* = undefined;
    }

    pub fn acquire(self: *Store, id: records.ObjectId) !residency.Acquisition {
        if (self.collection_work != null) return error.Busy;
        if (self.phase == .uncertain) return error.RecoveryRequired;
        return self.cache.acquire(self.metadata, id, self.collectionCustody());
    }

    /// Read-ahead is optional, so a store that refuses demand reads has no room.
    pub fn acquireAhead(self: *Store, id: records.ObjectId) !residency.Ahead {
        if (self.collection_work != null or self.phase == .uncertain) return .full;
        return self.cache.acquireAhead(self.metadata, id, self.collectionCustody());
    }

    /// A holder that began at `sequence` ends. It kept its record from a
    /// collection cycle if one is running or it began before the last one
    /// ended, at `cycle_end`.
    fn holderEnded(self: *Store, sequence: u64, cycle_end: u64) void {
        if (self.collector != null or sequence <= cycle_end) self.could_orphan +%= 1;
    }

    pub fn completeRead(self: *Store, ticket: transaction.Ticket, result: residency.ReadResult) !void {
        self.holderEnded(ticket.sequence, self.cycle_end.reads);
        if (self.phase == .uncertain) try self.cache.cancel(ticket);
        return self.cache.complete(self.metadata, ticket, result);
    }

    pub fn cancelRead(self: *Store, ticket: transaction.Ticket) !void {
        try self.cache.cancel(ticket);
        self.holderEnded(ticket.sequence, self.cycle_end.reads);
    }

    /// The returned view borrows until release. It is a data snapshot, never
    /// evidence of current resource authority. Managed admission is separate.
    pub fn view(self: *Store, lease: residency.Lease) !records.View {
        if (self.phase == .uncertain) return error.RecoveryRequired;
        return self.cache.view(self.metadata, lease);
    }

    pub fn release(self: *Store, lease: residency.Lease) !void {
        try self.cache.release(self.metadata, lease);
        self.holderEnded(lease.sequence, self.cycle_end.reads);
    }

    /// Require a lease acquired at the current installed snapshot. Historical
    /// data remains viewable through view(), but cannot drive restoration.
    pub fn currentView(self: *Store, lease: residency.Lease) !records.View {
        if (self.phase == .uncertain) return error.RecoveryRequired;
        return self.cache.currentView(self.metadata, lease);
    }

    pub fn evict(self: *Store) void {
        self.cache.evict();
    }

    /// Acquire only already-resident current data. Never starts storage work.
    pub fn resident(self: *Store, id: records.ObjectId) !residency.Lease {
        if (self.collection_work != null) return error.Busy;
        if (self.phase == .uncertain) return error.RecoveryRequired;
        return self.cache.resident(self.metadata, id, self.collectionCustody());
    }

    pub fn evictObject(self: *Store, id: records.ObjectId) !bool {
        if (id.store != self.metadata.store) return error.ForeignObject;
        return self.cache.evictObject(id);
    }

    pub fn begin(self: *Store) !void {
        if (self.phase == .uncertain) return error.RecoveryRequired;
        if (self.phase != .idle) return error.Busy;
        if (self.metadata.revision == std.math.maxInt(u64)) return error.RevisionExhausted;
        self.sequence = try std.math.add(u64, self.sequence, 1);
        self.ticket = .{ .store = self.metadata.store, .incarnation = self.metadata.incarnation, .sequence = self.sequence, .revision = self.metadata.revision };
        self.creation_floor = self.object_sequence;
        self.phase = .staging;
        self.state_generation +%= 1;
    }

    /// Reserves an unpublished name for this opening, including forward edges
    /// and cycles within the current transaction. Names are never recycled.
    pub fn allocateId(self: *Store) !records.ObjectId {
        if (self.phase != .staging) return error.WrongPhase;
        self.object_sequence = try std.math.add(u64, self.object_sequence, 1);
        return .{ .store = self.metadata.store, .incarnation = self.metadata.incarnation, .sequence = self.object_sequence };
    }

    /// Copies a complete proposed record. A null expected revision creates a
    /// freshly allocated object. Otherwise the backend compares the existing row.
    /// Re-proposing a record this transaction already staged replaces the staged
    /// bytes and keeps the staged revision expectation, so one transaction can
    /// compose several operations that each advance the same record (an owner
    /// header, a parent row, a shared directory page) while the submitted batch
    /// still holds exactly one mutation per record. A different expectation, or
    /// re-proposing a staged removal, stays `DuplicateMutation`.
    pub fn putCopying(self: *Store, record: records.Record, expected: ?u64) !void {
        if (self.phase != .staging) return error.WrongPhase;
        if (record.id.store != self.metadata.store) return error.ForeignObject;
        const at = self.orderPosition(record.id);
        if (self.stagedAt(at, record.id)) |index| {
            const existing = self.changes[index];
            const old = existing.staged orelse return error.DuplicateMutation;
            if (!std.meta.eql(existing.expected, expected)) return error.DuplicateMutation;
            const old_len = old.bytes.len;
            const bytes = try self.encodeProposed(record, old_len);
            errdefer self.allocator.free(bytes);
            if (bytes.len > self.limits.staging_bytes - self.staged_bytes + old_len) return error.StagingCapacity;
            const staged = try self.decodeStaged(bytes);
            self.allocator.free(old.bytes);
            self.changes[index] = .{ .id = record.id, .expected = expected, .staged = staged };
            self.staged_bytes = self.staged_bytes - old_len + bytes.len;
            self.state_generation +%= 1;
            return;
        }
        if (self.count == self.changes.len) return error.ChangeCapacity;
        if (expected == null and (record.id.incarnation != self.metadata.incarnation or record.id.sequence > self.object_sequence or record.id.sequence <= self.creation_floor)) return error.InvalidObject;
        const bytes = try self.encodeProposed(record, 0);
        errdefer self.allocator.free(bytes);
        if (bytes.len > self.limits.staging_bytes - self.staged_bytes) return error.StagingCapacity;
        self.changes[self.count] = .{ .id = record.id, .expected = expected, .staged = try self.decodeStaged(bytes) };
        self.insertOrder(at);
        self.staged_bytes += bytes.len;
        self.state_generation +%= 1;
    }

    fn encodeProposed(self: *Store, record: records.Record, extra: usize) ![]u8 {
        var staged_record = record;
        staged_record.revision = self.metadata.revision + 1;
        var bounded = self.limits.records;
        bounded.max_record_bytes = @min(bounded.max_record_bytes, self.limits.staging_bytes - self.staged_bytes + extra);
        return staged_record.encodeAlloc(self.allocator, bounded, self.cache.schemas);
    }

    /// The encoder just produced `bytes`. Decoding them once here is the
    /// envelope check every later read-back and the evaluation would
    /// otherwise repeat.
    fn decodeStaged(self: *Store, bytes: []u8) !transaction.Staged {
        return transaction.Staged.decode(bytes, self.limits.records, self.cache.schemas);
    }

    fn stagedIndex(self: *const Store, id: records.ObjectId) ?usize {
        return self.stagedAt(self.orderPosition(id), id);
    }

    /// Where `id` sits in `order`, or where it would go.
    fn orderPosition(self: *const Store, id: records.ObjectId) usize {
        return std.sort.lowerBound(usize, self.order[0..self.count], StagedOrder{ .changes = self.changes, .id = id }, StagedOrder.compare);
    }

    /// The change index at `position` in `order` when it stages `id`.
    fn stagedAt(self: *const Store, position: usize, id: records.ObjectId) ?usize {
        if (position == self.count) return null;
        const index = self.order[position];
        return if (self.changes[index].id.eql(id)) index else null;
    }

    const StagedOrder = struct {
        changes: []const transaction.Mutation,
        id: records.ObjectId,
        fn compare(self: StagedOrder, index: usize) std.math.Order {
            return self.id.order(self.changes[index].id);
        }
    };

    /// Counts the change just written at `changes[count]`, ordered at
    /// `position`.
    fn insertOrder(self: *Store, position: usize) void {
        @memmove(self.order[position + 1 .. self.count + 1], self.order[position..self.count]);
        self.order[position] = self.count;
        self.count += 1;
    }

    /// Moves each change to its place in `order`, following the
    /// permutation's cycles in place.
    fn sortChanges(self: *Store) void {
        for (0..self.count) |start| {
            if (self.order[start] == start) continue;
            const change = self.changes[start];
            var at = start;
            while (true) {
                const from = self.order[at];
                self.order[at] = at;
                if (from == start) {
                    self.changes[at] = change;
                    break;
                }
                self.changes[at] = self.changes[from];
                at = from;
            }
        }
    }

    pub const Proposed = struct { view: records.View, expected: ?u64 };

    /// The transaction's own staged proposal for `id`, decoded for read-back, or
    /// null when this transaction staged none. Staging consults it to compose
    /// further changes onto the same record: each stage then re-proposes the
    /// record with the composed delta. The view borrows store-owned memory until
    /// that row is re-proposed or the transaction ends. The expectation is copied.
    pub fn proposed(self: *Store, id: records.ObjectId) !?Proposed {
        if (self.phase != .staging) return null;
        const index = self.stagedIndex(id) orelse return null;
        const change = &self.changes[index];
        const staged = change.staged orelse return null;
        return .{ .view = staged.view, .expected = change.expected };
    }

    /// Stage explicit deletion of a non-root record at the expected revision.
    /// Strong edges protect against collection. They do not veto deletion
    /// from outside this batch. Existing edges can then resolve to error.Gone,
    /// even after a rewrite that keeps them. Use prepareCollection for
    /// reclamation, or unlink all incoming references the application still
    /// expects to resolve before deleting their target.
    pub fn remove(self: *Store, id: records.ObjectId, expected: u64) !void {
        const at = try self.admit(id);
        self.changes[self.count] = .{ .id = id, .expected = expected, .staged = null };
        self.insertOrder(at);
        self.state_generation +%= 1;
    }

    /// Stage deletion of a non-root record at whatever revision it holds.
    /// It is for a record one other record alone links, written once, when
    /// the batch also rewrites that record without the link. That rewrite's
    /// expected revision is what holds the batch to the state its writer
    /// read. A row that is gone refuses `error.Gone` at commit.
    pub fn removeOwned(self: *Store, id: records.ObjectId) !void {
        const at = try self.admit(id);
        self.changes[self.count] = .{ .id = id, .expected = null, .staged = null, .any_revision = true };
        self.insertOrder(at);
        self.state_generation +%= 1;
    }

    /// Declare that the batch being staged removes data, though the records
    /// it writes may hold more bytes than before. A revoke is one: it
    /// rewrites a capability and adds to its history. A store that adds have
    /// filled still accepts such a batch, in room kept for removals.
    pub fn declareRemoval(self: *Store) !void {
        if (self.phase != .staging) return error.WrongPhase;
        self.removal = .declared;
    }

    /// Declare that the batch being staged removes data if it leaves the
    /// store no more counted bytes than it held, though it adds a record. A
    /// call that cuts content and journals the cut is one. The store counts
    /// the bytes, so a batch that writes more content than it cuts is an add.
    pub fn declareNetRemoval(self: *Store) !void {
        if (self.phase != .staging) return error.WrongPhase;
        if (self.removal == .none) self.removal = .net;
    }

    pub fn prepare(self: *Store) !transaction.Ticket {
        if (self.phase != .staging or self.count == 0) return error.WrongPhase;
        self.sortChanges();
        self.phase = .prepared;
        self.state_generation +%= 1;
        return self.ticket.?;
    }

    /// Prefer retaining prepared record buffers as resident data after commit.
    /// Installation transfers ownership without allocation. Pinned and cache-full
    /// cases may leave a record cold. This changes residency, not durability.
    pub fn retainOnCommit(self: *Store) !void {
        if (self.phase != .staging) return error.WrongPhase;
        self.retain_committed = true;
    }

    /// The immutable batch borrows store-owned memory until terminal completion.
    /// An adapter must stop accessing it before reporting any terminal outcome.
    pub fn beginWrite(self: *Store, ticket: transaction.Ticket) !transaction.Batch {
        try self.match(ticket, .prepared);
        self.phase = .writing;
        self.state_generation +%= 1;
        return self.batch();
    }

    pub fn completeWrite(self: *Store, ticket: transaction.Ticket, outcome: transaction.Outcome) !void {
        try self.match(ticket, .writing);
        switch (outcome) {
            .unknown => {
                self.phase = .uncertain;
                self.state_generation +%= 1;
            },
            .unchanged => |err| {
                if (err == error.StorageCapacity) {
                    self.near_full = true;
                    if (self.collection_work == null) self.refused_for_room +%= 1;
                }
                self.discard();
            },
            .committed => |committed| {
                try self.install(committed.metadata);
                self.size = committed.size orelse self.size;
                self.near_full = if (committed.size) |size| size.nearFull() else false;
            },
        }
    }

    pub fn recoveryBatch(self: *Store) !transaction.Batch {
        if (self.phase != .uncertain) return error.WrongPhase;
        return self.batch();
    }

    /// Recovery runs only after the original worker has terminated. A missing
    /// receipt cannot prove absence while that worker could still commit.
    pub fn resolve(self: *Store, ticket: transaction.Ticket, resolution: transaction.Resolution) !void {
        try self.match(ticket, .uncertain);
        switch (resolution) {
            .committed => |meta| try self.install(meta),
            .unchanged => self.discard(),
        }
    }

    pub fn abort(self: *Store) !void {
        if (self.phase != .staging and self.phase != .prepared) return error.Busy;
        self.discard();
    }

    /// Where a fresh mutation of `id` goes in `order`.
    fn admit(self: *Store, id: records.ObjectId) !usize {
        if (self.phase != .staging) return error.WrongPhase;
        if (id.store != self.metadata.store) return error.ForeignObject;
        if (self.count == self.changes.len) return error.ChangeCapacity;
        const at = self.orderPosition(id);
        if (self.stagedAt(at, id) != null) return error.DuplicateMutation;
        return at;
    }

    fn match(self: *Store, ticket: transaction.Ticket, phase: Phase) !void {
        if (self.ticket == null or !std.meta.eql(self.ticket.?, ticket)) return error.StaleCompletion;
        if (self.phase != phase) return error.WrongPhase;
    }

    fn batch(self: *Store) transaction.Batch {
        return .{
            .ticket = self.ticket.?,
            .changes = self.changes[0..self.count],
            .limits = self.limits.records,
            .schemas = self.cache.schemas,
            .collection = self.collection_work,
            .restart_collection = self.restart_collection,
            .removal = self.removal,
        };
    }

    fn install(self: *Store, meta: transaction.Metadata) !void {
        self.phase = .uncertain;
        self.state_generation +%= 1;
        const resolution = try self.batch().resolve(meta);
        if (resolution != .committed) return error.RecoveryRequired;
        self.cache.install(self.metadata, meta, self.batch(), self.collection_work != null);
        self.metadata = meta;
        self.restart_collection = false;
        if (self.collection_work) |work| self.collector.?.acknowledge(work.roots.len) else self.could_orphan +%= 1;
        if (self.retain_committed) for (self.changes[0..self.count]) |*change| {
            if (change.staged) |staged| {
                if (self.cache.adoptCommitted(meta, change.id, staged.bytes)) change.staged = null;
            }
        };
        self.discard();
    }

    /// What a collection schedule reads.
    pub fn facts(self: *const Store) Schedule.Facts {
        const phase = self.metadata.collection.phase;
        return .{
            .revision = self.metadata.revision,
            .record_bytes = self.metadata.record_bytes,
            .refused_for_room = self.refused_for_room,
            .near_full = self.near_full,
            .could_orphan = self.could_orphan,
            .running = phase != .idle,
            .reclaimed = self.metadata.collection.reclaimed_objects,
            .traces = phase == .idle or phase == .clearing or self.restart_collection,
        };
    }

    /// A suspended scheduler cannot drain a journal. Stop charging readers
    /// and force a fresh trace from current holders when writes resume.
    pub fn pauseCollection(self: *Store) !void {
        if (self.phase != .idle) return error.Busy;
        self.restart_collection = self.metadata.collection.tracing();
        self.releaseCollector();
    }

    fn releaseCollector(self: *Store) void {
        if (self.collector) |*work| {
            work.deinit();
            self.collector = null;
            self.cycle_end = .{ .reads = self.cache.next, .retentions = self.retentions.sequence };
        }
    }

    fn discard(self: *Store) void {
        // Neither a completed cycle nor an uncommitted first batch owns roots.
        if (self.collection_work != null and (self.metadata.collection.phase == .idle or self.restart_collection))
            self.releaseCollector();
        self.collection_work = null;
        for (self.changes[0..self.count]) |*change| if (change.staged) |staged| self.allocator.free(staged.bytes);
        self.count = 0;
        self.staged_bytes = 0;
        self.state_generation +%= 1;
        self.ticket = null;
        self.retain_committed = false;
        self.removal = .none;
        self.phase = .idle;
    }

    /// Keep an object and its strong graph alive independently of residency.
    /// This is privileged local custody. Callers must still obtain remote
    /// authority through Host capabilities, never by presenting this token.
    pub fn retain(self: *Store, id: records.ObjectId) !retention.Retention {
        if (self.phase == .uncertain) return error.RecoveryRequired;
        if (self.collection_work != null) return error.Busy;
        const prepared = try self.retentions.prepare(self.metadata, id);
        if (self.collectionCustody()) |work| try work.reserve(1);
        const token = self.retentions.install(prepared);
        if (self.collectionCustody()) |work| work.append(id);
        return token;
    }

    pub fn releaseRetention(self: *Store, token: retention.Retention) !void {
        try self.retentions.release(self.metadata, token);
        self.holderEnded(token.sequence, self.cycle_end.retentions);
    }

    /// Prepare a bounded tracing batch. Execute and settle it through the
    /// ordinary beginWrite/completeWrite/recovery path. New leases and live
    /// retention claims wait until completion. Existing leases remain usable.
    /// A batch finishes the unit it started, so it can run two steps past `work_limit`.
    pub fn prepareCollection(self: *Store, work_limit: usize) !transaction.Ticket {
        if (work_limit == 0) return error.InvalidLimits;
        try self.begin();
        errdefer self.discard();
        if (self.collector == null) self.collector = try custody.Custody.init(self.allocator, self.limits.max_collection_roots, self.limits.records.max_record_bytes);
        const work = &self.collector.?;
        // Erasing an earlier trace deletes no record, so it owes no holder a
        // mark and journals none. Its batches can be many, and none retires
        // an entry.
        const erasing = self.restart_collection or self.metadata.collection.phase == .clearing;
        std.debug.assert(!(erasing and work.tracking));
        if (!erasing and !work.tracking) self.captureCollectionCustody(work) catch |err| {
            self.releaseCollector();
            return err;
        };
        self.collection_work = .{
            .roots = if (work.tracking and (self.metadata.collection.phase == .idle or self.metadata.collection.tracing())) work.roots.items else &.{},
            .work_limit = work_limit,
            .scratch = work.scratch,
        };
        self.phase = .prepared;
        self.state_generation +%= 1;
        return self.ticket.?;
    }

    /// Every current holder becomes a root of the trace about to begin.
    fn captureCollectionCustody(self: *Store, work: *custody.Custody) !void {
        for (self.retentions.entries) |entry| if (entry.sequence != 0) {
            try work.reserve(1);
            work.append(entry.id);
        };
        for (self.cache.slots) |*slot| {
            if (slot.id() == null or (slot.pins == 0 and slot.contents != .loading)) continue;
            if (slot.contents == .resident) {
                const portrait = slot.contents.resident.view;
                try work.reserveRecord(portrait);
                work.appendRecord(portrait);
            } else {
                try work.reserve(1);
                work.append(slot.id().?);
            }
        }
        // Publish tracking only after every holder fits. A failed capture leaves
        // all portraits unmodified, so retry cannot mistake them for shaded data.
        for (self.cache.slots) |*slot| if (slot.contents == .resident) {
            slot.contents.resident.collection_reported = slot.pins != 0;
        };
        work.tracking = true;
    }

    /// The holder journal is half spent and a collection batch would retire it.
    pub fn collectionPressed(self: *const Store) bool {
        if (self.collector) |*work| return work.pressed();
        return false;
    }

    fn collectionCustody(self: *Store) ?*custody.Custody {
        // Finishing cannot delete another record. Its surviving holders are
        // captured at the next cycle, so admission creates no mark obligation.
        if (self.metadata.collection.phase == .finishing) return null;
        if (self.collector) |*work| if (work.tracking) return work;
        return null;
    }

    // An engine archive's open, commit, collection, recovery, and restore
    // write this state, and the Loam archive reads it.
    comptime {
        @import("foundation").refuseErrorValues(Store);
    }
};
