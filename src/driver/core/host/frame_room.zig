//! The Host's memory bands and the simultaneous allocations a frame needs.
const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");
const engine = @import("engine");
const Allocator = foundation.pressure.Allocator;

/// Use the same layout as ownedFrameFromView. The word shape includes
/// any padding a byte frame can omit.
fn copyLen(bytes: usize) usize {
    const events = engine.events;
    return foundation.Frame.headedBlockLen(events.Head, model.view.Argument, events.headViewsFor(bytes), bytes, .word) catch std.math.maxInt(usize);
}

/// The least room a memory limit keeps between its soft and hard limits, and
/// again above its hard limit, for a Host whose frames are at most
/// `max_frame_bytes`. A frame that starts just under the soft limit is
/// gathered in the session's tail and then copied behind its head and
/// argument views, and both must fit below the hard limit. The tail's
/// bytes go before the frame is served, so a reply as large as a frame then
/// fits where they were (`servingFits`). A release read at the hard limit
/// is copied the same way above it. What a handler allocates beyond its
/// reply comes on top, so an embedder sizes the room for its own handlers.
///
/// The room is what a `pressure.Heap` takes from the system to hold those
/// blocks in pools none of them shares with anything else: one pool when
/// both frames and the head fit in it, a pool for each when they do not,
/// and for a frame too large for a pool, the pool it has to itself.
pub fn memoryBandFor(max_frame_bytes: usize) u64 {
    const pool = foundation.pressure.heap_pool_unit;
    const head = engine.events.inbound_head_budget_bytes + engine.events.head_views_cap * model.view.argument_view_budget_bytes;
    const frame: u64 = foundation.pressure.heap_cost(max_frame_bytes, .of(usize));
    // Gathering the frame and serving it can place the head separately
    // or in the copy. On wasm one extra byte can double a large pool.
    const together = 2 *| foundation.pressure.heap_sure_room(max_frame_bytes) +| foundation.pressure.heap_sure_room(head);
    const copy = copyLen(max_frame_bytes);
    const pair = foundation.pressure.heap_sure_room(max_frame_bytes) +| foundation.pressure.heap_sure_room(copy);
    if (@max(together, pair) <= foundation.pressure.heap_pool_room) return pool;
    const each = @max(frame, pool);
    return each +| @max(each +| pool, foundation.pressure.heap_cost(copy, .of(usize)));
}

/// The room a Host needs under its hard limit to copy a frame of
/// `frame_bytes` and hold that copy beside a reply as large as a frame.
pub fn servingRoomFor(max_frame_bytes: usize, frame_bytes: usize) u64 {
    const cost = foundation.pressure.heap_cost;
    return memoryBandFor(max_frame_bytes) -| cost(copyLen(max_frame_bytes), .of(usize)) +| cost(copyLen(frame_bytes), .of(usize));
}

/// Whether a Host that holds what `memory` counts can copy a frame of
/// `frame_bytes` and then, with `frees` bytes given back, hold that copy
/// beside a reply as large as a frame without passing its hard limit, and
/// has a place for the reply once the copy has its own.
pub fn servingFits(memory: *const Allocator, max_frame_bytes: usize, frame_bytes: usize, frees: usize) bool {
    const limits = memory.limitsNow() orelse return true;
    if ((memory.allocated() -| frees) +| servingRoomFor(max_frame_bytes, frame_bytes) > limits.hard) return false;
    return memory.placesBoth(copyLen(frame_bytes), max_frame_bytes);
}

/// The limits for a Host that may never allocate more than `limit` bytes,
/// with the least room `memoryBandFor` allows above the hard limit and
/// between the soft and hard limits. A `limit` too small to leave any soft
/// limit refuses `error.InvalidMemoryLimit`.
pub fn memoryLimitsUnder(limit: u64, max_frame_bytes: usize) error{InvalidMemoryLimit}!Allocator.Limits {
    const room = memoryBandFor(max_frame_bytes);
    if (limit <= 2 *| room) return error.InvalidMemoryLimit;
    return .{ .soft = limit - 2 * room, .hard = limit - room, .limit = limit };
}

/// Whether `limits` keep the room this frame cap needs in both places. No
/// limits have room for any frame cap.
pub fn roomFits(limits: ?Allocator.Limits, max_frame_bytes: usize) bool {
    const set = limits orelse return true;
    const room = memoryBandFor(max_frame_bytes);
    return set.hard -| set.soft >= room and set.limit -| set.hard >= room;
}
