//! Retention for the Host's sparse operation indexes and queues.

const std = @import("std");
const actors = @import("actors");

/// Backing an emptied sparse index keeps: the Vat's steady list bound.
/// Ordinary churn reuses one warm allocation, and a burst returns its peak
/// when its last row leaves.
pub const steady_index_bytes: usize = actors.steady_list_bytes;

/// Settle `map` after its last row left: keep backing within
/// `steady_index_bytes` and free anything larger. Either way the clear drops
/// the removed rows' tombstones, so a later probe stops at the first slot.
pub fn settleEmptied(map: anytype, allocator: std.mem.Allocator) void {
    std.debug.assert(map.count() == 0);
    const slot_bytes = @sizeOf(@TypeOf(map.*).KV) + 1;
    if (@as(usize, map.capacity()) * slot_bytes > steady_index_bytes) {
        map.clearAndFree(allocator);
    } else {
        map.clearRetainingCapacity();
    }
}

/// A drained list may keep one small allocation for the next burst.
pub fn trimEmptyList(list: anytype, allocator: std.mem.Allocator) void {
    std.debug.assert(list.items.len == 0);
    const T = @TypeOf(list.items[0]);
    if (list.capacity > steady_index_bytes / @sizeOf(T)) list.clearAndFree(allocator);
}
