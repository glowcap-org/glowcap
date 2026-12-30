//! A pressure limiter for one limit: a Host's memory or a store's disk. It
//! counts bytes in two kinds. Kept bytes are what the owner holds: live
//! data, work in flight, and garbage that takes work to free. Collecting
//! bytes are what a collection borrows while it frees room and gives back
//! when it is done.
//!
//! Each kind has its own room. New work starts only while kept bytes are
//! below the soft limit, and the request that crosses it lands in the band
//! below the hard limit, which started work may also use. Work that removes
//! data may keep bytes up to a higher limit. A collection has the room above
//! that to itself, so nothing else can take it and it delays nothing else.
//!
//! The limiter allocates nothing and reads no clock. It sits beside an
//! allocator and is asked where work enters. One owner calls it from one
//! thread, carries out what it answers, and decides which waiter asks first.
//! The owner asks before it takes the bytes and gives them back only once
//! they can be used again, so the count is never below the truth.
//!
//! `Limiter` holds the rules and counts numbers only, so memory and disk use
//! the same one. `Allocator` feeds one owner's real allocations into a
//! limiter, which makes that limiter a memory limit.

const limiter = @import("pressure/limiter.zig");

pub const Marks = limiter.Marks;
pub const Purpose = limiter.Purpose;
pub const Answer = limiter.Answer;
pub const Limiter = limiter.Limiter;
pub const Allocator = @import("pressure/allocator.zig").Allocator;
pub const Heap = @import("pressure/heap.zig").Heap;
pub const HeapBlock = @import("pressure/heap_layout.zig").Block;
pub const heap_cost = @import("pressure/heap.zig").cost;
pub const heap_large_len_under = @import("pressure/heap_layout.zig").largeLenUnder;
pub const HeapChild = @import("pressure/heap_layout.zig").Child;
pub const heap_small_reach_past = @import("pressure/heap_layout.zig").smallReachPast;
pub const heap_sure_room = @import("pressure/heap.zig").sureRoom;
pub const heap_pool_room = @import("pressure/heap.zig").pool_room;
pub const heap_pool_unit = @import("pressure/heap.zig").pool_unit;
