//! Retention for the Host's sparse operation indexes: maps that hold a row
//! only while an enliven or an overlapping dial is in flight.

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
