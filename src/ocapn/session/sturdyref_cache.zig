//! Sturdyref-enliven dedup state for one Session (ADR-0007).
//!
//! Both are optional dedup: a cache miss costs one extra bootstrap-fetch
//! round-trip, never correctness, so the cache evicts its oldest entry on
//! overflow rather than erroring, and the in-flight set only collapses
//! concurrent enlivens of the same swissnum onto one outstanding answer.
//!
//! An entry is a handle to one lifetime of an import row. It carries the
//! generation the row took when an entry first named it, and a lookup hits
//! only while the live row at that position carries the same one. Retiring an
//! import touches no cache state. A stale entry keeps its slot until its
//! swissnum is enlivened again or FIFO eviction reaches it.
//! The row type lives here with the cache transitions. Storage remains on
//! `Session`. These helpers are aliased back into its method index.

const std = @import("std");
const model = @import("model");
const session = @import("mod.zig");

const Session = session.Session;
const SturdyrefCacheEntry = Entry;

/// One resolved sturdyref enlivenment. `swissnum` is owned by the cache row,
/// `far` is stored whole so the far-kind survives cache hits. Two inline row
/// indexes maintain a circular FIFO through dense swap removal: eviction must
/// not rehash every surviving swissnum during a large foreign-graph restore.
/// They are `u32` because the swissnum index counts its rows in `u32`, which
/// leaves room for `generation` in the same six words. Row zero is always
/// oldest. Its older neighbor is newest.
pub const Entry = struct {
    swissnum: []u8,
    far: model.FarRef,
    older: u32,
    newer: u32,
    /// The generation of the import row `far` named when this entry was
    /// written, or zero for the partner's bootstrap object, which has no row.
    generation: u24,
};

/// The cached enlivenment row for `swissnum`, by value, or null on a cache
/// miss (ADR-0007): the import position and the wire-kind, the latter
/// preserved verbatim per ADR-0006. An entry for the partner's bootstrap
/// object always hits. Any other hits only while a live import row at its
/// position carries the entry's generation, so an entry for a retired import,
/// or for an object the partner has since reused the position for, misses.
/// The returned `swissnum` field borrows the cache row. Read the POD fields,
/// do not retain the slice.
pub fn sturdyrefCacheLookup(self: *const Session, swissnum: []const u8) ?SturdyrefCacheEntry {
    const i = findSturdyrefCacheIndex(self, swissnum) orelse return null;
    const entry = self.sturdyref_cache.items[i];
    if (entry.far.import_position.int() == session.bootstrap_position) return entry;
    if (entry.generation == 0) return null;
    if (self.imports.sturdyrefGeneration(entry.far.import_position) != entry.generation) return null;
    return entry;
}

/// Cache a resolved enlivenment for future repeat-enlivens (ADR-0007). Bounded
/// by `SessionLimits.max_sturdyref_cache_entries`. Idempotent on `swissnum`
/// (last-wins overwrite in place, no extra allocation). On overflow it evicts
/// the oldest entry (a miss costs only a refetch). A cap of 0 disables
/// caching. `far` is stored whole so its kind is preserved (ADR-0006). The
/// caller holds `far`'s import, and the bootstrap import needs none.
pub fn cacheSturdyrefEnlivenment(
    self: *Session,
    swissnum: []const u8,
    far: model.FarRef,
) !void {
    if (self.limits.max_sturdyref_cache_entries == 0) return;
    if (findSturdyrefCacheIndex(self, swissnum) != null) return overwrite(self, swissnum, far);
    try reserveCacheRow(self);
    const owned = try self.allocator.dupe(u8, swissnum);
    appendReservedSturdyrefCacheRow(self, owned, far);
}

/// Settle a fulfilled enliven: move the pending row's owned swissnum into the
/// resolved cache (no second dupe) and clear both in-flight indexes. The fresh
/// enliven reservation preallocated every cache row this commit can need, so
/// settlement is infallible and a missing pending row is an engine ownership
/// defect rather than permission to silently skip dedup state. The caller
/// holds `far`'s import, and the bootstrap import needs none.
pub fn settlePendingEnlivenIntoCache(self: *Session, swissnum: []const u8, far: model.FarRef) void {
    const removed = self.pending_enlivens.fetchRemove(swissnum) orelse unreachable;
    std.debug.assert(self.pending_enliven_by_answer.remove(removed.value));
    // Pending map keys are owned `[]u8` stored as `[]const u8`; reclaim mutability
    // for the cache row (sole remaining owner).
    const owned: []u8 = @constCast(removed.key);

    if (self.limits.max_sturdyref_cache_entries == 0) {
        self.allocator.free(owned);
        return;
    }
    if (findSturdyrefCacheIndex(self, owned) != null) {
        overwrite(self, owned, far);
        self.allocator.free(owned);
        return;
    }
    appendReservedSturdyrefCacheRow(self, owned, far);
}

/// The outstanding bootstrap-fetch answer for an in-flight enliven of
/// `swissnum`, or null when none is pending (ADR-0007 in-flight dedup).
pub fn pendingEnlivenAnswer(self: *Session, swissnum: []const u8) ?model.AnswerPosition {
    return self.pending_enlivens.get(swissnum);
}

/// The session-owned swissnum for an in-flight enliven on `answer_position`, or
/// null when none is pending. The slice borrows the pending row. Do not retain
/// it past `finishPendingEnliven` / session teardown.
pub fn pendingEnlivenSwissnum(self: *const Session, answer_position: model.AnswerPosition) ?[]const u8 {
    return self.pending_enliven_by_answer.get(answer_position);
}

/// Record an in-flight enliven so a concurrent enliven for the same
/// `swissnum` collapses onto `answer_position`. Idempotent: a no-op when one is
/// already outstanding. An answer position may identify only one pending row.
/// Rejecting a collision keeps the two indexes one-to-one.
pub fn notePendingEnliven(
    self: *Session,
    swissnum: []const u8,
    answer_position: model.AnswerPosition,
) error{ OutOfMemory, AnswerAlreadyPending }!void {
    if (self.pending_enlivens.contains(swissnum)) return;
    if (self.pending_enliven_by_answer.contains(answer_position))
        return error.AnswerAlreadyPending;
    // Settlement moves this pending row into the cache after the fetch has
    // committed. Reserve both cache structures now, while allocation failure
    // still leaves the caller's enliven operation untouched.
    try reserveCacheRow(self);
    // Own the key before either index can observe it. The errdefers are ordered
    // so a reverse-index failure removes the forward row before freeing the
    // slice both maps compare through.
    const owned = try self.allocator.dupe(u8, swissnum);
    errdefer self.allocator.free(owned);
    const gop = try self.pending_enlivens.getOrPut(self.allocator, owned);
    std.debug.assert(!gop.found_existing); // Session mutation is single-owner.
    errdefer std.debug.assert(self.pending_enlivens.remove(owned));
    gop.value_ptr.* = answer_position;
    // The reverse index borrows the same owned slice; one owner, two lookups.
    try self.pending_enliven_by_answer.put(self.allocator, answer_position, owned);
}

/// Clear the in-flight marker for `swissnum` once its enliven settles. A
/// no-op when none is outstanding.
pub fn finishPendingEnliven(self: *Session, swissnum: []const u8) void {
    if (self.pending_enlivens.fetchRemove(swissnum)) |kv| {
        std.debug.assert(self.pending_enliven_by_answer.remove(kv.value));
        self.allocator.free(kv.key);
    }
}

/// The generation an entry naming `far` records: the import row's own, or the
/// next one issued when no entry has named this row yet. The caller holds that
/// import. The bootstrap import has no row, and its entries record zero.
fn nameImport(self: *Session, far: model.FarRef) u24 {
    if (far.import_position.int() == session.bootstrap_position) return 0;
    const named = self.imports.sturdyrefGeneration(far.import_position);
    if (named != 0) return named;
    if (self.sturdyref_generation == std.math.maxInt(u24)) restartGenerations(self);
    self.sturdyref_generation += 1;
    self.imports.nameForSturdyrefCache(far.import_position, self.sturdyref_generation);
    return self.sturdyref_generation;
}

/// The one walk over the cache and the import rows, run once per 16,777,215
/// first namings on one session: it removes every entry, returns every row to
/// generation zero, and restarts the count, so no earlier entry can match a
/// generation issued after it. The list and index keep their capacity, so
/// reservations promised to pending enlivens still hold.
fn restartGenerations(self: *Session) void {
    for (self.sturdyref_cache.items) |entry| {
        std.debug.assert(self.sturdyref_cache_index.remove(self.bearer_secret, entry.swissnum));
        self.allocator.free(entry.swissnum);
    }
    self.sturdyref_cache.clearRetainingCapacity();
    self.imports.clearSturdyrefGenerations();
    self.sturdyref_generation = 0;
}

/// Point the cached `swissnum` at `far` in place. Naming the import can
/// restart the generations and empty the cache, and then nothing is written:
/// the next enliven misses and refetches.
fn overwrite(self: *Session, swissnum: []const u8, far: model.FarRef) void {
    const generation = nameImport(self, far);
    const entry = findSturdyrefCache(self, swissnum) orelse return;
    entry.far = far;
    entry.generation = generation;
}

/// Reserve one new row without consuming capacity promised to pending replies.
/// Every pending row may settle before another allocation is possible. Reserve
/// their combined demand, bounded by the cache cap. Once full, eviction makes
/// room without growth. Direct cache insertions obey the same reservation.
fn reserveCacheRow(self: *Session) !void {
    const room = self.limits.max_sturdyref_cache_entries - self.sturdyref_cache.items.len;
    const demand = @as(usize, self.pending_enlivens.count()) +| 1;
    const additional = @min(room, demand);
    const index_additional = std.math.cast(u32, additional) orelse return error.OutOfMemory;
    try self.sturdyref_cache.ensureUnusedCapacity(self.allocator, additional);
    try self.sturdyref_cache_index.ensureUnusedCapacity(self.bearer_secret, self.allocator, index_additional);
}

/// Commit a cache row whose list and index capacity were reserved by
/// `reserveCacheRow`, evicting the oldest row of a full cache.
fn appendReservedSturdyrefCacheRow(self: *Session, owned: []u8, far: model.FarRef) void {
    const generation = nameImport(self, far);
    if (self.sturdyref_cache.items.len >= self.limits.max_sturdyref_cache_entries) evictOldest(self);
    const index: u32 = @intCast(self.sturdyref_cache.items.len);
    const newest = if (index == 0) 0 else self.sturdyref_cache.items[0].older;
    if (index != 0) {
        self.sturdyref_cache.items[newest].newer = index;
        self.sturdyref_cache.items[0].older = index;
    }
    self.sturdyref_cache.appendAssumeCapacity(.{
        .swissnum = owned,
        .far = far,
        .older = newest,
        .newer = 0,
        .generation = generation,
    });
    self.sturdyref_cache_index.putAssumeCapacity(self.bearer_secret, owned, index);
}

fn findSturdyrefCache(self: *Session, swissnum: []const u8) ?*SturdyrefCacheEntry {
    const i = findSturdyrefCacheIndex(self, swissnum) orelse return null;
    return &self.sturdyref_cache.items[i];
}

/// O(1) swissnum to row index via the side map kept in sync with the FIFO list.
fn findSturdyrefCacheIndex(self: *const Session, swissnum: []const u8) ?usize {
    return self.sturdyref_cache_index.get(self.bearer_secret, swissnum);
}

/// Remove row zero, the oldest. The last row fills its slot, and the row
/// after the evicted one then moves to zero as the new oldest.
fn evictOldest(self: *Session) void {
    const evicted = self.sturdyref_cache.items[0];
    const last = self.sturdyref_cache.items.len - 1;
    std.debug.assert(self.sturdyref_cache_index.remove(self.bearer_secret, evicted.swissnum));
    self.allocator.free(evicted.swissnum);
    if (last == 0) {
        _ = self.sturdyref_cache.pop();
        return;
    }
    self.sturdyref_cache.items[evicted.older].newer = evicted.newer;
    self.sturdyref_cache.items[evicted.newer].older = evicted.older;
    const removed = self.sturdyref_cache.swapRemove(0);
    std.debug.assert(removed.swissnum.ptr == evicted.swissnum.ptr);
    repairRow(self, 0);
    if (evicted.newer != last) swapRows(self, 0, evicted.newer);
}

/// Repair the one row relocated from the dense list's former last slot.
fn repairRow(self: *Session, index: u32) void {
    const entry = self.sturdyref_cache.items[index];
    // A singleton's neighbors named its former slot before relocation.
    if (self.sturdyref_cache.items.len == 1) {
        self.sturdyref_cache.items[index].older = index;
        self.sturdyref_cache.items[index].newer = index;
    } else {
        self.sturdyref_cache.items[entry.older].newer = index;
        self.sturdyref_cache.items[entry.newer].older = index;
    }
    self.sturdyref_cache_index.getPtr(self.bearer_secret, entry.swissnum).?.* = index;
}

fn swapRows(self: *Session, a: u32, b: u32) void {
    const entries = self.sturdyref_cache.items;
    std.mem.swap(Entry, &entries[a], &entries[b]);
    for ([_]u32{ a, b }) |index| {
        entries[index].older = swapped(entries[index].older, a, b);
        entries[index].newer = swapped(entries[index].newer, a, b);
    }
    repairRow(self, a);
    repairRow(self, b);
}

fn swapped(index: u32, a: u32, b: u32) u32 {
    return if (index == a) b else if (index == b) a else index;
}
