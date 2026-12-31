//! How a heap reads and writes the words a lent block's holder also writes.
//!
//! A heap belongs to one thread. A block it lends is freed by its holder,
//! which may be on another thread, and that free writes two words of the
//! heap: the list of blocks to take back and the count of holders. This
//! layer owns no threads, so the embedder that does says how those words
//! are shared, and a heap whose lent blocks are freed on its own thread
//! uses `Sharing.one_thread`.

const Block = @import("heap_layout.zig").Block;

pub const Sharing = struct {
    /// Put `block` first in the list at `head`.
    push: *const fn (head: *?*Block, block: *Block) void,
    /// Empty the list at `head` and return what it held.
    take: *const fn (head: *?*Block) ?*Block,
    /// Add one to `count`.
    add: *const fn (count: *usize) void,
    /// Take one from `count` and return what is left.
    sub: *const fn (count: *usize) usize,
    /// Set `bit` in `word` and return whether it was clear, so that of two
    /// holders that give one block back, one is told it was second.
    claim: *const fn (word: *usize, bit: usize) bool,

    /// The words of a heap whose lent blocks are freed on its own thread.
    pub const one_thread: Sharing = .{ .push = pushPlain, .take = takePlain, .add = addPlain, .sub = subPlain, .claim = claimPlain };

    fn pushPlain(head: *?*Block, block: *Block) void {
        block.links().next = head.*;
        head.* = block;
    }

    fn takePlain(head: *?*Block) ?*Block {
        defer head.* = null;
        return head.*;
    }

    fn addPlain(count: *usize) void {
        count.* += 1;
    }

    fn subPlain(count: *usize) usize {
        count.* -= 1;
        return count.*;
    }

    fn claimPlain(word: *usize, bit: usize) bool {
        defer word.* |= bit;
        return word.* & bit == 0;
    }
};
