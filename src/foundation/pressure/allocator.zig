//! One memory limit for an owner that allocates on one thread.
//!
//! `Allocator` joins a `Limiter` to the allocator it counts. Every byte that
//! allocator is asked for is a kept byte. An allocation that would pass the
//! hard limit fails with the allocator's ordinary out-of-memory answer, so
//! the work that asked is the work that fails. From the soft limit the
//! limiter refuses new work, and the owner asks `limiter.refusing` before it
//! starts any.
//!
//! The count is the bytes asked for. A child allocator that rounds a request
//! up to a size class uses more than the count, and memory the owner takes
//! from any other allocator is not counted.
//!
//! The limit and its allocator belong to one thread. The child allocator is
//! used for nothing the limit does not count.

const std = @import("std");
const limiter = @import("limiter.zig");

const Alignment = std.mem.Alignment;

pub const Allocator = struct {
    limiter: limiter.Limiter,
    child: std.mem.Allocator,

    /// A memory limit in two numbers. New work is refused while `soft` bytes
    /// or more are allocated, and no allocation passes `hard`. The room
    /// between them is what work that started just under the soft limit may
    /// still allocate.
    pub const Limits = struct {
        soft: u64,
        hard: u64,

        /// The marks these limits mean. Memory has no work that removes
        /// data and no collection, so nothing sits above the hard limit.
        /// Nothing an allocator holds takes work to free, so new work
        /// resumes as soon as use is under the soft limit.
        fn marks(self: Limits) error{MarksOutOfOrder}!limiter.Marks {
            if (self.soft == 0) return error.MarksOutOfOrder;
            return .init(self.soft - 1, self.soft, self.hard, self.hard, self.hard);
        }
    };

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// A limit with nothing allocated. A soft limit of zero or one that is
    /// not below the hard limit is refused.
    pub fn init(child: std.mem.Allocator, limits: Limits) error{MarksOutOfOrder}!Allocator {
        return .{ .limiter = .init(try limits.marks()), .child = child };
    }

    /// The allocator this limit counts. It stays valid while the limit stays
    /// at this address.
    pub fn allocator(self: *Allocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Bytes allocated now.
    pub fn allocated(self: *const Allocator) u64 {
        return self.limiter.kept;
    }

    /// Whether new work is refused: `soft` bytes or more are allocated.
    pub fn refusesNew(self: *const Allocator) bool {
        return self.limiter.refusing;
    }

    /// The room between the soft and hard limits.
    pub fn band(self: *const Allocator) u64 {
        return self.limiter.marks.band();
    }

    /// Change the limits. A hard limit below what is allocated is refused
    /// and changes nothing.
    pub fn setLimits(self: *Allocator, limits: Limits) error{ MarksOutOfOrder, MarksBelowUse }!void {
        try self.limiter.setMarks(try limits.marks());
    }

    fn take(self: *Allocator, bytes: usize) bool {
        return self.limiter.admit(.grow, bytes) == .yes;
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
