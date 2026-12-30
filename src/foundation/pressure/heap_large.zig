//! Blocks too large for a pool of small blocks.
//!
//! Each has a pool to itself, taken from the heap's child for the block and
//! returned when the block is freed. It grows and shrinks through the child,
//! so a table that doubles leaves no hole behind it.

const std = @import("std");

const Alignment = std.mem.Alignment;
const Heap = @import("heap.zig").Heap;
const layout = @import("heap_layout.zig");

const Block = layout.Block;
const Pool = layout.Pool;
const corrupt = layout.corrupt;
const largeLen = layout.largeLen;
const largeOffset = layout.largeOffset;
const largest_small = layout.largest_small;
const searchSize = layout.searchSize;
const sizeFor = layout.sizeFor;
const unit = layout.unit;

/// The pool a large block in use has to itself, or null when the block
/// is not one this heap would free: the pool is not this heap's or not
/// in its list, the block is lent, or the pool is not the size a block
/// of `len` bytes has.
pub fn poolOf(heap: *const Heap, block: *Block, len: ?usize) ?*Pool {
    if (block.tagged_size & Block.flags != Block.large_bit) return null;
    const pool: *Pool = @ptrCast(block.before orelse return null);
    if (pool.tag != heap.tagOf(pool) or !heap.listsPool(pool)) return null;
    const offset = @intFromPtr(block) + Block.header -% @intFromPtr(pool);
    if (offset +% block.size() != pool.len) return null;
    if (len) |said| if (largeLen(offset, sizeFor(said) orelse return null) != pool.len) return null;
    return pool;
}

pub fn alloc(heap: *Heap, size: usize, aligned_to: usize) ?[*]u8 {
    const alignment = @max(unit, aligned_to);
    const offset = largeOffset(alignment);
    const len = largeLen(offset, size) orelse return null;
    heap.makeRoom(len);
    if (len > heap.ceiling -| heap.held) return null;
    const memory = heap.child.rawAlloc(len, .fromByteUnits(alignment), @returnAddress()) orelse return null;
    heap.held += len;
    heap.rose();
    const pool: *Pool = @ptrCast(@alignCast(memory));
    pool.* = .{ .next = null, .prev = null, .len = len, .tag = 0, .alignment = alignment };
    heap.link(pool);
    return place(pool, offset);
}

/// Write the header of the one block in a large pool.
fn place(pool: *Pool, offset: usize) [*]u8 {
    const block: *Block = @ptrFromInt(@intFromPtr(pool) + offset - Block.header);
    block.* = .{ .before = @ptrCast(pool), .tagged_size = (pool.len - offset) | Block.large_bit };
    return block.bytes();
}

/// Resize a large block's pool through the child, in place or, when
/// `may_move`, wherever the child puts it. Null when the block must be
/// allocated again: the child refused, or the block is now small.
pub fn resize(heap: *Heap, block: *Block, held: usize, size: usize, may_move: bool) ?[*]u8 {
    const pool = poolOf(heap, block, held) orelse corrupt();
    if (searchSize(size) <= largest_small) return null;
    const offset = @intFromPtr(block) + Block.header - @intFromPtr(pool);
    const len = largeLen(offset, size) orelse return null;
    if (len == pool.len) return block.bytes();
    if (len > pool.len) heap.makeRoom(len - pool.len);
    if (len > pool.len and len - pool.len > heap.ceiling -| heap.held) return null;
    const old = pool.memory();
    const alignment: Alignment = .fromByteUnits(pool.alignment);
    const moved: *Pool = if (may_move)
        @ptrCast(@alignCast(heap.child.rawRemap(old, alignment, len, @returnAddress()) orelse return null))
    else if (heap.child.rawResize(old, alignment, len, @returnAddress())) pool else return null;
    heap.held = heap.held - old.len + len;
    heap.rose();
    moved.len = len;
    moved.tag = heap.tagOf(moved);
    if (moved.prev) |prev| prev.next = moved else heap.pools = moved;
    if (moved.next) |next| next.prev = moved;
    return place(moved, offset);
}
