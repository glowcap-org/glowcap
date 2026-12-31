//! The layout of a heap's pools and blocks, and the arithmetic of its size
//! classes. `heap.zig` holds the heap that uses them.

const builtin = @import("builtin");
const std = @import("std");

/// The alignment every block has, and the unit of every block size.
pub const unit: usize = 16;
/// The alignment and charge of a pool of small blocks.
pub const pool_unit: usize = 64 * 1024;
/// How the allocator under the heap rounds what a pool asks of it.
pub const Child = enum {
    /// To whole pages of the system.
    pages,
    /// To a power of two of 64 KiB pages, after a word of its own in each
    /// allocation. The wasm allocator does. A pool asks for one unit less
    /// there and fills its pages.
    doubled_pages,

    pub fn slack(self: Child) usize {
        return if (self == .doubled_pages) unit else 0;
    }

    /// The full pages behind a pool. Only the raw allocator sees the
    /// shorter request that leaves room for the child's own header.
    pub fn charge(self: Child, requested: usize) usize {
        return requested + self.slack();
    }

    /// The alignment to ask this child for so that a pool starts at a
    /// multiple of `alignment`, or null when the child places none there.
    /// The wasm allocator starts every pool on a 64 KiB page, and takes an
    /// allocation's alignment for its size when that is the larger, so it
    /// is asked for a unit.
    pub fn alignmentFor(self: Child, alignment: usize) ?usize {
        return switch (self) {
            .pages => alignment,
            .doubled_pages => if (alignment > pool_unit) null else unit,
        };
    }
};
pub const child: Child = if (builtin.target.cpu.arch.isWasm()) .doubled_pages else .pages;
pub const child_slack: usize = child.slack();
/// The size of a pool of small blocks, and the least pool.
pub const pool_len: usize = pool_unit - child_slack;

/// Pool sizes follow the target budget. Only Zig's wasm allocator promises
/// page alignment for a shorter, unit-aligned request. Other allocators on
/// that target, including fixed buffers, need the full alignment.
pub fn poolAlignment(allocator: std.mem.Allocator, alignment: usize) ?std.mem.Alignment {
    const policy: Child = if (builtin.target.cpu.arch.isWasm() and allocator.vtable == std.heap.wasm_allocator.vtable) .doubled_pages else .pages;
    return .fromByteUnits(policy.alignmentFor(alignment) orelse return null);
}

/// Freed blocks below this size are kept unjoined, listed by size.
pub const kept_limit: usize = 4096;
/// Sizes below this have one class for each `unit`.
pub const linear_limit: usize = 512;
pub const second_level_bits = 5;
pub const second_level_count = 1 << second_level_bits;
pub const first_level_shift: comptime_int = std.math.log2(linear_limit) - 1;
/// The largest small block: a pool less its own header, its first block's
/// header and the header of the block that ends it.
pub const largest_small: usize = pool_len - Pool.header - 2 * Block.header;
/// Space occupied by small blocks and their headers in one pool.
pub const pool_room = largest_small + Block.header;
pub const first_level_count: comptime_int = std.math.log2(largest_small) - first_level_shift + 1;

pub fn corrupt() noreturn {
    @branchHint(.cold);
    @panic("glowcap heap: a block or free list is corrupted");
}

/// No narrower than a cache line of any target, so the words a lent block's
/// holder writes share no line with the words the owner writes.
pub const shared_line = 128;

pub const Block = extern struct {
    /// The block before this one in its pool, or null for the pool's first.
    /// A large block holds its pool here. Its alignment makes the header
    /// one `unit` on every target.
    before: ?*Block align(unit),
    /// The bytes after this header, with `free_bit` set while they are free,
    /// `large_bit` set for a block with a pool to itself, `lent_bit` set
    /// while the block is lent and `kept_bit` set while the heap keeps the
    /// freed block for the next allocation of its size. The block that ends
    /// a pool has none and is never free.
    tagged_size: usize,

    pub const free_bit: usize = 1;
    pub const large_bit: usize = 2;
    pub const lent_bit: usize = 4;
    pub const kept_bit: usize = 8;
    pub const flags: usize = free_bit | large_bit | lent_bit | kept_bit;
    pub const header: usize = @sizeOf(Block);
    /// The least block that can stand alone: a header and its free links.
    pub const least: usize = header + @sizeOf(Links);

    pub const Links = extern struct { next: ?*Block, prev: ?*Block };

    /// The size and flags. The heap's owner writes them, but for one bit:
    /// the holder of a lent block sets `free_bit` when it gives the block
    /// back, on its own thread. So the owner reads a block beside one it is
    /// working on through this load, which costs what a plain read does.
    pub fn tagged(self: *const Block) usize {
        return @atomicLoad(usize, &self.tagged_size, .monotonic);
    }

    pub fn size(self: *const Block) usize {
        return self.tagged() & ~flags;
    }

    /// Whether the block is on the free lists. A lent block its holder gave
    /// back is marked free and lent until the owner takes it back.
    pub fn isFree(self: *const Block) bool {
        return self.tagged() & (free_bit | lent_bit) == free_bit;
    }

    pub fn isLarge(self: *const Block) bool {
        return self.tagged() & large_bit != 0;
    }

    /// Small pools are aligned to a whole pool. Large blocks instead
    /// store their pool pointer in the first header word.
    pub fn smallPool(self: *Block) *Pool {
        return @ptrFromInt(@intFromPtr(self) & ~(pool_unit - 1));
    }

    pub fn bytes(self: *Block) [*]align(unit) u8 {
        return @ptrFromInt(@intFromPtr(self) + header);
    }

    pub fn from(memory: [*]u8) *Block {
        return @ptrFromInt(@intFromPtr(memory) - header);
    }

    pub fn after(self: *Block) *Block {
        return @ptrFromInt(@intFromPtr(self) + header + self.size());
    }

    pub fn links(self: *Block) *Links {
        return @ptrCast(self.bytes());
    }
};

pub const Pool = extern struct {
    next: ?*Pool align(unit),
    prev: ?*Pool,
    len: usize,
    /// Says which heap owns this pool (`Heap.tagOf`).
    tag: usize,
    /// The alignment the child allocated this pool at.
    alignment: usize,
    /// The small blocks of this pool in use or lent. A pool with none is
    /// empty, whatever its free and kept blocks look like.
    live: usize = 0,
    /// The next pool in the heap's list of pools that were empty when
    /// listed, while `listed` is set. A pool put back in use stays listed
    /// until the list reaches it.
    empty_next: ?*Pool = null,
    listed: usize = 0,

    pub const header: usize = @sizeOf(Pool);

    pub fn first(self: *Pool) *Block {
        return @ptrFromInt(@intFromPtr(self) + header);
    }

    pub fn memory(self: *Pool) []u8 {
        return @as([*]u8, @ptrCast(self))[0..self.len];
    }
};

comptime {
    std.debug.assert(Block.header == unit);
    std.debug.assert(Pool.header % unit == 0);
    std.debug.assert(first_level_count <= 32);
}

pub const Class = struct { first: u6, second: u5 };

pub fn classOf(size: usize) Class {
    if (size < linear_limit) return .{ .first = 0, .second = @intCast(size / unit) };
    const top = std.math.log2_int(usize, size);
    return .{
        .first = @as(u6, top) - first_level_shift,
        .second = @intCast((size >> (top - second_level_bits)) ^ second_level_count),
    };
}

/// The least size whose class holds only blocks of `size` or more.
pub fn searchSize(size: usize) usize {
    if (size < linear_limit) return size;
    const top = std.math.log2_int(usize, size);
    return size + (@as(usize, 1) << (top - second_level_bits)) - 1;
}

/// The bytes of a pool a free block and its header take when the search is
/// sure to give that block to an allocation of `len` bytes. The search
/// starts from the next class up, so a free block that only just holds the
/// allocation can be passed over.
pub fn sureRoom(len: usize) usize {
    const size = sizeFor(len) orelse return std.math.maxInt(usize);
    return searchSize(size) +| Block.header;
}

/// Whether a block of `size` bytes is what an allocation of `len` bytes
/// was given: the bytes asked for, and less than a block more.
pub fn holds(size: usize, len: usize) bool {
    const asked = sizeFor(len) orelse return false;
    return size >= asked and size - asked < Block.least;
}

/// Where a large block's bytes start in its pool.
pub fn largeOffset(alignment: usize) usize {
    return std.mem.alignForward(usize, Pool.header + Block.header, alignment);
}

/// The request length for a large block. Use `child.charge` for its cost.
pub fn largeLen(offset: usize, size: usize) ?usize {
    return largeLenUnder(child, std.heap.pageSize(), offset, size);
}

/// `largeLen` under a child that rounds as `under` does, to pages of
/// `page` bytes.
pub fn largeLenUnder(under: Child, page: usize, offset: usize, size: usize) ?usize {
    const slack = under.slack();
    const asked = std.math.add(usize, offset, std.math.add(usize, size, slack) catch return null) catch return null;
    // What rounds up below may double what is asked, and must not wrap.
    if (asked > std.math.maxInt(usize) / 4) return null;
    const taken = switch (under) {
        .pages => std.mem.alignForward(usize, @max(pool_unit, asked), page),
        .doubled_pages => pool_unit * std.math.ceilPowerOfTwoAssert(usize, std.math.divCeil(usize, asked, pool_unit) catch unreachable),
    };
    return taken - slack;
}

/// The size to search the free lists for, for a block of `size` bytes at
/// this alignment, or null when the block is too large for a pool of small
/// blocks. An aligned block is cut out of one large enough to hold it at
/// any offset, with room before it for the free block that is cut off.
pub fn smallReach(size: usize, aligned_to: usize) ?usize {
    return smallReachPast(Block.least, size, aligned_to);
}

/// `smallReach` where the least block that stands alone is `least` bytes,
/// which is not a whole number of units on a 32-bit target. The reach is
/// one, as every block is, so the search for it passes over no block of
/// fewer bytes.
pub fn smallReachPast(least: usize, size: usize, aligned_to: usize) ?usize {
    const lead = aligned_to + std.mem.alignForward(usize, least, unit);
    const reach = if (aligned_to <= unit) size else std.math.add(usize, size, lead) catch return null;
    return if (searchSize(reach) > largest_small) null else reach;
}

/// The bytes of a pool a block of `len` bytes at this alignment takes: a
/// small block and its header, or the whole pool of a large one.
pub fn cost(len: usize, alignment: std.mem.Alignment) usize {
    const size = sizeFor(len) orelse return len;
    const aligned_to = alignment.toByteUnits();
    if (smallReach(size, aligned_to) != null) return size + Block.header;
    return child.charge(largeLen(largeOffset(@max(unit, aligned_to)), size) orelse return len);
}

pub fn sizeFor(len: usize) ?usize {
    if (len > std.math.maxInt(usize) / 4) return null;
    return @max(unit, std.mem.alignForward(usize, len, unit));
}
