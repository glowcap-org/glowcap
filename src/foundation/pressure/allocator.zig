//! One memory limit for an owner that allocates on one thread.
//!
//! `Allocator` joins a `Limiter` to the allocator it counts. Every byte that
//! allocator is asked for is a kept byte. An allocation that would pass the
//! hard limit fails with the allocator's ordinary out-of-memory answer, so
//! the work that asked is the work that fails. From the soft limit the
//! limiter refuses new work, and the owner asks `refusesNew` before it
//! starts any. Work that gives memory back may allocate above the hard
//! limit, up to the limit nothing passes, and the owner marks that work with
//! `beginFreeing`.
//!
//! What the owner's process pays for the count is the child allocator's to
//! decide, and a child that keeps freed memory where its owner cannot use it
//! again pays far more than the count. `Heap` is the child made for this: it
//! serves one owner, reuses what that owner frees, and returns what it does
//! not need. Over a `Heap` the count is the heap's own cost of each block
//! (`Heap.costOf`), and the heap holds no more than `limit`, so the limits
//! bound what the process pays. New work is refused from the soft limit by the
//! pools the heap has in use (`inUse`), and an allocation the heap has no
//! place for is refused as one the hard limit refuses. Over any other
//! allocator the count is the bytes asked for. Memory the owner takes from any other allocator is not
//! counted.
//!
//! The limit and its allocator belong to one thread. A block that must be
//! freed on another thread, or after the limit is gone, leaves the count
//! first (`Allocator.disown`).

const std = @import("std");
const heap = @import("heap.zig");
const limiter = @import("limiter.zig");

const Alignment = std.mem.Alignment;

pub const Allocator = struct {
    limiter: limiter.Limiter,
    child: std.mem.Allocator,
    /// Whether the work running now gives memory back (`beginFreeing`).
    freeing: bool = false,
    /// The size of the largest allocation the hard limit refused, until one
    /// that large is allocated, the limits change, or the owner forgets it
    /// (`forgetUnmet`). Zero for none.
    unmet: usize = 0,

    /// A memory limit. New work is refused while `soft` bytes or more are
    /// allocated. Started work allocates up to `hard`, and the room between
    /// the two is what work that started just under the soft limit may still
    /// allocate. Work that gives memory back allocates up to `limit`, which
    /// nothing passes, so started work can never take the room that frees.
    pub const Limits = struct {
        soft: u64,
        hard: u64,
        limit: u64,

        /// What an allocator with no limits holds: marks no use reaches.
        const unreached: Limits = .{
            .soft = std.math.maxInt(u64) / 3,
            .hard = std.math.maxInt(u64) / 3 * 2,
            .limit = std.math.maxInt(u64),
        };

        /// The marks these limits mean. Memory has no collection, so nothing
        /// sits above `limit`.
        fn marks(self: Limits) error{MarksOutOfOrder}!limiter.Marks {
            return .init(self.soft, self.hard, self.limit, self.limit);
        }
    };

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// A limit with nothing allocated. A soft limit of zero, one that is not
    /// below the hard limit, or a hard limit above `limit` is refused.
    pub fn init(child: std.mem.Allocator, limits: Limits) error{MarksOutOfOrder}!Allocator {
        const marks = try limits.marks();
        heap.Heap.setCeiling(child, std.math.cast(usize, limits.hard) orelse std.math.maxInt(usize));
        return .{ .limiter = .init(marks), .child = child };
    }

    /// An allocator that counts and refuses nothing, until `setLimits` gives
    /// it limits.
    pub fn counting(child: std.mem.Allocator) Allocator {
        return .{ .limiter = .init(comptime Limits.unreached.marks() catch unreachable), .child = child };
    }

    /// The allocator this limit counts. It stays valid while the limit stays
    /// at this address.
    pub fn allocator(self: *Allocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Stop counting the block `memory` that `held` frees, when `held` is
    /// this limit's allocator, and return the allocator that frees it from
    /// here on. The block is never freed through this limit again, so its
    /// holder may free it once on any thread and after the limit is gone.
    /// Null, with nothing changed, for a block some other allocator holds.
    pub fn disown(self: *Allocator, held: std.mem.Allocator, memory: []u8, alignment: Alignment) ?std.mem.Allocator {
        if (held.vtable != &vtable or @intFromPtr(held.ptr) != @intFromPtr(self)) return null;
        self.limiter.release(self.cost(memory.len, alignment));
        return heap.Heap.lend(self.child, memory);
    }

    /// Bytes allocated now.
    pub fn allocated(self: *const Allocator) u64 {
        return self.limiter.kept;
    }

    /// Whether new work is refused: `soft` bytes or more are in use
    /// (`inUse`), or an allocation was refused, by the hard limit or by a `Heap` with no
    /// place for it under that limit, and has not been made since
    /// (`forgetUnmet`). One allocation can be larger than the room between
    /// the soft and hard limits, as a table that doubles is, and no session
    /// opens while work waits for it.
    pub fn refusesNew(self: *const Allocator) bool {
        return self.inUse() >= self.limiter.marks.soft or self.unmet != 0;
    }

    pub const Refusal = struct {
        /// The same in-use reading that determined the shortage.
        used: u64,
        /// Bytes to get below soft or meet the largest outstanding allocation,
        /// whichever is greater. Placement can still fail after a release.
        bytes: u64,
        /// Started work has no room or a refused allocation still waits.
        hard: bool,
    };

    pub fn refusal(self: *const Allocator) Refusal {
        const used = self.inUse();
        const marks = self.limiter.marks;
        return .{
            .used = used,
            .bytes = @max(self.unmet, if (used >= marks.soft) (used - marks.soft) +| 1 else 0),
            .hard = self.unmet != 0 or used >= marks.hard,
        };
    }

    /// Forget the allocation the hard limit refused. The owner calls
    /// this when no work waits for memory or the work that waited is gone,
    /// so a request nobody will repeat refuses no new work.
    pub fn forgetUnmet(self: *Allocator) void {
        self.unmet = 0;
    }

    /// The bytes held for what is allocated, which the soft limit is
    /// measured against: the pools a child that is a `Heap` has in use, and
    /// the count over any other child.
    pub fn inUse(self: *const Allocator) u64 {
        return @max(self.limiter.kept, heap.Heap.holding(self.child) orelse 0);
    }

    /// Say that use fell for good, as when a session ends, so a child that
    /// is a `Heap` gives back the empty pools it kept for use to rise again.
    pub fn settle(self: *const Allocator) void {
        heap.Heap.settle(self.child);
    }

    /// Whether an allocation of `len` bytes has a place under the limit
    /// now. A child that is a `Heap` can have room in the count and no
    /// block or pool for the allocation.
    pub fn places(self: *const Allocator, len: usize) bool {
        return heap.Heap.places(self.child, len);
    }

    /// Whether an allocation of `first` bytes and then one of `second`
    /// both have a place in the child now (`Heap.placesBoth`). The count is
    /// not asked, and does not move.
    pub fn placesBoth(self: *const Allocator, first: usize, second: usize) bool {
        return heap.Heap.placesBoth(self.child, first, second);
    }

    /// The limits in force, or null for an allocator that only counts.
    pub fn limitsNow(self: *const Allocator) ?Limits {
        const marks = self.limiter.marks;
        const now: Limits = .{ .soft = marks.soft, .hard = marks.hard, .limit = marks.remove_limit };
        return if (std.meta.eql(now, Limits.unreached)) null else now;
    }

    /// A stretch of work that gives memory back (`beginFreeing`).
    pub const Freeing = struct {
        memory: ?*Allocator,

        /// A stretch that marks nothing, for an owner under no pressure.
        pub const none: Freeing = .{ .memory = null };

        pub fn end(self: Freeing) void {
            const memory = self.memory orelse return;
            std.debug.assert(memory.freeing);
            memory.freeing = false;
            memory.holdTo(memory.limiter.marks.hard);
        }
    };

    /// Count what is allocated from here to `Freeing.end` as work that gives
    /// memory back, which may use the room above the hard limit. The owner
    /// marks only work whose purpose is to free, such as serving a release.
    pub fn beginFreeing(self: *Allocator) Freeing {
        std.debug.assert(!self.freeing);
        self.freeing = true;
        self.holdTo(self.limiter.marks.remove_limit);
        return .{ .memory = self };
    }

    /// Change the limits, or remove them with null. A `limit` below what is
    /// allocated, or below what a child that is a `Heap` holds in use, is
    /// refused and changes nothing. New limits forget an allocation the old
    /// ones refused: work that still waits asks again and is judged by them.
    pub fn setLimits(self: *Allocator, limits: ?Limits) error{ MarksOutOfOrder, MarksBelowUse }!void {
        const marks = try (limits orelse Limits.unreached).marks();
        if (self.inUse() > marks.remove_limit) return error.MarksBelowUse;
        try self.limiter.setMarks(marks);
        self.unmet = 0;
        self.holdTo(if (self.freeing) self.limiter.marks.remove_limit else self.limiter.marks.hard);
    }

    /// Hold a child that is a `Heap` to the mark the count is held to now.
    fn holdTo(self: *const Allocator, mark: u64) void {
        heap.Heap.setCeiling(self.child, std.math.cast(usize, mark) orelse std.math.maxInt(usize));
    }

    fn cost(self: *const Allocator, len: usize, alignment: Alignment) usize {
        return heap.Heap.costOf(self.child, len, alignment);
    }

    /// A speculative block could be made alone, but could not stay
    /// beside the work it was reserved for. Returning it must leave the
    /// same demand as refusing its allocation in the first place.
    pub fn refusePlacement(self: *Allocator, len: usize, alignment: Alignment) void {
        if (self.limitsNow() != null) self.refused(self.cost(len, alignment));
    }

    fn refused(self: *Allocator, bytes: usize) void {
        if (!self.freeing) self.unmet = @max(self.unmet, bytes);
    }

    fn take(self: *Allocator, bytes: usize) bool {
        if (self.limiter.admit(if (self.freeing) .remove else .grow, bytes) == .yes) return true;
        self.refused(bytes);
        return false;
    }

    /// A block of `bytes` was made, so a refusal no larger is no longer
    /// unmet. A block that grew counts whole: its owner asks for the whole
    /// block when the growth is refused, and that is the refusal it ends.
    fn met(self: *Allocator, bytes: usize) void {
        if (self.unmet != 0 and bytes >= self.unmet) self.unmet = 0;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const self: *Allocator = @ptrCast(@alignCast(context));
        const bytes = self.cost(len, alignment);
        if (!self.take(bytes)) return null;
        const memory = self.child.rawAlloc(len, alignment, return_address) orelse {
            self.limiter.release(bytes);
            // A heap held to the limit had no place for it, which is the
            // limit's refusal as much as the count's is.
            if (self.limitsNow() != null and heap.Heap.holding(self.child) != null) self.refused(bytes);
            return null;
        };
        self.met(bytes);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) bool {
        return change(.in_place, context, memory, alignment, new_len, return_address) != null;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        return change(.may_move, context, memory, alignment, new_len, return_address);
    }

    // Reserve growth before asking the child. A refusal leaves the old
    // block and its charge intact, including for a refused shrink.
    fn change(comptime mode: enum { in_place, may_move }, context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *Allocator = @ptrCast(@alignCast(context));
        const old = self.cost(memory.len, alignment);
        const new = self.cost(new_len, alignment);
        if (new > old and !self.take(new - old)) return null;
        const result: ?[*]u8 = switch (mode) {
            .in_place => if (self.child.rawResize(memory, alignment, new_len, return_address)) memory.ptr else null,
            .may_move => self.child.rawRemap(memory, alignment, new_len, return_address),
        };
        if (result == null) {
            if (new > old) self.limiter.release(new - old);
        } else if (new > old) {
            self.met(new);
        } else {
            self.limiter.release(old - new);
        }
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        const self: *Allocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, return_address);
        self.limiter.release(self.cost(memory.len, alignment));
    }
};
