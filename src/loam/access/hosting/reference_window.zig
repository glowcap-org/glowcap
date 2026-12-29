//! A window over a content's reference fields: an append that keeps a
//! declared number of fields and drops the oldest in the same commit.
const driver = @import("driver_core");
const service = @import("service.zig");

/// The fields a windowed append counts. Fields before `first` are fixed and
/// never dropped. From `first` on, the content keeps at most `keep` fields.
pub const Window = struct {
    first: usize = 0,
    keep: usize,
};

/// Append `replacement` and drop the oldest fields of `window` until it
/// holds no more than `window.keep`. A field this call already replaced or
/// removed is not chosen. A window of zero, or one that this call's own
/// appends overfill, refuses `error.InvalidWindow` with nothing recorded.
/// The cost is one pass over the committed fields for each field dropped.
pub fn append(value: *service.ContentCallState, replacement: driver.Capability, window: Window) !void {
    if (value.graph != null) return error.NotReferenceField;
    if (window.keep == 0 or window.first > value.view.edge_count) return error.InvalidWindow;
    var held = value.view.edge_count - window.first;
    for (value.edits.items) |edit| {
        if (edit.replacement == null and edit.index >= window.first) held -= 1;
    }
    const excess = (held + value.appended.items.len + 1) -| window.keep;
    const arena = value.call.arena();
    try value.edits.ensureUnusedCapacity(arena, excess);
    try value.appended.ensureUnusedCapacity(arena, 1);
    const recorded = value.edits.items.len;
    errdefer value.edits.items.len = recorded;
    var index = window.first;
    while (value.edits.items.len - recorded < excess) : (index += 1) {
        if (index >= value.view.edge_count) return error.InvalidWindow;
        if (edited(value.edits.items, index)) continue;
        value.edits.appendAssumeCapacity(.{ .index = index, .replacement = null });
    }
    try service.reserveEdge(value);
    value.appended.appendAssumeCapacity(try service.capture(value, replacement));
}

fn edited(edits: []const service.ReferenceEdit, index: usize) bool {
    for (edits) |edit| if (edit.index == index) return true;
    return false;
}
