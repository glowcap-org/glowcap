//! A heap for one owner on one thread, whose memory use is its owner's to
//! know.
//!
//! `Heap` takes whole pools from a child allocator and serves every
//! allocation from inside them. `held` is every byte the heap has taken from
//! its child and not returned, so it is what the owner's process pays for
//! this heap.
//!
//! A small block comes from a 64 KiB pool. A block that is freed joins its
//! free neighbors, so memory one size gave back serves any other size, and a
//! pool with nothing left in it goes back to the child. A block too large
//! for that has a pool to itself, which goes back the moment the block is
//! freed and grows or shrinks through the child, so a table that doubles
//! leaves no hole behind it. Every pool is 64 KiB or more, a size general
//! allocators take from the operating system and return to it.
//!
//! Small blocks are found and joined in constant time by two-level
//! segregated fit: free blocks are listed by size in classes a bitmap
//! indexes, a block records its size and the block before it, and the
//! search takes the first class that is large enough. Each block costs one
//! 16-byte header.
//!
//! A free or a resize checks what it is given before it changes anything:
//! the block is in a pool this heap owns, is not free or lent, has the
//! length its holder says, and agrees with the blocks on both sides of it. A
//! free list entry and a pool agree with their neighbors before they are
//! unlinked. A heap that fails a check stops the process, because a heap
//! that went on would hand out memory that is still in use. A caller that
//! frees a block twice, or with the wrong length, stops it the same way.
//!
//! The heap has no lock. Its owner allocates and frees on one thread. A
//! block that must be freed on another thread, or after the owner is done,
//! is lent first (`Heap.lend`): its holder's free puts it on a list the
//! owner takes back, and the heap's memory lasts until the owner is done and
//! every lent block is freed. The child allocator is called on whichever
//! thread frees last, so it must allow any thread.

const builtin = @import("builtin");
const std = @import("std");

const Alignment = std.mem.Alignment;

/// The alignment every block has, and the unit of every block size.
const unit: usize = 16;
/// The alignment of a pool of small blocks, and with `child_slack` its size.
pub const pool_unit: usize = 64 * 1024;
/// The wasm allocator keeps a word of its own in each allocation and rounds
/// the sum up to whole 64 KiB pages, so a pool asks for one unit less there
/// and fills its pages.
const child_slack: usize = if (builtin.target.cpu.arch.isWasm()) unit else 0;
/// The size of a pool of small blocks, and the least pool.
const pool_len: usize = pool_unit - child_slack;
/// The multiple a large block's pool is a size of.
const large_unit: usize = 4096;
/// Sizes below this have one class for each `unit`.
const linear_limit: usize = 512;
const second_level_bits = 5;
const second_level_count = 1 << second_level_bits;
const first_level_shift: comptime_int = std.math.log2(linear_limit) - 1;
/// The largest small block: a pool less its own header, its first block's
/// header and the header of the block that ends it.
const largest_small: usize = pool_len - Pool.header - 2 * Block.header;
const first_level_count: comptime_int = std.math.log2(largest_small) - first_level_shift + 1;

fn corrupt() noreturn {
    @branchHint(.cold);
    @panic("glowcap heap: a block or free list is corrupted");
}

const Block = extern struct {
    /// The block before this one in its pool, or null for the pool's first.
    /// A large block holds its pool here. Its alignment makes the header
    /// one `unit` on every target.
    before: ?*Block align(unit),
    /// The bytes after this header, with `free_bit` set while they are free,
    /// `large_bit` set for a block with a pool to itself and `lent_bit` set
    /// while the block is lent. The block that ends a pool has none and is
    /// never free.
    tagged_size: usize,

    const free_bit: usize = 1;
    const large_bit: usize = 2;
    const lent_bit: usize = 4;
    const flags: usize = free_bit | large_bit | lent_bit;
    const header: usize = @sizeOf(Block);
    /// The least block that can stand alone: a header and its free links.
    const least: usize = header + @sizeOf(Links);

    const Links = extern struct { next: ?*Block, prev: ?*Block };

    fn size(self: *const Block) usize {
        return self.tagged_size & ~flags;
    }

    fn isFree(self: *const Block) bool {
        return self.tagged_size & free_bit != 0;
    }

    fn isLarge(self: *const Block) bool {
        return self.tagged_size & large_bit != 0;
    }

    fn bytes(self: *Block) [*]align(unit) u8 {
        return @ptrFromInt(@intFromPtr(self) + header);
    }

    fn from(memory: [*]u8) *Block {
        return @ptrFromInt(@intFromPtr(memory) - header);
    }

    fn after(self: *Block) *Block {
        return @ptrFromInt(@intFromPtr(self) + header + self.size());
    }

    fn links(self: *Block) *Links {
        return @ptrCast(self.bytes());
    }
};

const Pool = extern struct {
    next: ?*Pool align(unit),
    prev: ?*Pool,
    len: usize,
    /// Says which heap owns this pool (`Heap.tagOf`).
    tag: usize,
    /// The alignment the child allocated this pool at.
    alignment: usize,
    reserved: usize = 0,

    const header: usize = @sizeOf(Pool);

    fn first(self: *Pool) *Block {
        return @ptrFromInt(@intFromPtr(self) + header);
    }

    fn memory(self: *Pool) []u8 {
        return @as([*]u8, @ptrCast(self))[0..self.len];
    }
};

comptime {
    std.debug.assert(Block.header == unit);
    std.debug.assert(Pool.header % unit == 0);
    std.debug.assert(first_level_count <= 32);
}

const Class = struct { first: u6, second: u5 };

pub const Heap = struct {
    child: std.mem.Allocator,
    /// Bytes taken from `child` and not returned.
    held: usize = 0,
    /// Mixed into each pool's tag, so a pool of another heap, or memory that
    /// is no pool, is not taken for one of this heap's.
    key: usize,
    pools: ?*Pool = null,
    /// One empty pool of small blocks, kept so that a heap whose use moves
    /// across a pool's edge does not take and return a pool each time.
    spare: ?*Pool = null,
    first_level: u32 = 0,
    second_level: [first_level_count]u32 = @splat(0),
    lists: [first_level_count][second_level_count]?*Block = @splat(@splat(null)),
    /// What other threads write, on a cache line the owner's fields are not
    /// on, so a holder's free does not slow the owner's next call.
    shared: Shared align(std.atomic.cache_line) = .{},

    const Shared = struct {
        /// Lent blocks their holders freed, until the owner takes them back.
        returned: std.atomic.Value(?*Block) = .init(null),
        /// Lent blocks not yet freed, plus one while the owner is not done.
        holders: std.atomic.Value(usize) = .init(1),
        rest_of_line: [std.atomic.cache_line - 2 * @sizeOf(usize)]u8 = undefined,
    };

    const lent_vtable: std.mem.Allocator.VTable = .{
        .alloc = std.mem.Allocator.noAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = freeLent,
    };

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// A heap with nothing allocated. The heap itself is allocated from
    /// `child`, so that it can outlast its owner while a block is lent.
    pub fn create(child: std.mem.Allocator) error{OutOfMemory}!*Heap {
        const self = try child.create(Heap);
        const address: u64 = @intFromPtr(self);
        self.* = .{ .child = child, .key = @truncate(address *% 0x9e37_79b9_7f4a_7c15) };
        return self;
    }

    /// The owner is done. No block but a lent one is usable afterwards. The
    /// pools go back to the child now, or when the last lent block is freed.
    pub fn destroy(self: *Heap) void {
        if (self.shared.holders.fetchSub(1, .acq_rel) == 1) self.finish();
    }

    fn finish(self: *Heap) void {
        var pool = self.pools;
        while (pool) |held_pool| {
            pool = held_pool.next;
            self.returnPool(held_pool);
        }
        if (self.spare) |spare| self.returnPool(spare);
        self.child.destroy(self);
    }

    /// The allocator that serves from this heap, for its owner's thread.
    pub fn allocator(self: *Heap) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Lend the block `memory` that `held` allocated, when `held` is a
    /// heap's allocator, and return the allocator that frees it from here
    /// on. Its holder frees it once, on any thread, and may do so after the
    /// owner is done. Any other allocator is returned as it is.
    pub fn lend(held: std.mem.Allocator, memory: []u8) std.mem.Allocator {
        if (held.vtable != &vtable) return held;
        const self: *Heap = @ptrCast(@alignCast(held.ptr));
        if (!self.owns(memory)) corrupt();
        Block.from(memory.ptr).tagged_size |= Block.lent_bit;
        _ = self.shared.holders.fetchAdd(1, .monotonic);
        return .{ .ptr = self, .vtable = &lent_vtable };
    }

    fn freeLent(context: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const self: *Heap = @ptrCast(@alignCast(context));
        const block = Block.from(memory.ptr);
        // Only the first free of a lent block finds the bit, so a second
        // one cannot count the heap's holders down twice.
        const tagged = @atomicRmw(usize, &block.tagged_size, .And, ~Block.lent_bit, .acq_rel);
        if (tagged & (Block.lent_bit | Block.free_bit) != Block.lent_bit) corrupt();
        if (tagged & Block.large_bit == 0 and !holds(tagged & ~Block.flags, memory.len)) corrupt();
        var head = self.shared.returned.load(.monotonic);
        while (true) {
            block.links().next = head;
            head = self.shared.returned.cmpxchgWeak(head, block, .release, .monotonic) orelse break;
        }
        if (self.shared.holders.fetchSub(1, .acq_rel) == 1) self.finish();
    }

    /// Free the lent blocks their holders have freed.
    fn takeBack(self: *Heap) void {
        @branchHint(.unlikely);
        var block = self.shared.returned.swap(null, .acquire);
        while (block) |returned_block| {
            block = returned_block.links().next;
            self.freeBlock(returned_block, null);
        }
    }

    /// Return what the heap holds and does not use to the child, for an
    /// owner that is short of memory: lent blocks their holders have freed,
    /// and the spare pool.
    pub fn trim(self: *Heap) void {
        if (self.shared.returned.load(.monotonic) != null) self.takeBack();
        const spare = self.spare orelse return;
        self.spare = null;
        self.returnPool(spare);
    }

    /// Whether `memory` is a block this heap would free: one of its own,
    /// in use and not lent, of that length, that agrees with what is around
    /// it. These are the checks a free makes.
    pub fn owns(self: *const Heap, memory: []u8) bool {
        const block = Block.from(memory.ptr);
        return if (block.isLarge()) self.largePool(block, memory.len) != null else self.smallPool(block, memory.len) != null;
    }

    /// Whether every pool's blocks agree with each other and with the free
    /// lists. It walks the whole heap, for a test or a diagnosis.
    pub fn intact(self: *Heap) bool {
        var listed: usize = 0;
        for (self.lists, 0..) |row, first| for (row, 0..) |head, second| {
            var prev: ?*Block = null;
            var block = head;
            while (block) |free_block| : (block = free_block.links().next) {
                const class = classOf(free_block.size());
                if (!free_block.isFree() or free_block.links().prev != prev) return false;
                if (class.first != first or class.second != second) return false;
                prev = free_block;
                listed += 1;
            }
            const marked = self.second_level[first] & (@as(u32, 1) << @intCast(second)) != 0;
            if (marked != (head != null)) return false;
        };
        var free_blocks: usize = 0;
        var pool = self.pools;
        while (pool) |held_pool| : (pool = held_pool.next) {
            if (held_pool.tag != self.tagOf(held_pool)) return false;
            if (held_pool.alignment != pool_unit or held_pool.len != pool_len) continue;
            var before: ?*Block = null;
            var block = held_pool.first();
            while (block.size() != 0) : (block = block.after()) {
                if (block.before != before or block.isLarge()) return false;
                if (block.isFree()) {
                    if (before) |earlier| if (earlier.isFree()) return false;
                    free_blocks += 1;
                }
                before = block;
            }
            if (block.before != before or @intFromPtr(block) + Block.header != @intFromPtr(held_pool) + pool_len) return false;
        }
        return free_blocks == listed;
    }

    fn tagOf(self: *const Heap, pool: *const Pool) usize {
        return self.key ^ @intFromPtr(pool);
    }

    fn classOf(size: usize) Class {
        if (size < linear_limit) return .{ .first = 0, .second = @intCast(size / unit) };
        const top = std.math.log2_int(usize, size);
        return .{
            .first = @as(u6, top) - first_level_shift,
            .second = @intCast((size >> (top - second_level_bits)) ^ second_level_count),
        };
    }

    /// The least size whose class holds only blocks of `size` or more.
    fn searchSize(size: usize) usize {
        if (size < linear_limit) return size;
        const top = std.math.log2_int(usize, size);
        return size + (@as(usize, 1) << (top - second_level_bits)) - 1;
    }

    fn insert(self: *Heap, block: *Block) void {
        const class = classOf(block.size());
        const head = &self.lists[class.first][class.second];
        block.tagged_size |= Block.free_bit;
        block.links().* = .{ .next = head.*, .prev = null };
        if (head.*) |next| next.links().prev = block;
        head.* = block;
        self.first_level |= @as(u32, 1) << @intCast(class.first);
        self.second_level[class.first] |= @as(u32, 1) << class.second;
    }

    fn remove(self: *Heap, block: *Block) void {
        const class = classOf(block.size());
        if (!block.isFree() or class.first >= first_level_count) corrupt();
        if (block.after().before != block) corrupt();
        const links = block.links().*;
        if (links.next) |next| {
            if (next.links().prev != block) corrupt();
            next.links().prev = links.prev;
        }
        if (links.prev) |prev| {
            if (prev.links().next != block) corrupt();
            prev.links().next = links.next;
        } else {
            if (self.lists[class.first][class.second] != block) corrupt();
            self.lists[class.first][class.second] = links.next;
            if (links.next == null) {
                self.second_level[class.first] &= ~(@as(u32, 1) << class.second);
                if (self.second_level[class.first] == 0) self.first_level &= ~(@as(u32, 1) << @intCast(class.first));
            }
        }
        block.tagged_size &= ~Block.free_bit;
    }

    /// Take a free block of `size` bytes or more out of the lists. `size`
    /// is no more than `largest_small` after `searchSize`.
    fn take(self: *Heap, size: usize) ?*Block {
        const class = classOf(searchSize(size));
        var first: usize = class.first;
        var seconds = self.second_level[first] & (~@as(u32, 0) << class.second);
        if (seconds == 0) {
            const firsts = @as(u64, self.first_level) & (~@as(u64, 0) << @intCast(first + 1));
            if (firsts == 0) return null;
            first = @ctz(firsts);
            seconds = self.second_level[first];
        }
        const block = self.lists[first][@ctz(seconds)] orelse corrupt();
        if (block.size() < size) corrupt();
        self.remove(block);
        return block;
    }

    /// Cut `block` to `size` bytes and return what is left as a block of
    /// its own, when what is left can stand alone.
    fn cut(block: *Block, size: usize) ?*Block {
        const left = block.size() - size;
        if (left < Block.least) return null;
        block.tagged_size = size;
        const rest = block.after();
        rest.* = .{ .before = block, .tagged_size = left - Block.header };
        rest.after().before = rest;
        return rest;
    }

    /// Whether a block of `size` bytes is what an allocation of `len` bytes
    /// was given: the bytes asked for, and less than a block more.
    fn holds(size: usize, len: usize) bool {
        const asked = sizeFor(len) orelse return false;
        return size >= asked and size - asked < Block.least;
    }

    /// Free a small block, joined to its free neighbors. A pool left with
    /// one free block goes back to the child.
    fn release(self: *Heap, block_in: *Block) void {
        var block = block_in;
        const next = block.after();
        if (next.isFree()) {
            self.remove(next);
            block.tagged_size = block.size() + Block.header + next.size();
            block.after().before = block;
        }
        if (block.before) |before| if (before.isFree()) {
            self.remove(before);
            before.tagged_size = before.size() + Block.header + block.size();
            before.after().before = before;
            block = before;
        };
        if (block.before == null and block.size() == largest_small) {
            const pool: *Pool = @ptrFromInt(@intFromPtr(block) - Pool.header);
            return self.retire(pool);
        }
        self.insert(block);
    }

    /// Free a block its holder gave back, of `len` bytes when the holder
    /// said, after the checks `smallPool` and `largePool` make.
    fn freeBlock(self: *Heap, block: *Block, len: ?usize) void {
        if (block.isLarge()) return self.returnPool(self.unlink(self.largePool(block, len) orelse corrupt()));
        _ = self.smallPool(block, len) orelse corrupt();
        self.release(block);
    }

    /// The pool of a small block in use, or null when the block is not one
    /// this heap would free: its pool is not this heap's, it is free or
    /// lent, it is not `len` bytes, or it disagrees with a block beside it.
    fn smallPool(self: *const Heap, block: *Block, len: ?usize) ?*Pool {
        const pool: *Pool = @ptrFromInt(@intFromPtr(block) & ~(pool_unit - 1));
        if (pool.tag != self.tagOf(pool)) return null;
        const size = block.tagged_size;
        if (size & Block.flags != 0 or size > largest_small) return null;
        if (len) |said| if (!holds(size, said)) return null;
        const first = @intFromPtr(pool.first());
        if (@intFromPtr(block) < first or @intFromPtr(block) + Block.header + size >= @intFromPtr(pool) + pool_len) return null;
        if (block.after().before != block) return null;
        const before = block.before orelse return if (@intFromPtr(block) == first) pool else null;
        if (@intFromPtr(before) < first or @intFromPtr(before) >= @intFromPtr(block) or before.after() != block) return null;
        return pool;
    }

    /// The pool a large block in use has to itself, or null when the block
    /// is not one this heap would free: the pool is not this heap's or not
    /// in its list, the block is lent, or the pool is not the size a block
    /// of `len` bytes has.
    fn largePool(self: *const Heap, block: *Block, len: ?usize) ?*Pool {
        if (block.tagged_size & Block.flags != Block.large_bit) return null;
        const pool: *Pool = @ptrCast(block.before orelse return null);
        if (pool.tag != self.tagOf(pool) or !self.listsPool(pool)) return null;
        const offset = @intFromPtr(block) + Block.header -% @intFromPtr(pool);
        if (offset +% block.size() != pool.len) return null;
        if (len) |said| if (largeLen(offset, sizeFor(said) orelse return null) != pool.len) return null;
        return pool;
    }

    /// Whether the pools on both sides of `pool` in the list name it.
    fn listsPool(self: *const Heap, pool: *const Pool) bool {
        if (pool.next) |next| if (next.prev != pool) return false;
        return if (pool.prev) |prev| prev.next == pool else self.pools == pool;
    }

    fn link(self: *Heap, pool: *Pool) void {
        pool.tag = self.tagOf(pool);
        pool.prev = null;
        pool.next = self.pools;
        if (self.pools) |next| next.prev = pool;
        self.pools = pool;
    }

    fn unlink(self: *Heap, pool: *Pool) *Pool {
        if (!self.listsPool(pool)) corrupt();
        if (pool.prev) |prev| prev.next = pool.next else self.pools = pool.next;
        if (pool.next) |next| next.prev = pool.prev;
        return pool;
    }

    /// Take a pool of small blocks and list its one free block.
    fn grow(self: *Heap) bool {
        const pool: *Pool = self.spare orelse taken: {
            const memory = self.child.rawAlloc(pool_len, .fromByteUnits(pool_unit), @returnAddress()) orelse return false;
            self.held += pool_len;
            const pool: *Pool = @ptrCast(@alignCast(memory));
            pool.* = .{ .next = null, .prev = null, .len = pool_len, .tag = 0, .alignment = pool_unit };
            break :taken pool;
        };
        self.spare = null;
        self.link(pool);
        const block = pool.first();
        block.* = .{ .before = null, .tagged_size = largest_small };
        block.after().* = .{ .before = block, .tagged_size = 0 };
        self.insert(block);
        return true;
    }

    /// Take an empty pool out of use. The spare has no tag, so a block of
    /// it that is freed again is not taken for one in use.
    fn retire(self: *Heap, pool: *Pool) void {
        _ = self.unlink(pool);
        if (self.spare == null) {
            pool.tag = 0;
            self.spare = pool;
            return;
        }
        self.returnPool(pool);
    }

    fn returnPool(self: *Heap, pool: *Pool) void {
        const memory = pool.memory();
        const alignment: Alignment = .fromByteUnits(pool.alignment);
        pool.tag = 0;
        self.held -= memory.len;
        self.child.rawFree(memory, alignment, @returnAddress());
    }

    /// Where a large block's bytes start in its pool.
    fn largeOffset(alignment: usize) usize {
        return std.mem.alignForward(usize, Pool.header + Block.header, alignment);
    }

    /// The pool size that holds a large block of `size` bytes at `offset`.
    fn largeLen(offset: usize, size: usize) ?usize {
        const need = std.math.add(usize, offset, size + child_slack + (large_unit - 1)) catch return null;
        return @max(pool_unit, std.mem.alignBackward(usize, need, large_unit)) - child_slack;
    }

    fn allocLarge(self: *Heap, size: usize, aligned_to: usize) ?[*]u8 {
        const alignment = @max(unit, aligned_to);
        const offset = largeOffset(alignment);
        const len = largeLen(offset, size) orelse return null;
        const memory = self.child.rawAlloc(len, .fromByteUnits(alignment), @returnAddress()) orelse return null;
        self.held += len;
        const pool: *Pool = @ptrCast(@alignCast(memory));
        pool.* = .{ .next = null, .prev = null, .len = len, .tag = 0, .alignment = alignment };
        self.link(pool);
        return placeLarge(pool, offset);
    }

    /// Write the header of the one block in a large pool.
    fn placeLarge(pool: *Pool, offset: usize) [*]u8 {
        const block: *Block = @ptrFromInt(@intFromPtr(pool) + offset - Block.header);
        block.* = .{ .before = @ptrCast(pool), .tagged_size = (pool.len - offset) | Block.large_bit };
        return block.bytes();
    }

    /// Resize a large block's pool through the child, in place or, when
    /// `may_move`, wherever the child puts it. Null when the block must be
    /// allocated again: the child refused, or the block is now small.
    fn resizeLarge(self: *Heap, block: *Block, held: usize, size: usize, may_move: bool) ?[*]u8 {
        const pool = self.largePool(block, held) orelse corrupt();
        if (searchSize(size) <= largest_small) return null;
        const offset = @intFromPtr(block) + Block.header - @intFromPtr(pool);
        const len = largeLen(offset, size) orelse return null;
        if (len == pool.len) return block.bytes();
        const old = pool.memory();
        const alignment: Alignment = .fromByteUnits(pool.alignment);
        const moved: *Pool = if (may_move)
            @ptrCast(@alignCast(self.child.rawRemap(old, alignment, len, @returnAddress()) orelse return null))
        else if (self.child.rawResize(old, alignment, len, @returnAddress())) pool else return null;
        self.held = self.held - old.len + len;
        moved.len = len;
        moved.tag = self.tagOf(moved);
        if (moved.prev) |prev| prev.next = moved else self.pools = moved;
        if (moved.next) |next| next.prev = moved;
        return placeLarge(moved, offset);
    }

    fn sizeFor(len: usize) ?usize {
        if (len > std.math.maxInt(usize) / 4) return null;
        return @max(unit, std.mem.alignForward(usize, len, unit));
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const self: *Heap = @ptrCast(@alignCast(context));
        if (self.shared.returned.load(.monotonic) != null) self.takeBack();
        const size = sizeFor(len) orelse return null;
        const aligned_to = alignment.toByteUnits();
        // An aligned block is cut out of one large enough to hold it at any
        // offset, with room before it for the free block that is cut off.
        const reach = if (aligned_to <= unit) size else std.math.add(usize, size, aligned_to + Block.least) catch return null;
        if (searchSize(reach) > largest_small) return self.allocLarge(size, aligned_to);
        var block = self.take(reach) orelse found: {
            if (!self.grow()) return null;
            break :found self.take(reach) orelse corrupt();
        };
        if (aligned_to > unit) {
            const start = @intFromPtr(block.bytes());
            var aligned = std.mem.alignForward(usize, start, aligned_to);
            if (aligned != start and aligned - start < Block.least) aligned += aligned_to;
            if (aligned != start) {
                const lead = block;
                const whole = lead.size();
                block = @ptrFromInt(aligned - Block.header);
                lead.tagged_size = aligned - start - Block.header;
                block.* = .{ .before = lead, .tagged_size = whole - (aligned - start) };
                block.after().before = block;
                self.insert(lead);
            }
        }
        // The block after a block the lists gave is in use, so what is cut
        // off has no neighbor to join.
        if (cut(block, size)) |rest| self.insert(rest);
        return block.bytes();
    }

    fn resize(context: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const self: *Heap = @ptrCast(@alignCast(context));
        const size = sizeFor(new_len) orelse return false;
        const block = Block.from(memory.ptr);
        if (block.isLarge()) return self.resizeLarge(block, memory.len, size, false) != null;
        _ = self.smallPool(block, memory.len) orelse corrupt();
        if (searchSize(size) > largest_small) return false;
        if (size > block.size()) {
            const next = block.after();
            if (!next.isFree() or block.size() + Block.header + next.size() < size) return false;
            self.remove(next);
            block.tagged_size = block.size() + Block.header + next.size();
            block.after().before = block;
        }
        if (cut(block, size)) |rest| self.release(rest);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *Heap = @ptrCast(@alignCast(context));
        const block = Block.from(memory.ptr);
        if (!block.isLarge()) return if (resize(context, memory, alignment, new_len, return_address)) memory.ptr else null;
        return self.resizeLarge(block, memory.len, sizeFor(new_len) orelse return null, true);
    }

    fn free(context: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const self: *Heap = @ptrCast(@alignCast(context));
        if (self.shared.returned.load(.monotonic) != null) self.takeBack();
        self.freeBlock(Block.from(memory.ptr), memory.len);
    }
};
