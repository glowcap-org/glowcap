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
    if (len) |said| if (!spans(pool, block, said)) return null;
    return pool;
}

/// Whether a large block's pool is the size a block of `len` bytes has.
/// It reads the block's own pool and nothing the owner writes while the
/// block is lent, so a holder asks it on any thread.
pub fn spans(pool: *const Pool, block: *const Block, len: usize) bool {
    const offset = @intFromPtr(block) + Block.header -% @intFromPtr(pool);
    return largeLen(offset, sizeFor(len) orelse return false) == pool.len;
}

pub fn alloc(heap: *Heap, size: usize, aligned_to: usize) ?[*]u8 {
    const alignment = @max(unit, aligned_to);
    const offset = largeOffset(alignment);
    const len = largeLen(offset, size) orelse return null;
    const asked: Alignment = .fromByteUnits(layout.child.alignmentFor(alignment) orelse return null);
    const charge = layout.child.charge(len);
    if (!heap.makeRoom(charge)) return null;
    const memory = heap.child.rawAlloc(len, asked, @returnAddress()) orelse again: {
        // The child may have only what the heap's empty pools hold.
        if (heap.empty_bytes == 0) return null;
        heap.trim();
        break :again heap.child.rawAlloc(len, asked, @returnAddress()) orelse return null;
    };
    heap.held += charge;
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
    if (layout.smallReach(size, pool.alignment) != null) return null;
    const offset = @intFromPtr(block) + Block.header - @intFromPtr(pool);
    const len = largeLen(offset, size) orelse return null;
    if (len == pool.len) return block.bytes();
    if (len > pool.len and !heap.makeRoom(len - pool.len)) return null;
    const old = pool.memory();
    const alignment: Alignment = .fromByteUnits(layout.child.alignmentFor(pool.alignment).?);
    const moved: *Pool = if (may_move)
        @ptrCast(@alignCast(heap.child.rawRemap(old, alignment, len, @returnAddress()) orelse return null))
    else if (heap.child.rawResize(old, alignment, len, @returnAddress())) pool else return null;
    // The same child header is present on both sides of the resize.
    heap.held = heap.held - old.len + len;
    moved.len = len;
    moved.tag = heap.tagOf(moved);
    if (moved.prev) |prev| prev.next = moved else heap.pools = moved;
    if (moved.next) |next| next.prev = moved;
    // The pools beside it name where it is now, so one of them can go.
    heap.rose();
    return place(moved, offset);
}
