//! Host-scoped capability identity (ADR-0026).
//!
//! Wire positions remain session names. This registry gives the composed Host
//! an opaque name for the target behind one of those positions. Zig refs
//! carry their Registry scope. Adapters that erase it must provide a wider id
//! source. A reverse index canonicalizes repeated observations, while an
//! intrusive per-session list invalidates exactly the rows homed on a closing
//! session. Invalidated rows keep only their id and outstanding
//! application-retain count: use fails immediately, but a later
//! language-finalizer release still has a deterministic recipient.

const std = @import("std");
const sparse = @import("sparse_index.zig");

const model = @import("model");
const engine = @import("engine");

/// One Host-minted inline handoff promise. The containing Host is the owner
/// dimension. Monotonic issuance is the epoch, and the distinct type keeps this
/// namespace out of every other Host integer table by construction.
pub const PromiseId = enum(u64) { _ };

/// An opaque capability in one Host composition. The registry pointer is the
/// scope proof. A pointer-free projection uses an adapter-injected process-wide
/// issuer so its raw handle also fails closed when presented to another Host.
/// `raw` exists only for the session memo and later ABI projection.
pub const Ref = struct {
    registry: *const Registry,
    id: CapabilityId,

    pub fn raw(self: Ref) u64 {
        return @backingInt(self.id);
    }

    pub fn eql(self: Ref, other: Ref) bool {
        return self.registry == other.registry and self.id == other.id;
    }
};
comptime {
    if (@sizeOf(Ref) != 16) @compileError("HostRef must remain a two-word scoped handle");
}

/// The target a Host capability retains while live.
pub const Target = union(enum) {
    /// One actor in the Host Vat. Ports lazily assign wire positions.
    local: u64,
    /// One real import on its owning session.
    remote: struct {
        peer_handle: engine.PeerHandle,
        far: model.FarRef,
        /// Host-monotonic stamp for this live import-row incarnation. A partner
        /// may reuse the numeric position after release. The stamp prevents the
        /// old Host row from becoming canonical for the replacement.
        incarnation: u64,
    },
    /// One Host-owned promise created before its handoff redemption settles.
    /// The promise row owns its eventual target. This registry owns only the
    /// opaque application identity and retain count.
    deferred: PromiseId,

    /// The home session of a remote capability.
    pub fn peerHandle(self: Target) ?engine.PeerHandle {
        return switch (self) {
            .local, .deferred => null,
            .remote => |remote| remote.peer_handle,
        };
    }
};

const CapabilityId = enum(u64) { _ };

/// One fresh local identity minted before an actor becomes observable. This is
/// a short-lived transaction token: Host owns the reserve/commit sequence and
/// never stores it or lets another registry operation intervene.
pub const FreshLocalReservation = struct {
    registry: *Registry,
    id: CapabilityId,
};

/// Optional source for ids that leave the Zig scoped `Ref`. Zig callers
/// need no issuer because the Registry pointer carries scope. Pointer-free
/// adapters inject their own process-wide authority. Like an allocator,
/// the issuer must not reenter the Host while a reservation is in progress.
pub const IdIssuer = struct {
    ctx: ?*anyopaque = null,
    next: *const fn (?*anyopaque) error{CapabilitySpaceExhausted}!u64,
};

const Entry = struct {
    target: Target,
    peer_prev: ?u32 = null,
    peer_next: ?u32 = null,
};

const Slot = struct {
    retains: u64 = 0,
    state: State,

    fn addRetain(self: *Slot) error{RetainOverflow}!void {
        self.retains = std.math.add(u64, self.retains, 1) catch return error.RetainOverflow;
    }

    const State = union(enum) {
        free: ?u32,
        live: Entry,
        /// Its remote home has closed. No capability operation may resolve
        /// this row, but already-issued handles must still settle their
        /// release units without manufacturing UnknownCapability failures.
        retired,
    };
};

/// One live/reusable Host-capability slot. This is Host-wide, not per session.
/// Keep the retained high-water cost explicit as the target grows fields.
pub const slot_budget_bytes: usize = 72;
comptime {
    if (@sizeOf(Slot) > slot_budget_bytes) @compileError(std.fmt.comptimePrint(
        "driver_core capability slot is {d} bytes, over its {d}-byte Host-wide retained-row budget",
        .{ @sizeOf(Slot), slot_budget_bytes },
    ));
}

/// Host-owned canonical capability rows. Storage grows to the high-water mark
/// of simultaneously live rows plus invalidated rows whose application retains
/// have not settled yet. A full drain sheds burst storage.
/// Released slots are reused, but public ids are never
/// reused by this registry, so stale handles fail the Host-owned `by_id`
/// lookup. Pointer-free projections use opaque ids whose issuer also separates
/// Hosts. Zig refs carry the Registry pointer as their scope proof.
pub const Registry = struct {
    slots: std.ArrayList(Slot) = .empty,
    free_head: ?u32 = null,
    by_target: std.AutoHashMapUnmanaged(Target, Canonical) = .empty,
    by_id: IdMap = .empty,
    peer_heads: std.AutoHashMapUnmanaged(engine.PeerHandle, u32) = .empty,
    id_issuer: ?IdIssuer = null,
    next_local_id: u64 = ref_base,

    // The owning registry supplies scope. An internal slot index fits
    // beside the id in the same space as a public two-word ref.
    const Canonical = struct { id: CapabilityId, index: u32 };
    const IdMap = std.AutoHashMapUnmanaged(CapabilityId, u32);

    pub const Error = std.mem.Allocator.Error || ReleaseError || error{
        CapabilitySpaceExhausted,
        RetainOverflow,
    };

    /// What a release can refuse. It takes no memory and no id.
    pub const ReleaseError = error{ ReleaseExceedsRetains, UnknownCapability };

    // Private to this opaque type: this is not a reservation in any CapTP
    // position space. Keeping the high band makes zero and ordinary wire
    // positions invalid handles. `ref_end` is an exhausted sentinel and is
    // never issued.
    const ref_base: u64 = 1 << 62;
    const ref_end: u64 = 1 << 63;
    pub fn init(id_issuer: ?IdIssuer) Registry {
        return .{ .id_issuer = id_issuer };
    }

    pub fn deinit(self: *Registry, allocator: std.mem.Allocator) void {
        self.peer_heads.deinit(allocator);
        self.by_id.deinit(allocator);
        self.by_target.deinit(allocator);
        self.slots.deinit(allocator);
        self.* = .{};
    }

    /// Mint an id and reserve every backing slot a fresh local target needs.
    /// The Host calls this immediately before spawning or publishing an actor,
    /// then commits without any intervening registry operation. An id is burned
    /// when the later actor operation fails: public ids are never reused,
    /// including across rolled-back transactions.
    pub fn reserveFreshLocal(self: *Registry, allocator: std.mem.Allocator) Error!FreshLocalReservation {
        try self.reserveRow(allocator);
        return .{ .registry = self, .id = try self.nextId() };
    }

    /// Commit the fresh local target promised by `reserveFreshLocal`. This is
    /// infallible because the reservation already minted the id and reserved
    /// both indexes and one slot. Actor ids are Vat-monotonic, so a freshly
    /// spawned actor cannot already have a live canonical row.
    pub fn commitFreshLocal(self: *Registry, reservation: FreshLocalReservation, actor_id: u64) Ref {
        std.debug.assert(reservation.registry == self);
        const target: Target = .{ .local = actor_id };
        std.debug.assert(!self.by_target.contains(target));
        std.debug.assert(!self.by_id.contains(reservation.id));

        return self.install(reservation.id, target, null);
    }

    fn liveSlot(self: *Registry, ref: Ref) error{ UnknownCapability, CapabilityClosed }!*Slot {
        const entry = self.lookup(ref) orelse return error.UnknownCapability;
        const slot = &self.slots.items[entry.value_ptr.*];
        if (slot.state != .live) return error.CapabilityClosed;
        return slot;
    }

    /// Copy existing authority. Only a live row can gain a retain, and
    /// this path has neither an allocator nor permission to mint an id.
    pub fn retainRef(self: *Registry, ref: Ref) error{ UnknownCapability, CapabilityClosed, RetainOverflow }!Ref {
        const slot = try self.liveSlot(ref);
        try slot.addRetain();
        return ref;
    }

    /// Like resolve, internal value projection treats every missing target alike.
    pub fn retainResolved(self: *Registry, ref: Ref) error{ UnknownCapability, RetainOverflow }!Ref {
        return self.retainRef(ref) catch |err| switch (err) {
            error.UnknownCapability, error.CapabilityClosed => error.UnknownCapability,
            error.RetainOverflow => error.RetainOverflow,
        };
    }

    /// The session memo names a candidate. Check its home, position and
    /// descriptor before adding a retain, all under the same registry lookup.
    pub fn retainImport(
        self: *Registry,
        ref: Ref,
        home: engine.PeerHandle,
        far: model.FarRef,
    ) error{ UnknownCapability, ForeignArgument, ImportKindConflict, RetainOverflow }!Ref {
        const slot = self.liveSlot(ref) catch return error.UnknownCapability;
        const target = slot.state.live.target;
        if (target != .remote) return error.ForeignArgument;
        if (target.remote.peer_handle != home or !std.meta.eql(target.remote.far, far))
            return error.ImportKindConflict;
        try slot.addRetain();
        return ref;
    }

    /// Retain a target without taking ownership of a new actor root.
    pub fn retainTarget(self: *Registry, allocator: std.mem.Allocator, target: Target) Error!Ref {
        return (try self.retainTargetWithStatus(allocator, target)).ref;
    }

    /// A fresh local identity needs one Vat root, regardless of how many
    /// times the application retains it.
    pub fn retainTargetWithStatus(self: *Registry, allocator: std.mem.Allocator, target: Target) Error!struct { ref: Ref, fresh: bool } {
        if (self.by_target.get(target)) |existing| {
            const slot = &self.slots.items[existing.index];
            std.debug.assert(slot.state == .live);
            try slot.addRetain();
            return .{ .ref = .{ .registry = self, .id = existing.id }, .fresh = false };
        }

        try self.reserveRow(allocator);
        const id = try self.nextId();
        const prior = if (target.peerHandle()) |peer| self.peer_heads.get(peer) else null;
        if (target.peerHandle() != null and prior == null)
            try self.peer_heads.ensureUnusedCapacity(allocator, 1);
        return .{ .ref = self.install(id, target, prior), .fresh = true };
    }

    fn install(self: *Registry, id: CapabilityId, target: Target, prior: ?u32) Ref {
        const index = self.acquireSlotAssumeCapacity();
        self.slots.items[index] = .{
            .retains = 1,
            .state = .{ .live = .{ .target = target, .peer_next = prior } },
        };
        if (target.peerHandle()) |peer| {
            if (prior) |head| self.liveEntryAt(head).peer_prev = index;
            self.peer_heads.putAssumeCapacity(peer, index);
        }
        self.by_id.putAssumeCapacity(id, index);
        self.by_target.putAssumeCapacity(target, .{ .id = id, .index = index });
        return .{ .registry = self, .id = id };
    }

    pub fn hasTarget(self: *const Registry, target: Target) bool {
        return self.by_target.contains(target);
    }

    /// A retired handle has a count but no target.
    fn retained(self: *const Registry, ref: Ref) ?struct { retains: u64, target: ?Target } {
        const entry = self.lookup(ref) orelse return null;
        const slot = &self.slots.items[entry.value_ptr.*];
        return .{ .retains = slot.retains, .target = switch (slot.state) {
            .live => |live| live.target,
            .retired => null,
            .free => unreachable,
        } };
    }

    pub fn resolve(self: *const Registry, ref: Ref) ?Target {
        return (self.retained(ref) orelse return null).target;
    }

    pub fn liveTarget(self: *const Registry, ref: Ref) error{ CapabilityClosed, UnknownCapability }!Target {
        const held = self.retained(ref) orelse return error.UnknownCapability;
        return held.target orelse error.CapabilityClosed;
    }

    pub fn retainCount(self: *const Registry, ref: Ref) ?u64 {
        return (self.retained(ref) orelse return null).retains;
    }

    /// Reconstitute this registry's scoped handle from an internally retained
    /// raw id. Invalidated rows remain nameable only so an already-issued
    /// application handle can release its outstanding unit. `resolve` still
    /// refuses every use. A fully released or foreign id stays stale.
    pub fn refForRaw(self: *const Registry, raw: u64) ?Ref {
        const id: CapabilityId = @fromBackingInt(@intCast(raw));
        if (!self.by_id.contains(id)) return null;
        return .{ .registry = self, .id = id };
    }

    pub const Release = union(enum) {
        done,
        local: u64,
        deferred: PromiseId,
        remote: struct { target: @FieldType(Target, "remote"), remaining: u64 },
    };

    /// Local releases commit with the lookup. A remote release must publish
    /// wire GC first, so return its snapshot without touching the count.
    pub fn releaseOrPrepareRemote(self: *Registry, allocator: std.mem.Allocator, ref: Ref, delta: u64) ReleaseError!Release {
        const entry = try self.checkedRelease(ref, delta);
        const slot = &self.slots.items[entry.value_ptr.*];
        if (delta == 0) return .done;
        if (slot.state == .live and slot.state.live.target == .remote)
            return .{ .remote = .{ .target = slot.state.live.target.remote, .remaining = slot.retains - delta } };
        const retired = self.releaseAt(allocator, entry, delta) orelse return .done;
        return switch (retired) {
            .local => |actor| .{ .local = actor },
            .deferred => |id| .{ .deferred = id },
            .remote => unreachable,
        };
    }

    /// Release `delta` application retains. The final release reclaims the row.
    /// This registry never reuses its public id, even when the slot is reused.
    pub fn release(self: *Registry, allocator: std.mem.Allocator, ref: Ref, delta: u64) ReleaseError!?Target {
        return self.releaseAt(allocator, try self.checkedRelease(ref, delta), delta);
    }

    fn checkedRelease(self: *Registry, ref: Ref, delta: u64) ReleaseError!IdMap.Entry {
        const entry = self.lookup(ref) orelse return error.UnknownCapability;
        if (delta > self.slots.items[entry.value_ptr.*].retains) return error.ReleaseExceedsRetains;
        return entry;
    }

    fn releaseAt(self: *Registry, allocator: std.mem.Allocator, entry: IdMap.Entry, delta: u64) ?Target {
        const index = entry.value_ptr.*;
        const slot = &self.slots.items[index];
        slot.retains -= delta;
        if (slot.retains != 0) return null;

        const target = switch (slot.state) {
            .live => |live| self.unlink(live),
            .retired => null,
            .free => unreachable,
        };
        self.by_id.removeByPtr(entry.key_ptr);
        if (self.by_id.count() == 0) {
            // Only the id index includes release-only rows. Once it drains
            // no handle can name a slot. Keep the issuer and its sequence.
            self.free_head = null;
            self.slots.clearRetainingCapacity();
            sparse.trimEmptyList(&self.slots, allocator);
            sparse.settleEmptied(&self.by_id, allocator);
            sparse.settleEmptied(&self.by_target, allocator);
            sparse.settleEmptied(&self.peer_heads, allocator);
        } else {
            slot.state = .{ .free = self.free_head };
            self.free_head = index;
        }
        return target;
    }

    /// Invalidate every capability homed on `peer_handle` without scanning rows
    /// belonging to other sessions. The target and canonical index disappear
    /// immediately. A release-only row survives until every already-issued
    /// application retain settles. Returns the number invalidated.
    pub fn invalidatePeer(self: *Registry, peer_handle: engine.PeerHandle) usize {
        const head = self.peer_heads.fetchRemove(peer_handle) orelse return 0;
        var next: ?u32 = head.value;
        var count: usize = 0;
        while (next) |index| {
            const slot = &self.slots.items[index];
            const entry = &slot.state.live;
            std.debug.assert(entry.target.peerHandle().? == peer_handle);
            next = entry.peer_next;
            std.debug.assert(self.by_target.remove(entry.target));
            slot.state = .retired;
            count += 1;
        }
        return count;
    }

    pub fn liveCount(self: *const Registry) usize {
        return self.by_target.count();
    }

    fn reserveRow(self: *Registry, allocator: std.mem.Allocator) Error!void {
        try self.by_target.ensureUnusedCapacity(allocator, 1);
        try self.by_id.ensureUnusedCapacity(allocator, 1);
        if (self.free_head == null) {
            if (self.slots.items.len > std.math.maxInt(u32)) return error.CapabilitySpaceExhausted;
            try self.slots.ensureUnusedCapacity(allocator, 1);
        }
    }

    fn acquireSlotAssumeCapacity(self: *Registry) u32 {
        if (self.free_head) |index| {
            self.free_head = self.slots.items[index].state.free;
            return index;
        }
        const index: u32 = @intCast(self.slots.items.len);
        self.slots.appendAssumeCapacity(undefined);
        return index;
    }

    fn unlink(self: *Registry, entry: Entry) Target {
        std.debug.assert(self.by_target.remove(entry.target));
        if (entry.target.peerHandle()) |peer_handle| {
            if (entry.peer_prev) |prev| {
                self.liveEntryAt(prev).peer_next = entry.peer_next;
            } else if (entry.peer_next) |next| {
                self.peer_heads.putAssumeCapacity(peer_handle, next);
            } else {
                std.debug.assert(self.peer_heads.remove(peer_handle));
            }
            if (entry.peer_next) |next| self.liveEntryAt(next).peer_prev = entry.peer_prev;
        }

        return entry.target;
    }

    fn liveEntryAt(self: *Registry, index: u32) *Entry {
        return switch (self.slots.items[index].state) {
            .live => |*entry| entry,
            else => unreachable,
        };
    }

    pub fn refFromRaw(self: *const Registry, raw: u64) Ref {
        return .{ .registry = self, .id = @fromBackingInt(@intCast(raw)) };
    }

    fn lookup(self: *const Registry, ref: Ref) ?IdMap.Entry {
        if (ref.registry != self) return null;
        return self.by_id.getEntry(ref.id);
    }

    fn nextId(self: *Registry) error{CapabilitySpaceExhausted}!CapabilityId {
        if (self.id_issuer) |issuer| {
            var attempts: u8 = 0;
            while (attempts < 16) : (attempts += 1) {
                const raw = try issuer.next(issuer.ctx);
                if (raw == 0) continue;
                const id: CapabilityId = @fromBackingInt(@intCast(raw));
                // A truncated opaque token may collide; retry before
                // publication instead of replacing live authority. The bound
                // also keeps a broken custom issuer from hanging the Host.
                if (!self.by_id.contains(id)) return id;
            }
            return error.CapabilitySpaceExhausted;
        }
        const raw = local: {
            if (self.next_local_id == ref_end) return error.CapabilitySpaceExhausted;
            const current = self.next_local_id;
            self.next_local_id += 1;
            break :local current;
        };
        if (raw == 0) return error.CapabilitySpaceExhausted;
        return @fromBackingInt(@intCast(raw));
    }
};
