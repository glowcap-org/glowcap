//! A heap for one owner on one thread, whose memory use is its owner's to
//! know.
//!
//! `Heap` takes whole pools from a child allocator and serves every
//! allocation from inside them. `held` is every byte of pools the heap has
//! taken from its child and not returned, so with the heap's own few
//! kilobytes it is what the owner's process pays for this heap.
//!
//! A small block comes from a 64 KiB pool. A block that is freed joins its
//! free neighbors, so memory one size gave back serves any other size, and a
//! pool with nothing left in it goes back to the child once the heap holds
//! more than its recent peak and `Heap.keep_least`. That peak falls by a
//! pool each `Heap.peak_frees` frees of a small block, so use that rises and falls costs no
//! pool, and use that fell for good gives its pools back as frees go by.
//! An owner that knows use fell for good says so (`Heap.settle`), and
//! `Heap.trim` gives every empty pool back at once. A block too large
//! for that has a pool to itself, which goes back the moment the block is
//! freed and grows or shrinks through the child, so a table that doubles
//! leaves no hole behind it. Every pool is 64 KiB or more, a size general
//! allocators take from the operating system and return to it.
//!
//! A freed block under 4 KiB is kept as it is, and the next allocation of
//! its size takes it without a search. Each pool counts its blocks in use,
//! so a pool whose last block is freed is empty at once, and a kept block
//! holds no pool open. An empty pool keeps its blocks as they are until the
//! heap gives the pool back or needs it for another size. When no free block serves
//! an allocation the heap joins kept blocks to their neighbors, at most
//! `Heap.join_most` before it takes a pool, and all of them before it
//! refuses. So a kept block costs no refusal, and what it can cost is a
//! pool taken early.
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
//! that went on would hand out memory that is still in use. So does a free
//! of a block whose header says it is free, or has another length.
//!
//! The heap has no lock. Its owner allocates and frees on one thread. A
//! block that must be freed on another thread, or after the owner is done,
//! is lent first (`Heap.lend`): its holder's free puts it on a list the
//! owner takes back, and the heap's memory lasts until the owner is done and
//! every lent block is freed. The heap's `Sharing` says how the list is
//! written: the embedder that owns threads supplies one for holders on
//! other threads, and then the child allocator is called on whichever
//! thread frees last, so it must allow any thread.

const std = @import("std");

const Alignment = std.mem.Alignment;

const layout = @import("heap_layout.zig");
const large = @import("heap_large.zig");
const lists = @import("heap_lists.zig");

pub const pool_unit = layout.pool_unit;
pub const cost = layout.cost;
pub const sureRoom = layout.sureRoom;
/// The bytes of small blocks and their headers one pool holds.
pub const pool_room = layout.largest_small + layout.Block.header;
const Block = layout.Block;
const Pool = layout.Pool;
const corrupt = layout.corrupt;
const first_level_count = layout.first_level_count;
const classOf = layout.classOf;
const cut = lists.Free.cut;
const holds = layout.holds;
const largeLen = layout.largeLen;
const largeOffset = layout.largeOffset;
const kept_limit = layout.kept_limit;
const largest_small = layout.largest_small;
const pool_len = layout.pool_len;
const searchSize = layout.searchSize;
const sizeFor = layout.sizeFor;
const unit = layout.unit;

pub const Heap = struct {
    /// The empty pools a heap keeps whatever it has in use.
    pub const keep_least: usize = 16 * pool_unit;
    /// The frees of a small block after which the heap's recent peak falls
    /// by a pool.
    pub const peak_frees: usize = 4096;
    /// The most kept blocks an allocation joins before the heap takes a
    /// pool for it.
    pub const join_most: usize = 256;

    child: std.mem.Allocator,
    /// Bytes taken from `child` and not returned.
    held: usize = 0,
    /// The most the heap may hold. An allocation that needs a pool past it
    /// fails, and one that fits in a pool the heap holds does not.
    ceiling: usize = std.math.maxInt(usize),
    /// Mixed into each pool's tag, so a pool of another heap, or memory that
    /// is no pool, is not taken for one of this heap's.
    key: usize,
    pools: ?*Pool = null,
    /// Pools that were empty when listed, so that a heap whose use rises
    /// and falls does not take and return a pool each time. `empty_bytes`
    /// counts the pools of small blocks with no block in use.
    empties: ?*Pool = null,
    empty_bytes: usize = 0,
    kept: lists.Kept = .{},
    free_blocks: lists.Free = .{},
    /// The most the pools in use held of late. It falls by a pool each
    /// `peak_frees` frees of a small block, so a heap whose use rises and falls keeps its
    /// pools and one whose use fell for good gives them back.
    peak: usize = 0,
    frees: usize = 0,
    /// How the two words below are read and written.
    sharing: Sharing,
    /// What a lent block's holder writes, on a cache line the owner's fields
    /// are not on, so a holder's free does not slow the owner's next call.
    shared: Shared align(layout.shared_line) = .{},

    pub const Sharing = @import("heap_sharing.zig").Sharing;

    const Shared = struct {
        /// Lent blocks their holders freed, until the owner takes them back.
        returned: ?*Block = null,
        /// Lent blocks not yet freed, plus one while the owner is not done.
        holders: usize = 1,
        rest_of_line: [layout.shared_line - 2 * @sizeOf(usize)]u8 = undefined,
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
    /// `sharing` says which threads free the blocks it lends.
    pub fn create(child: std.mem.Allocator, sharing: Sharing) error{OutOfMemory}!*Heap {
        const self = try child.create(Heap);
        const address: u64 = @intFromPtr(self);
        self.* = .{ .child = child, .sharing = sharing, .key = @truncate(address *% 0x9e37_79b9_7f4a_7c15) };
        return self;
    }

    /// The owner is done. No block but a lent one is usable afterwards. The
    /// pools go back to the child now, or when the last lent block is freed.
    pub fn destroy(self: *Heap) void {
        if (self.sharing.sub(&self.shared.holders) == 0) self.finish();
    }

    fn finish(self: *Heap) void {
        var pool = self.pools;
        while (pool) |held_pool| {
            if (held_pool.tag != self.tagOf(held_pool)) corrupt();
            pool = held_pool.next;
            if (held_pool.len == pool_len and held_pool.alignment == pool_unit) self.returnSmall(held_pool) else self.returnPool(held_pool);
        }
        self.child.destroy(self);
    }

    /// The allocator that serves from this heap, for its owner's thread.
    pub fn allocator(self: *Heap) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// The bytes a block of `len` bytes counts as in what `held` holds: its
    /// place in a pool when `held` is a heap's allocator, and `len` for any
    /// other allocator.
    pub fn costOf(held: std.mem.Allocator, len: usize, alignment: Alignment) usize {
        return if (held.vtable == &vtable) layout.cost(len, alignment) else len;
    }

    /// Set the most the heap may hold, when `held` is a heap's allocator.
    /// A heap that holds more gives back what it does not use.
    pub fn setCeiling(held: std.mem.Allocator, ceiling: usize) void {
        if (held.vtable != &vtable) return;
        const self: *Heap = @ptrCast(@alignCast(held.ptr));
        self.ceiling = ceiling;
        self.shed();
    }

    /// Forget the recent peak, when `held` is a heap's allocator. Its owner
    /// says use fell for good, so the heap gives back the empty pools past
    /// `keep_least` now.
    pub fn settle(held: std.mem.Allocator) void {
        if (held.vtable != &vtable) return;
        const self: *Heap = @ptrCast(@alignCast(held.ptr));
        self.takeBack();
        self.peak = self.held - self.empty_bytes;
        self.shed();
    }

    /// The bytes the pools in use hold, when `held` is a heap's allocator.
    /// The owner asks, and lent blocks their holders have freed are taken
    /// back first.
    pub fn holding(held: std.mem.Allocator) ?usize {
        if (held.vtable != &vtable) return null;
        const self: *Heap = @ptrCast(@alignCast(held.ptr));
        self.takeBack();
        return self.held - self.empty_bytes;
    }

    /// Whether an allocation of `len` bytes has a place now: a free block
    /// that holds it, or room under the ceiling for the pool it needs. The
    /// owner asks, and lent blocks their holders have freed are taken back
    /// first, as an allocation takes them. Any other allocator has a place
    /// for everything.
    pub fn places(held: std.mem.Allocator, len: usize) bool {
        if (held.vtable != &vtable) return true;
        const self: *Heap = @ptrCast(@alignCast(held.ptr));
        self.takeBack();
        const size = sizeFor(len) orelse return false;
        if (layout.smallReach(size, unit)) |reach| {
            if (size < kept_limit and self.kept.bins[size / unit] != null) return true;
            if (self.free_blocks.find(reach) != null or self.empty_bytes != 0 or pool_unit <= self.ceiling -| self.held) return true;
            self.join(std.math.maxInt(usize));
            return self.free_blocks.find(reach) != null;
        }
        const pool_bytes = largeLen(largeOffset(unit), size) orelse return false;
        return layout.child.charge(pool_bytes) <= self.ceiling -| (self.held - self.empty_bytes);
    }

    /// Whether an allocation of `first` bytes and then one of `second`
    /// both have a place now. The first is allocated and freed to ask about
    /// the second, so one place is never counted for both.
    pub fn placesBoth(held: std.mem.Allocator, first: usize, second: usize) bool {
        if (held.vtable != &vtable) return true;
        const trial = held.rawAlloc(first, .of(usize), @returnAddress()) orelse return false;
        const self: *Heap = @ptrCast(@alignCast(held.ptr));
        defer self.freeBlock(Block.from(trial), first, .probe);
        return places(held, second);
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
        self.sharing.add(&self.shared.holders);
        return .{ .ptr = self, .vtable = &lent_vtable };
    }

    fn freeLent(context: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const self: *Heap = @ptrCast(@alignCast(context));
        const block = Block.from(memory.ptr);
        const tagged = block.tagged();
        if (tagged & (Block.lent_bit | Block.free_bit) != Block.lent_bit) corrupt();
        if (tagged & Block.large_bit == 0) {
            if (!holds(tagged & ~Block.flags, memory.len)) corrupt();
        } else if (!large.spans(@ptrCast(@alignCast(block.before orelse corrupt())), block, memory.len)) corrupt();
        // The one bit of the header a holder writes marks the block given
        // back. A holder that frees it twice finds the bit set and stops
        // here, before the list or the count of holders is touched.
        if (!self.sharing.claim(&block.tagged_size, Block.free_bit)) corrupt();
        self.sharing.push(&self.shared.returned, block);
        if (self.sharing.sub(&self.shared.holders) == 0) self.finish();
    }

    /// Free the lent blocks their holders have freed.
    fn takeBack(self: *Heap) void {
        var block = self.sharing.take(&self.shared.returned);
        while (block) |returned_block| {
            block = returned_block.links().next;
            // Its holder marked it free, and no one else has freed it.
            const given_back = Block.lent_bit | Block.free_bit;
            if (returned_block.tagged() & (given_back | Block.kept_bit) != given_back) corrupt();
            returned_block.tagged_size &= ~given_back;
            self.freeBlock(returned_block, null, .release);
        }
    }

    /// Return what the heap holds and does not use to the child, for an
    /// owner that is short of memory: lent blocks their holders have freed,
    /// and its empty pools.
    pub fn trim(self: *Heap) void {
        self.takeBack();
        self.peak = self.held - self.empty_bytes;
        while (self.returnEmpty()) {}
    }

    /// Return empty pools while the heap holds more than it may: more than
    /// its recent peak and `keep_least`, or any while it is over its
    /// ceiling.
    fn shed(self: *Heap) void {
        while (self.held > self.ceiling or self.held > self.peak +| keep_least) {
            if (!self.returnEmpty()) return;
        }
    }

    /// Return empty pools until `bytes` more fit under the ceiling, and say
    /// whether they do. None is returned for a request that cannot fit.
    pub fn makeRoom(self: *Heap, bytes: usize) bool {
        self.takeBack();
        if (bytes > self.ceiling -| (self.held - self.empty_bytes)) return false;
        while (bytes > self.ceiling -| self.held and self.returnEmpty()) {}
        return bytes <= self.ceiling -| self.held;
    }

    fn returnEmpty(self: *Heap) bool {
        const pool = self.takeEmpty() orelse return false;
        self.strip(pool);
        self.empty_bytes -= pool_unit;
        self.returnSmall(self.unlink(pool));
        return true;
    }

    /// A pool with no block in use, off the list of empties.
    fn takeEmpty(self: *Heap) ?*Pool {
        while (self.empties) |pool| {
            if (pool.tag != self.tagOf(pool) or pool.listed != 1) corrupt();
            self.empties = pool.empty_next;
            pool.listed = 0;
            if (pool.live == 0) return pool;
        }
        return null;
    }

    fn listEmpty(self: *Heap, pool: *Pool) void {
        if (pool.listed != 0) return;
        pool.listed = 1;
        pool.empty_next = self.empties;
        self.empties = pool;
    }

    /// Take every block of a pool with none in use off the lists. Each is
    /// free or kept, and is left marked free.
    fn strip(self: *Heap, pool: *Pool) void {
        var block = pool.first();
        while (block.size() != 0) : (block = block.after()) {
            const tagged = block.tagged_size;
            if (tagged & Block.kept_bit != 0) self.kept.unkeep(block) else if (tagged & Block.flags == Block.free_bit) self.free_blocks.remove(block) else corrupt();
            // Its header stays where it was, so it says free until the pool
            // is written over, and a holder that frees it again is refused.
            block.tagged_size |= Block.free_bit;
        }
        if (@intFromPtr(block) + Block.header != @intFromPtr(pool) + pool_len) corrupt();
    }

    /// Count a block of a pool as in use.
    fn use(self: *Heap, block: *Block) void {
        const pool = poolOf(block);
        if (pool.live == 0) {
            self.empty_bytes -= pool_unit;
            self.peak = @max(self.peak, self.held - self.empty_bytes);
        }
        pool.live += 1;
    }

    /// Count a large block that was taken or grew in the recent peak, and
    /// give back the empty pools it leaves the heap no claim to.
    pub fn rose(self: *Heap) void {
        self.peak = @max(self.peak, self.held - self.empty_bytes);
        self.shed();
    }

    /// Free at most `most` of the blocks the heap kept, joined to their
    /// neighbors.
    fn join(self: *Heap, most: usize) void {
        var left = most;
        while (left != 0) : (left -= 1) {
            const block = self.kept.pick() orelse return;
            self.free_blocks.release(block);
        }
    }

    /// Free a small block of `pool` that passed `smallPool`. A pool whose
    /// last block in use is freed is empty.
    inline fn freeSmall(self: *Heap, pool: *Pool, block: *Block, cache: bool) void {
        if (pool.live == 0) corrupt();
        pool.live -= 1;
        if (cache and block.tagged_size < kept_limit) self.kept.keep(block) else self.free_blocks.release(block);
        if (pool.live == 0) {
            self.empty_bytes += pool_unit;
            self.listEmpty(pool);
            if (self.held > self.ceiling) self.shed();
        }
        self.frees += 1;
        if (self.frees < peak_frees) return;
        self.frees = 0;
        self.peak = @max(self.peak -| pool_unit, self.held - self.empty_bytes);
        self.shed();
    }

    /// Whether `memory` is a block this heap would free: one of its own,
    /// in use and not lent, of that length, that agrees with what is around
    /// it. These are the checks a free makes.
    pub fn owns(self: *const Heap, memory: []u8) bool {
        const block = Block.from(memory.ptr);
        return if (block.isLarge()) large.poolOf(self, block, memory.len) != null else self.smallPool(block, memory.len) != null;
    }

    /// Whether every pool's blocks agree with each other and with the free
    /// lists. It walks the whole heap, for a test or a diagnosis.
    pub fn intact(self: *Heap) bool {
        var listed: usize = 0;
        for (self.free_blocks.lists, 0..) |row, first| for (row, 0..) |head, second| {
            var prev: ?*Block = null;
            var block = head;
            while (block) |free_block| : (block = free_block.links().next) {
                const class = classOf(free_block.size());
                if (!free_block.isFree() or free_block.links().prev != prev) return false;
                if (class.first != first or class.second != second) return false;
                prev = free_block;
                listed += 1;
            }
            const marked = self.free_blocks.second_level[first] & (@as(u32, 1) << @intCast(second)) != 0;
            if (marked != (head != null)) return false;
        };
        var kept_blocks: usize = 0;
        for (self.kept.bins, 0..) |head, index| {
            var prev: ?*Block = null;
            var block = head;
            while (block) |kept_block| : (block = kept_block.links().next) {
                if (kept_block.tagged_size != (index * unit) | Block.kept_bit) return false;
                if (kept_block.links().prev != prev) return false;
                prev = kept_block;
                kept_blocks += 1;
            }
        }
        if (kept_blocks != self.kept.count) return false;
        var free_blocks: usize = 0;
        var empty_bytes: usize = 0;
        var pool = self.pools;
        while (pool) |held_pool| : (pool = held_pool.next) {
            if (held_pool.tag != self.tagOf(held_pool)) return false;
            if (held_pool.alignment != pool_unit or held_pool.len != pool_len) continue;
            var before: ?*Block = null;
            var live: usize = 0;
            var block = held_pool.first();
            while (block.size() != 0) : (block = block.after()) {
                if (block.before != before or block.isLarge()) return false;
                if (block.isFree()) {
                    if (before) |earlier| if (earlier.isFree()) return false;
                    free_blocks += 1;
                } else if (block.tagged() & Block.kept_bit == 0) live += 1;
                before = block;
            }
            if (live != held_pool.live) return false;
            if (live == 0 and held_pool.listed != 1) return false;
            if (live == 0) empty_bytes += pool_unit;
            if (block.before != before or @intFromPtr(block) + Block.header != @intFromPtr(held_pool) + pool_len) return false;
        }
        return free_blocks == listed and empty_bytes == self.empty_bytes;
    }

    fn poolOf(block: *Block) *Pool {
        return @ptrFromInt(@intFromPtr(block) & ~(pool_unit - 1));
    }

    pub fn tagOf(self: *const Heap, pool: *const Pool) usize {
        return self.key ^ @intFromPtr(pool);
    }

    /// Free a block its holder gave back, of `len` bytes when the holder
    /// said, after the checks `smallPool` and the large pool's make.
    fn freeBlock(self: *Heap, block: *Block, len: ?usize, comptime mode: enum { release, probe }) void {
        if (block.isLarge()) return self.returnPool(self.unlink(large.poolOf(self, block, len) orelse corrupt()));
        const pool = self.smallPool(block, len) orelse corrupt();
        // An unsplittable tail can put a trial block in a larger cache
        // bin. Leave it searchable or the first real allocation may take
        // the only block that could serve the second.
        self.freeSmall(pool, block, mode == .release or block.size() == sizeFor(len.?).?);
    }

    /// The pool of a small block in use, or null when the block is not one
    /// this heap would free: its pool is not this heap's, it is free or
    /// lent, it is not `len` bytes, or it disagrees with a block beside it.
    fn smallPool(self: *const Heap, block: *Block, len: ?usize) ?*Pool {
        const pool = poolOf(block);
        if (pool.tag != self.tagOf(pool)) return null;
        const size = block.tagged();
        if (size & Block.flags != 0 or size > largest_small) return null;
        if (len) |said| if (!holds(size, said)) return null;
        const first = @intFromPtr(pool.first());
        if (@intFromPtr(block) < first or @intFromPtr(block) + Block.header + size >= @intFromPtr(pool) + pool_len) return null;
        if (block.after().before != block) return null;
        const before = block.before orelse return if (@intFromPtr(block) == first) pool else null;
        if (@intFromPtr(before) < first or @intFromPtr(before) >= @intFromPtr(block) or before.after() != block) return null;
        return pool;
    }

    /// Whether the pools on both sides of `pool` in the list name it.
    pub fn listsPool(self: *const Heap, pool: *const Pool) bool {
        if (pool.next) |next| if (next.prev != pool) return false;
        return if (pool.prev) |prev| prev.next == pool else self.pools == pool;
    }

    pub fn link(self: *Heap, pool: *Pool) void {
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
        const pool: *Pool = if (self.takeEmpty()) |emptied| had: {
            self.strip(emptied);
            break :had emptied;
        } else taken: {
            if (pool_unit > self.ceiling -| self.held) return false;
            const memory = self.child.rawAlloc(pool_len, layout.poolAlignment(self.child, pool_unit).?, @returnAddress()) orelse return false;
            self.held += pool_unit;
            self.empty_bytes += pool_unit;
            const fresh: *Pool = @ptrCast(@alignCast(memory));
            fresh.* = .{ .next = null, .prev = null, .len = pool_len, .tag = 0, .alignment = pool_unit };
            self.link(fresh);
            break :taken fresh;
        };
        self.listEmpty(pool);
        const block = pool.first();
        block.* = .{ .before = null, .tagged_size = largest_small };
        block.after().* = .{ .before = block, .tagged_size = 0 };
        self.free_blocks.insert(block);
        return true;
    }

    /// Return a pool of small blocks. Its length and alignment are the
    /// heap's constants, so nothing written over its header reaches the
    /// child.
    fn returnSmall(self: *Heap, pool: *Pool) void {
        pool.tag = 0;
        self.held -= pool_unit;
        const memory: [*]u8 = @ptrCast(pool);
        self.child.rawFree(memory[0..pool_len], layout.poolAlignment(self.child, pool_unit).?, @returnAddress());
    }

    fn returnPool(self: *Heap, pool: *Pool) void {
        const memory = pool.memory();
        const alignment = layout.poolAlignment(self.child, pool.alignment).?;
        pool.tag = 0;
        self.held -= layout.child.charge(memory.len);
        self.child.rawFree(memory, alignment, @returnAddress());
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const self: *Heap = @ptrCast(@alignCast(context));
        const size = sizeFor(len) orelse return null;
        const aligned_to = alignment.toByteUnits();
        if (size < kept_limit and aligned_to <= unit) {
            if (self.kept.take(size)) |kept_block| {
                self.use(kept_block);
                return kept_block.bytes();
            }
        }
        const reach = layout.smallReach(size, aligned_to) orelse return large.alloc(self, size, aligned_to);
        var block = self.free_blocks.take(reach) orelse found: {
            // What a holder freed or the heap kept may hold the block once
            // it is taken back and joined.
            self.takeBack();
            self.join(join_most);
            if (self.free_blocks.take(reach)) |joined| break :found joined;
            if (self.grow()) break :found self.free_blocks.take(reach) orelse corrupt();
            self.join(std.math.maxInt(usize));
            break :found self.free_blocks.take(reach) orelse return null;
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
                self.free_blocks.insert(lead);
            }
        }
        // The block after a block the lists gave is not free, so what is cut
        // off has no neighbor to join.
        if (cut(block, size)) |rest| self.free_blocks.insert(rest);
        self.use(block);
        return block.bytes();
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
        const self: *Heap = @ptrCast(@alignCast(context));
        const size = sizeFor(new_len) orelse return false;
        const block = Block.from(memory.ptr);
        if (block.isLarge()) return large.resize(self, block, memory.len, size, false) != null;
        _ = self.smallPool(block, memory.len) orelse corrupt();
        // A block that would have a pool to itself is allocated again as
        // one, so every block costs what `cost` says of its length.
        if (layout.smallReach(size, alignment.toByteUnits()) == null) return false;
        if (size > block.size()) {
            // The blocks after it that are free or kept are its room to
            // grow. None is taken unless together they are enough.
            var reach = block.size();
            var past = block.after();
            while (reach < size) : (past = past.after()) {
                if ((!past.isFree() and past.tagged() & Block.kept_bit == 0) or past.size() == 0) return false;
                reach += Block.header + past.size();
            }
            var next = block.after();
            while (next != past) {
                const after = next.after();
                if (next.isFree()) self.free_blocks.remove(next) else self.kept.unkeep(next);
                // Its header stays inside the grown block and says free, so
                // a holder that frees it again is refused.
                next.tagged_size |= Block.free_bit;
                next = after;
            }
            block.tagged_size = reach;
            past.before = block;
        }
        if (cut(block, size)) |rest| self.free_blocks.release(rest);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *Heap = @ptrCast(@alignCast(context));
        const block = Block.from(memory.ptr);
        if (!block.isLarge()) return if (resize(context, memory, alignment, new_len, return_address)) memory.ptr else null;
        return large.resize(self, block, memory.len, sizeFor(new_len) orelse return null, true);
    }

    fn free(context: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const self: *Heap = @ptrCast(@alignCast(context));
        const block = Block.from(memory.ptr);
        self.freeBlock(block, memory.len, .release);
    }
};
