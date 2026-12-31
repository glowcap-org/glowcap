//! A heap's shared words for an embedder whose threads free lent blocks.
const foundation = @import("foundation");

const Block = foundation.pressure.HeapBlock;

/// A lent block is freed on any thread while the heap's owner allocates.
pub const across_threads: foundation.pressure.Heap.Sharing = .{ .push = push, .take = take, .add = add, .sub = sub, .claim = claim };

fn push(head: *?*Block, block: *Block) void {
    var first = @atomicLoad(?*Block, head, .monotonic);
    while (true) {
        block.links().next = first;
        first = @cmpxchgWeak(?*Block, head, first, block, .release, .monotonic) orelse return;
    }
}

fn take(head: *?*Block) ?*Block {
    // The owner asks often and the list is nearly always empty, so it reads
    // before it writes.
    if (@atomicLoad(?*Block, head, .monotonic) == null) return null;
    return @atomicRmw(?*Block, head, .Xchg, null, .acquire);
}

fn add(count: *usize) void {
    _ = @atomicRmw(usize, count, .Add, 1, .monotonic);
}

fn sub(count: *usize) usize {
    return @atomicRmw(usize, count, .Sub, 1, .acq_rel) - 1;
}

fn claim(word: *usize, bit: usize) bool {
    return @atomicRmw(usize, word, .Or, bit, .acq_rel) & bit == 0;
}
