//! One memory limit for an owner that allocates on one thread.
//!
//! `MemoryLimit` joins a `pressure.Limiter` to the allocator it counts. Every
//! byte that allocator hands out is a kept byte, so the count is what is
//! really allocated. An allocation that would pass the hard limit fails with
//! the allocator's ordinary out-of-memory answer, and the work that asked is
//! the work that fails.
//!
//! The owner asks before it takes new work with `reserve`. The bytes it is
//! granted are counted at once and the allocations that follow draw them
//! down, so no byte is counted twice. Work that needs more than it reserved
//! grows as started work does, up to the hard limit. `settle` gives back what
//! the work did not use.
//!
//! The limit and its allocator belong to one thread. The child allocator is
//! used for nothing the limit does not count.

const std = @import("std");
const pressure = @import("pressure.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const MemoryLimit = struct {
    limiter: pressure.Limiter,
    child: Allocator,
    /// Bytes counted for new work that no allocation has drawn yet.
    reserved: u64 = 0,

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// A limit with nothing allocated. `marks` come from
    /// `pressure.Marks.init`. Memory has no work that removes data and no
    /// collection, so its marks usually end with the hard limit three times.
    pub fn init(child: Allocator, marks: pressure.Marks) MemoryLimit {
        return .{ .limiter = .init(marks), .child = child };
    }

    /// The allocator this limit counts. It stays valid while the limit stays
    /// at this address.
    pub fn allocator(self: *MemoryLimit) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Whether `candidate` is this limit's allocator.
    pub fn counts(self: *const MemoryLimit, candidate: Allocator) bool {
        return candidate.ptr == @as(*const anyopaque, self) and candidate.vtable == &vtable;
    }

    /// Bytes allocated now.
    pub fn allocated(self: *const MemoryLimit) u64 {
        return self.limiter.kept - self.reserved;
    }

    /// Count `bytes` for new work before it starts, or return the limiter's
    /// refusal with nothing counted. The owner calls `settle` when that work
    /// returns.
    pub fn reserve(self: *MemoryLimit, bytes: u64) pressure.Answer {
        const answer = self.limiter.admit(.new, bytes);
        if (answer == .yes) self.reserved += bytes;
        return answer;
    }

    /// Give back the reserved bytes no allocation drew.
    pub fn settle(self: *MemoryLimit) void {
        self.limiter.release(self.reserved);
        self.reserved = 0;
    }

    /// Count `bytes` of an allocation: from the reservation first, then as
    /// growth of started work. False counts nothing.
    fn take(self: *MemoryLimit, bytes: usize) bool {
        const drawn = @min(self.reserved, bytes);
        const growth = bytes - drawn;
        if (growth != 0 and self.limiter.admit(.grow, growth) != .yes) return false;
        self.reserved -= drawn;
        return true;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
        const self: *MemoryLimit = @ptrCast(@alignCast(context));
        if (!self.take(len)) return null;
        const memory = self.child.rawAlloc(len, alignment, return_address) orelse {
            self.limiter.release(len);
            return null;
        };
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) bool {
        const self: *MemoryLimit = @ptrCast(@alignCast(context));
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
        const self: *MemoryLimit = @ptrCast(@alignCast(context));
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
        const self: *MemoryLimit = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, return_address);
        self.limiter.release(memory.len);
    }
};
