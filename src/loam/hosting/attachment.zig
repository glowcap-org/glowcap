//! Durable, record-backed actors attached to an existing Host. The attachment
//! emits storage work and queues ready calls on that Host's Vat. It owns no I/O.
const std = @import("std");
const identity_hash = @import("foundation").identity_hash;
const core = @import("loam_core");
const actors = @import("actors");
const driver = @import("driver_core");
const behavior = @import("behavior.zig");
const calls = @import("calls.zig");
const drive = @import("drive.zig");
const storage = @import("storage.zig");
const reference_scope = @import("reference_scope.zig");
const live_scope = @import("live_scope.zig");
const execution = @import("execution.zig");
const Discovery = @import("discovery.zig").Discovery;
pub const Behavior = behavior.Behavior;
pub const Call = behavior.Call;
pub const Work = union(enum) { read: core.Read, write: core.Batch, lookup: core.NameLookup };
pub const Options = struct {
    max_endpoints: usize = 128,
    max_calls: usize = 64,
    max_continuations: usize = 64,
    /// Independent runtime effect custody, excluding graph snapshots and
    /// storage leases. Each reservation charges this complete ceiling.
    continuation_bytes: usize = 64 * 1024,
    max_continuation_targets: usize = 32,
    /// Complete acquired arena blocks per call, including headers and slack.
    /// Admission reserves this ceiling. Heap backing grows only as needed.
    call_bytes: usize = 64 * 1024,
    /// Whole-call reservations for admitted operations, rather than live heap bytes.
    pending_bytes: usize = 4 * 1024 * 1024,
    /// Per attachment and ingress, retained call bytes after the Vat turn has
    /// dispatched. Null uses the Vat's queue byte allowance. An explicit budget
    /// permits larger application working sets without changing message queues.
    ingress_bytes: ?usize = null,
    max_retirements: usize = 16,
    max_reference_saves: usize = 64,
    forward_reply_bytes: usize = 16 * 1024,
    reference_scope: ?*reference_scope.Scope = null,
    live_scope: ?*live_scope.Scope = null,
    /// Stable embedding-owned attachment name. Borrowed until this attachment closes.
    attachment_name: ?[]const u8 = null,
    sleep_policy: enum { lru, every_turn } = .lru,

    /// Shared admission laws also run before foreign storage construction.
    pub fn validate(self: Options, default_ingress_bytes: usize) !void {
        if (self.max_endpoints == 0 or self.max_calls == 0 or self.call_bytes == 0 or self.pending_bytes < self.call_bytes) return error.InvalidLimits;
        if ((self.ingress_bytes orelse default_ingress_bytes) < self.call_bytes) return error.InvalidLimits;
        _ = try execution.Execution.sizeBound(self.forward_reply_bytes);
    }
};
pub const Stats = struct { loads: u64 = 0, invocations: u64 = 0, sleeps: u64 = 0 };

/// One live endpoint row. `Attachment.liveEntry` finds it by endpoint id and
/// `Attachment.entryFor` by capability, so no call path walks the table.
pub const Entry = struct {
    owner: *Attachment,
    id: core.ObjectId = undefined,
    actor: ?actors.Ref = null,
    retention: ?core.Retention = null,
};
pub const Operation = calls.Operation;
pub const Loading = struct { request: core.Read, submitted: bool = false, reader: Reader };
/// Who completes a read: the Store for a shared load, an operation's
/// preparation for its own, or nobody for a read-ahead, whose loss is only a
/// later demand read.
pub const Reader = union(enum) { store, ahead, operation: usize };
pub const Writing = struct { batch: core.Batch, operation: ?usize, submitted: bool = false, uncertain: bool = false };
/// One staged publication tombstone and custody of its hidden Host row.
/// Unknown outcomes preserve the exact row until recovery restores visibility
/// or confirms removal, without allocation or loading the recipe again.
pub const Retirement = struct {
    record: core.ObjectId,
    swiss: driver.Host.DurableSwiss,
    fenced: bool = false,
    receipt: ?driver.Host.DurableRetirement = null,
};

pub const Attachment = struct {
    allocator: std.mem.Allocator,
    host: *driver.Host,
    store: *core.Store,
    behaviors: []const Behavior,
    options: Options,
    entries: []Entry,
    /// Each live entry by its endpoint id. A released row leaves it at the
    /// next Vat boundary, so a stale row may still occupy its slot while its
    /// id maps to a fresh one.
    index: identity_hash.Map(core.ObjectId, u32),
    /// Slots with no actor, ready for `restoreEdge`.
    free: std.ArrayList(u32),
    operations: []Operation,
    reads: []?Loading,
    retirements: []?Retirement,
    discovery: ?*Discovery = null,
    collection: ?storage.Turn = null,
    writing: ?Writing = null,
    runner: actors.Ref,
    sequence: u64 = 0,
    /// Reserved call ceilings. Nonzero even for calls with no acquired backing.
    pending_bytes: usize = 0,
    reference_saves: usize = 0,
    continuations: usize = 0,
    /// Continuations with an executor or dispatch-front retain. A continuation
    /// held solely by read scopes is passive custody and does not prevent close.
    effect_continuations: usize = 0,
    /// Passive read scopes share the continuation budget, but hold only closed
    /// routing metadata after destroy. Outstanding calls still own pending_bytes.
    read_scopes: usize = 0,
    dependent_facets: usize = 0,
    advancing: bool = false,
    closing: bool = false,
    stats: Stats = .{},

    /// Borrows Host, Store, and behavior descriptors until destroy. Attachments
    /// sharing a Store serialize through its single write lane and reprepare
    /// calls whenever another owner changes the committed revision.
    pub fn create(allocator: std.mem.Allocator, host: *driver.Host, store: *core.Store, behaviors: []const Behavior, options: Options) !*Attachment {
        if (store.phase != .idle) return error.Busy;
        try options.validate(host.vat.queue_limits.max_pending_bytes);
        for (behaviors, 0..) |item, i| {
            var found = false;
            for (store.cache.schemas) |schema| if (schema.id == item.schema and schema.version == item.version) {
                found = true;
            };
            if (!found) return error.UnsupportedSchema;
            for (behaviors[0..i]) |previous| if (previous.schema == item.schema and previous.version == item.version) return error.DuplicateSchema;
        }
        const self = try allocator.create(Attachment);
        errdefer allocator.destroy(self);
        const entries = try allocator.alloc(Entry, options.max_endpoints);
        errdefer allocator.free(entries);
        for (entries) |*entry| entry.* = .{ .owner = self };
        const slots = std.math.cast(u32, options.max_endpoints) orelse return error.InvalidLimits;
        var index: identity_hash.Map(core.ObjectId, u32) = .empty;
        errdefer index.deinit(allocator);
        try index.ensureTotalCapacity(allocator, slots);
        var free = try std.ArrayList(u32).initCapacity(allocator, slots);
        errdefer free.deinit(allocator);
        var slot = slots;
        while (slot > 0) : (slot -= 1) free.appendAssumeCapacity(slot - 1);
        const operations = try allocator.alloc(Operation, options.max_calls);
        errdefer allocator.free(operations);
        @memset(operations, .{});
        const reads = try allocator.alloc(?Loading, store.limits.cache_slots);
        errdefer allocator.free(reads);
        @memset(reads, null);
        if (options.max_retirements == 0) return error.InvalidLimits;
        const retirements = try allocator.alloc(?Retirement, options.max_retirements);
        errdefer allocator.free(retirements);
        @memset(retirements, null);
        if ((options.reference_scope == null) != (options.attachment_name == null) or options.max_reference_saves == 0) return error.InvalidLimits;
        const runner = try host.vat.spawn(drive.Runner, .{ .owner = self });
        errdefer host.vat.discardFreshActor(runner);
        self.* = .{ .allocator = allocator, .host = host, .store = store, .behaviors = behaviors, .options = options, .entries = entries, .index = index, .free = free, .operations = operations, .reads = reads, .retirements = retirements, .runner = runner };
        if (options.reference_scope) |scope| try scope.register(self);
        errdefer if (options.reference_scope) |scope| scope.unregister(self);
        if (options.live_scope) |scope| try scope.register(self);
        return self;
    }

    /// Refuses pending work with nothing changed. Otherwise stops future calls
    /// and releases the attachment's ownership. Live endpoint boxes retain only
    /// its closed routing metadata until their existing Host/Vat custody ends.
    /// Do not use self after it succeeds.
    pub fn destroy(self: *Attachment) !void {
        try self.topLevel();
        if (self.pending_bytes != 0 or self.writing != null or self.reference_saves != 0 or self.effect_continuations != 0) return error.Busy;
        for (self.reads) |read| if (read != null) return error.Busy;
        for (self.retirements) |retirement| if (retirement != null) return error.Busy;
        if (self.options.live_scope) |scope| if (scope.hasPendingWork()) return error.Busy;
        if (self.holdsSchedule() and self.store.phase != .idle) return error.Busy;
        // Cross a normal Vat boundary to retire released proxy boxes before
        // freeing the entry storage their destructors reference. The boundary
        // changes nothing this attachment owns, so its refusal leaves it whole.
        _ = try self.host.vat.near(self.runner, .{ .verb = "barrier", .args = &.{} });
        // The commit point. Uninstalling discovery is the last refusal, and
        // the teardown after it has none.
        if (self.discovery) |discovery| try discovery.destroy();
        // No scheduler remains responsible for draining this journal.
        // A sibling can restart from the current holders on its next turn.
        if (self.holdsSchedule()) {
            self.store.pauseCollection() catch unreachable;
            self.store.schedule = null;
        }
        self.host.vat.releaseActor(self.runner.local);
        for (self.entries) |*entry| if (entry.retention) |token| {
            // Every held token came from this Store's current opening.
            self.store.releaseRetention(token) catch unreachable;
            entry.retention = null;
        };
        if (self.options.reference_scope) |scope| scope.unregister(self);
        if (self.options.live_scope) |scope| scope.unregister(self);
        self.closing = true;
        releaseClosed(self);
    }

    /// Privileged restoration consumes a checked record lease, not an arbitrary
    /// caller-supplied object name. Remote users enter through held capabilities.
    pub fn restore(self: *Attachment, lease: core.Lease) !driver.Capability {
        if (self.closing) return error.AttachmentClosed;
        const view = try self.store.currentView(lease);
        if (!view.rooted) return error.NotRooted;
        _ = try self.findBehavior(view);
        return restoreEdge(self, view.id);
    }

    /// Save a held local actor capability as a strong portrait edge. Foreign,
    /// volatile, and other-attachment targets have no restoration contract here.
    pub fn capture(self: *Attachment, ref: driver.Capability) !core.Edge {
        const entry = try self.entryFor(ref);
        return .{ .target = entry.id };
    }

    /// Take custody of one occurrence for already admitted attachment work.
    pub fn retainOccurrence(self: *Attachment, ref: driver.Capability) !driver.Capability {
        try self.host.claimOwner();
        return self.host.capabilities.retainResolved(ref);
    }

    /// Construct a dependent runtime facet from two live capabilities. The
    /// source id only selects the already-held endpoint entry. It never restores
    /// authority. Both actor retains transfer into the facet on successful spawn.
    pub fn projectDependent(self: *Attachment, source: core.ObjectId, target: driver.Capability) !driver.Capability {
        if (self.closing) return error.AttachmentClosed;
        const source_entry = self.liveEntry(source) orelse return error.NotDurable;
        const guard = try self.host.retainLocalCapability(source_entry.actor.?);
        const held_target = self.retainOccurrence(target) catch |err| {
            self.host.releaseCapabilityTerminal(guard);
            return err;
        };
        if (self.dependent_facets == std.math.maxInt(usize)) {
            self.host.releaseCapabilityTerminal(held_target);
            self.host.releaseCapabilityTerminal(guard);
            return error.EndpointCapacity;
        }
        self.dependent_facets += 1;
        // Vat.spawn adopts initial state on every outcome, including allocation
        // refusal. The endpoint destructor owns both retains and the count.
        const actor = try self.host.vat.spawn(driver.Hosting(calls.DependentEndpoint), .{ .inner = .{
            .owner = self,
            .guard = guard,
            .target = held_target,
        } });
        errdefer self.host.vat.discardFreshActor(actor);
        return self.host.liftLocalActor(actor);
    }

    pub fn pin(self: *Attachment, ref: driver.Capability) !core.Lease {
        return self.store.resident((try self.entryFor(ref)).id);
    }

    pub fn sleep(self: *Attachment, ref: driver.Capability) !void {
        try self.topLevel();
        const entry = try self.entryFor(ref);
        for (self.operations) |operation| if (operation.phase != .free and operation.entry == entry) return error.Busy;
        if (try self.store.evictObject(entry.id)) self.stats.sleeps += 1;
    }

    pub const advance = drive.advance;
    pub const advanceProgress = drive.advanceProgress;
    pub const prefetch = storage.prefetch;
    pub const readAhead = storage.readAhead;
    pub const nextWork = storage.nextWork;
    pub const nextWrite = storage.nextWrite;
    pub const completeRead = storage.completeRead;
    pub const completeLookup = storage.completeLookup;
    pub const completeWrite = storage.completeWrite;
    pub const awaitsRecovery = storage.awaitsRecovery;
    pub const recoveryBatch = storage.recoveryBatch;
    pub const resolve = storage.resolve;
    /// What a schedule holds to name this attachment as the one running it.
    pub fn scheduleToken(self: *const Attachment) usize {
        return @intFromPtr(self);
    }

    /// Whether this attachment runs its store's collection schedule.
    pub fn holdsSchedule(self: *const Attachment) bool {
        const schedule = self.store.schedule orelse return false;
        return self.collection != null and schedule.holder == self.scheduleToken();
    }

    pub const collectAfter = storage.collectAfter;
    pub const collectStop = storage.collectStop;
    pub const own_collection_work = storage.own_collection_work;
    pub const submit = storage.submit;

    /// Work still owned by this attachment, including cold discovery after
    /// its last caller leaves. Shutdown must deliver every submitted completion.
    pub fn hasPendingWork(self: *const Attachment) bool {
        // A stop made while the Store was busy finishes on an advance.
        if (self.holdsSchedule()) if (if (self.collection.? == .stopped) self.store.phase == .idle else self.store.schedule.?.due(self.store.facts())) return true;
        return self.pending_bytes != 0 or self.hasStorageWork();
    }

    pub fn hasStorageWork(self: *const Attachment) bool {
        if (self.writing != null) return true;
        for (self.reads) |read| if (read != null) return true;
        for (self.retirements) |retirement| if (retirement != null) return true;
        if (self.discovery) |discovery| for (discovery.groups) |group| if (group != null) return true;
        if (self.options.live_scope) |scope| if (scope.hasPendingWork()) return true;
        return false;
    }

    pub fn findBehavior(self: *Attachment, view: core.RecordView) !Behavior {
        for (self.behaviors) |item| if (item.schema == view.schema and item.version == view.schema_version) return item;
        return error.UnsupportedBehavior;
    }

    pub fn entryFor(self: *Attachment, ref: driver.Capability) !*Entry {
        if (self.closing) return error.AttachmentClosed;
        const actor = self.host.localActorFor(ref) orelse return error.NotDurable;
        const endpoint = self.host.vat.stateAs(driver.Hosting(calls.Endpoint), actor.local) orelse return error.NotDurable;
        const entry = endpoint.inner.entry;
        if (entry.owner != self or entry.actor == null) return error.NotDurable;
        return entry;
    }

    /// The live row for endpoint `id`, if this attachment holds one.
    pub fn liveEntry(self: *Attachment, id: core.ObjectId) ?*Entry {
        const slot = self.index.get(id) orelse return null;
        const entry = &self.entries[slot];
        return if (entry.actor != null) entry else null;
    }

    /// Return a row whose endpoint actor is gone. The row's id leaves the
    /// index unless a fresh row already took it over.
    pub fn releaseEntry(self: *Attachment, entry: *Entry) void {
        entry.actor = null;
        const slot: u32 = @intCast((@intFromPtr(entry) - @intFromPtr(self.entries.ptr)) / @sizeOf(Entry));
        if (self.index.get(entry.id)) |mapped| if (mapped == slot) std.debug.assert(self.index.remove(entry.id));
        self.free.appendAssumeCapacity(slot);
    }

    /// The durable endpoint a capability designates here: the endpoint itself,
    /// or the stored target of a dependent facet this attachment projected.
    /// Designation names a record. It admits nothing.
    pub fn designated(self: *Attachment, ref: driver.Capability) !core.ObjectId {
        if (self.entryFor(ref)) |entry| return entry.id else |err| if (err != error.NotDurable) return err;
        const actor = self.host.localActorFor(ref) orelse return error.NotDurable;
        const facet = self.host.vat.stateAs(driver.Hosting(calls.DependentEndpoint), actor.local) orelse return error.NotDurable;
        if (facet.inner.owner != self) return error.NotDurable;
        return (try self.entryFor(facet.inner.target)).id;
    }

    /// Admit one top-level attachment verb. The owner thread is checked
    /// before any attachment state is read, so a call from another thread is
    /// refused `WrongThread` in every build mode.
    pub fn topLevel(self: *Attachment) !void {
        try self.host.claimOwner();
        if (self.closing) return error.AttachmentClosed;
        if (self.advancing or self.host.vat.turn_depth != 0 or self.host.callback_latch.isHeld()) return error.ReenteredAttachment;
    }
};

/// Internal restoration of an already-validated stored capability edge.
pub fn restoreEdge(self: *Attachment, id: core.ObjectId) !driver.Capability {
    if (self.closing) return error.AttachmentClosed;
    if (id.store != self.store.metadata.store) return error.NotDurable;
    // A row whose actor was released keeps its slot until the next Vat
    // boundary retires it, and a fresh row takes the id over meanwhile.
    if (self.liveEntry(id)) |entry| if (self.host.vat.hasActor(entry.actor.?.local)) return self.host.retainLocalCapability(entry.actor.?);
    const slot = self.free.pop() orelse return error.EndpointCapacity;
    const entry = &self.entries[slot];
    entry.id = id;
    const retained = self.store.retain(id) catch |err| {
        self.free.appendAssumeCapacity(slot);
        return err;
    };
    errdefer self.store.releaseRetention(retained) catch unreachable;
    // From here the endpoint's destructor returns the row: a refused spawn
    // and a discarded fresh actor both run it.
    const actor = try self.host.vat.spawn(driver.Hosting(calls.Endpoint), .{ .inner = .{ .entry = entry } });
    entry.actor = actor;
    errdefer self.host.vat.discardFreshActor(actor);
    const result = try self.host.liftLocalActor(actor);
    entry.retention = retained;
    self.index.putAssumeCapacity(id, slot);
    return result;
}

pub fn releaseClosed(self: *Attachment) void {
    if (!self.closing) return;
    if (self.continuations != 0) return;
    if (self.dependent_facets != 0) return;
    if (self.free.items.len != self.entries.len) return;
    self.allocator.free(self.reads);
    self.allocator.free(self.operations);
    self.allocator.free(self.retirements);
    self.index.deinit(self.allocator);
    self.free.deinit(self.allocator);
    self.allocator.free(self.entries);
    const allocator = self.allocator;
    allocator.destroy(self);
}
