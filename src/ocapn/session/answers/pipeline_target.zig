//! Composition-owned local custody for an answer published with handoffs.
const model = @import("model");

/// One handoff give inside an answer's data, by the id the partner redeems.
/// `index` is its place among the capabilities the private export retains.
pub const Give = struct {
    id: [model.handoff_gift_id_bytes]u8,
    index: u32,
};

/// The private export is never sent to the partner. AnswerPayload owns this
/// destination until its final release, including detached answer obligations.
/// Retirement must be allocation-free and follow already-accepted deliveries.
pub const Target = struct {
    near: model.NearRef,
    /// The gives nested in the answer's data, sorted by id. Empty when the
    /// answer's root is the one handoff.
    nested: []Give = &.{},
    retire: *const fn (*Target) void,

    /// The callable that stands for the whole answer, or null when the answer
    /// is data and `near` only retains the capabilities inside it.
    pub fn root(self: *const Target) ?model.NearRef {
        return if (self.nested.len == 0) self.near else null;
    }

    pub fn retireOwned(slot: *?*Target) void {
        const target = slot.* orelse return;
        slot.* = null;
        target.retire(target);
    }
};
