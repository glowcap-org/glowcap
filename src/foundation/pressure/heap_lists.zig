//! The lists of blocks a heap has free.
//!
//! `Free` lists the free blocks of a heap's pools by size, in classes a
//! bitmap indexes, so the first class that is large enough is found in
//! constant time. A block that is freed into it joins its free neighbors.
//! `Kept` lists freed blocks that were kept as they are, by exact size, for
//! the next allocation of that size.
//!
//! Each list entry agrees with its neighbors before it is unlinked, and a
//! list that does not stops the process.

const layout = @import("heap_layout.zig");

const Block = layout.Block;
const Pool = layout.Pool;
const classOf = layout.classOf;
const corrupt = layout.corrupt;
const first_level_count = layout.first_level_count;
const kept_limit = layout.kept_limit;
const pool_unit = layout.pool_unit;
const searchSize = layout.searchSize;
const second_level_count = layout.second_level_count;
const unit = layout.unit;

pub const Free = struct {
    first_level: u32 = 0,
    second_level: [first_level_count]u32 = @splat(0),
    lists: [first_level_count][second_level_count]?*Block = @splat(@splat(null)),

    pub fn insert(self: *Free, block: *Block) void {
        const class = classOf(block.size());
        const head = &self.lists[class.first][class.second];
        block.tagged_size |= Block.free_bit;
        block.links().* = .{ .next = head.*, .prev = null };
        if (head.*) |next| next.links().prev = block;
        head.* = block;
        self.first_level |= @as(u32, 1) << @intCast(class.first);
        self.second_level[class.first] |= @as(u32, 1) << class.second;
    }

    pub fn remove(self: *Free, block: *Block) void {
        const class = classOf(block.size());
        if (!block.isFree() or class.first >= first_level_count) corrupt();
        if (block.after().before != block) corrupt();
        if (block.before) |before| {
            if (before.after() != block) corrupt();
        } else {
            const pool: *Pool = @ptrFromInt(@intFromPtr(block) & ~(pool_unit - 1));
            if (pool.first() != block) corrupt();
        }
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
    pub fn take(self: *Free, size: usize) ?*Block {
        const block = self.find(size) orelse return null;
        if (block.size() < size) corrupt();
        self.remove(block);
        return block;
    }

    /// The free block `take` would give for `size` bytes.
    pub fn find(self: *const Free, size: usize) ?*Block {
        const class = classOf(searchSize(size));
        var first: usize = class.first;
        var seconds = self.second_level[first] & (~@as(u32, 0) << class.second);
        if (seconds == 0) {
            const firsts = @as(u64, self.first_level) & (~@as(u64, 0) << @intCast(first + 1));
            if (firsts == 0) return null;
            first = @ctz(firsts);
            seconds = self.second_level[first];
        }
        return self.lists[first][@ctz(seconds)] orelse corrupt();
    }

    /// Cut `block` to `size` bytes and return what is left as a block of
    /// its own, when what is left can stand alone.
    pub fn cut(block: *Block, size: usize) ?*Block {
        const left = block.size() - size;
        if (left < Block.least) return null;
        block.tagged_size = size;
        const rest = block.after();
        rest.* = .{ .before = block, .tagged_size = left - Block.header };
        rest.after().before = rest;
        return rest;
    }

    /// Free a small block, joined to its free neighbors.
    pub fn release(self: *Free, block_in: *Block) void {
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
        self.insert(block);
    }
};

pub const Kept = struct {
    /// The kept blocks of each size, each marked `Block.kept_bit`.
    bins: [kept_limit / unit]?*Block = @splat(null),
    /// A bit for each size that has a kept block.
    sizes: [kept_limit / unit / 64]u64 = @splat(0),
    count: usize = 0,
    /// Where `pick` looks first.
    from: usize = 0,

    /// Take a kept block, staying with the last size while it has one.
    pub fn pick(self: *Kept) ?*Block {
        if (self.count == 0) return null;
        while (self.sizes[self.from / 64] >> @intCast(self.from % 64) == 0) self.from = (self.from / 64 + 1) % self.sizes.len * 64;
        self.from += @ctz(self.sizes[self.from / 64] >> @intCast(self.from % 64));
        return self.take(self.from * unit) orelse corrupt();
    }

    /// Keep a freed block for the next allocation of its size.
    pub fn keep(self: *Kept, block: *Block) void {
        const size = block.tagged_size;
        const head = &self.bins[size / unit];
        block.tagged_size = size | Block.kept_bit;
        block.links().* = .{ .next = head.*, .prev = null };
        if (head.*) |next| next.links().prev = block;
        head.* = block;
        self.sizes[size / unit / 64] |= @as(u64, 1) << @intCast(size / unit % 64);
        self.count += 1;
    }

    /// Serve an exact size from the head. Check the requested size and both
    /// links before changing the list, including when joining a kept block.
    pub fn take(self: *Kept, size: usize) ?*Block {
        const head = &self.bins[size / unit];
        const block = head.* orelse return null;
        if (block.tagged_size != size | Block.kept_bit or block.links().prev != null) corrupt();
        const next = block.links().next;
        if (next) |following| {
            if (following.links().prev != block) corrupt();
            following.links().prev = null;
        } else self.sizes[size / unit / 64] &= ~(@as(u64, 1) << @intCast(size / unit % 64));
        head.* = next;
        block.tagged_size = size;
        self.count -= 1;
        return block;
    }

    /// Strip or grow across a kept block at any position in its list.
    pub fn unkeep(self: *Kept, block: *Block) void {
        const tagged = block.tagged_size;
        if (tagged & Block.flags != Block.kept_bit or tagged >= kept_limit) corrupt();
        const size = tagged & ~Block.kept_bit;
        const links = block.links().*;
        const prev = links.prev orelse {
            if (self.bins[size / unit] != block) corrupt();
            _ = self.take(size);
            return;
        };
        if (prev.links().next != block) corrupt();
        if (links.next) |next| {
            if (next.links().prev != block) corrupt();
            next.links().prev = prev;
        }
        prev.links().next = links.next;
        block.tagged_size = size;
        self.count -= 1;
    }
};
