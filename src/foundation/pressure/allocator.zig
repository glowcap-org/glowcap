//! One memory limit for an owner that allocates on one thread.
//!
//! `Allocator` joins a `Limiter` to the allocator it counts. Every byte that
//! allocator is asked for is a kept byte. An allocation that would pass the
//! hard limit fails with the allocator's ordinary out-of-memory answer, so
//! the work that asked is the work that fails. From the soft limit the
//! limiter refuses new work, and the owner asks `refusesNew` before it
//! starts any. Work that gives memory back may allocate above the hard
//! limit, up to the limit nothing passes, and the owner marks that work with
//! `beginFreeing` and `endFreeing`.
//!
//! The count is the bytes asked for. A child allocator that rounds a request
//! up to a size class uses more than the count, and memory the owner takes
//! from any other allocator is not counted.
//!
//! The limit and its allocator belong to one thread. A block that must be
//! freed on another thread, or after the limit is gone, leaves the count
//! first (`Allocator.disown`).

const std = @import("std");
const limiter = @import("limiter.zig");

const Alignment = std.mem.Alignment;

pub const Allocator = struct {
    limiter: limiter.Limiter,
    child: std.mem.Allocator,
    /// Whether the work running now gives memory back (`beginFreeing`).
    freeing: bool = false,

    /// A memory limit. New work is refused while `soft` bytes or more are
    /// allocated. Started work allocates up to `hard`, and the room between
    /// the two is what work that started just under the soft limit may still
    /// allocate. Work that gives memory back allocates up to `limit`, which
    /// nothing passes, so started work can never take the room that frees.
    pub const Limits = struct {
        soft: u64,
        hard: u64,
        limit: u64,

        /// Limits no use reaches, for an allocator that only counts.
        pub const none: Limits = .{
            .soft = std.math.maxInt(u64) / 3,
            .hard = std.math.maxInt(u64) / 3 * 2,
            .limit = std.math.maxInt(u64),
        };

        /// Whether these are `none`.
        pub fn isNone(self: Limits) bool {
            return std.meta.eql(self, none);
        }

        /// The marks these limits mean. Memory has no collection, so nothing
        /// sits above `limit`. Nothing an allocator holds takes work to
        /// free, so new work resumes as soon as use is under the soft limit.
        fn marks(self: Limits) error{MarksOutOfOrder}!limiter.Marks {
            if (self.soft == 0) return error.MarksOutOfOrder;
            return .init(self.soft - 1, self.soft, self.hard, self.limit, self.limit);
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
        return .{ .limiter = .init(try limits.marks()), .child = child };
    }

    /// The allocator this limit counts. It stays valid while the limit stays
    /// at this address.
    pub fn allocator(self: *Allocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Whether `other` is this limit's allocator.
    pub fn owns(self: *const Allocator, other: std.mem.Allocator) bool {
        return other.vtable == &vtable and @intFromPtr(other.ptr) == @intFromPtr(self);
    }

    /// Stop counting a block of `bytes` this limit allocated, and return the
    /// allocator that frees it from here on. The block is never freed
    /// through this limit again, so its holder may free it on any thread and
    /// after the limit is gone.
    pub fn disown(self: *Allocator, bytes: usize) std.mem.Allocator {
        self.limiter.release(bytes);
        return self.child;
    }

    /// Bytes allocated now.
    pub fn allocated(self: *const Allocator) u64 {
        return self.limiter.kept;
    }

    /// Whether new work is refused: `soft` bytes or more are allocated.
    pub fn refusesNew(self: *const Allocator) bool {
        return self.limiter.refusing;
    }

    /// Whether this allocator holds `Limits.none`, so it counts and never
    /// refuses.
    pub fn countsOnly(self: *const Allocator) bool {
        return self.limitsNow().isNone();
    }

    /// The limits in force.
    pub fn limitsNow(self: *const Allocator) Limits {
        const marks = self.limiter.marks;
        return .{ .soft = marks.soft, .hard = marks.hard, .limit = marks.remove_limit };
    }

    /// The room between the soft and hard limits.
    pub fn band(self: *const Allocator) u64 {
        return self.limiter.marks.band();
    }

    /// The room above the hard limit that only freeing work may use.
    pub fn freeingRoom(self: *const Allocator) u64 {
        return self.limiter.marks.remove_limit - self.limiter.marks.hard;
    }

    /// Count what is allocated from here to `endFreeing` as work that gives
    /// memory back, which may use the room above the hard limit. The owner
    /// marks only work whose purpose is to free, such as serving a release.
    pub fn beginFreeing(self: *Allocator) void {
        std.debug.assert(!self.freeing);
        self.freeing = true;
    }

    pub fn endFreeing(self: *Allocator) void {
        std.debug.assert(self.freeing);
        self.freeing = false;
    }

    /// Change the limits. A `limit` below what is allocated is refused and
    /// changes nothing.
    pub fn setLimits(self: *Allocator, limits: Limits) error{ MarksOutOfOrder, MarksBelowUse }!void {
        try self.limiter.setMarks(try limits.marks());
    }

    fn take(self: *Allocator, bytes: usize) bool {
        return self.limiter.admit(if (self.freeing) .remove else .grow, bytes) == .yes;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const self: *Allocator = @ptrCast(@alignCast(context));
        if (!self.take(len)) return null;
        return self.child.rawAlloc(len, alignment, return_address) orelse {
            self.limiter.release(len);
            return null;
        };
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) bool {
        const self: *Allocator = @ptrCast(@alignCast(context));
        if (new_len <= memory.len) {
            if (!self.child.rawResize(memory, alignment, new_len, return_address)) return false;
            self.limiter.release(memory.len - new_len);
            return true;
        }
        const growth = new_len - memory.len;
        if (!self.take(growth)) return false;
        if (self.child.rawResize(memory, alignment, new_len, return_address)) return true;
        self.limiter.release(growth);
        return false;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *Allocator = @ptrCast(@alignCast(context));
        if (new_len <= memory.len) {
            const moved = self.child.rawRemap(memory, alignment, new_len, return_address) orelse return null;
            self.limiter.release(memory.len - new_len);
            return moved;
        }
        const growth = new_len - memory.len;
        if (!self.take(growth)) return null;
        return self.child.rawRemap(memory, alignment, new_len, return_address) orelse {
            self.limiter.release(growth);
            return null;
        };
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, return_address: usize) void {
        const self: *Allocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, return_address);
        self.limiter.release(memory.len);
    }
};
