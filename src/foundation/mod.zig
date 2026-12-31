//! The foundation layer, gathered in one place. These are the primitives every
//! other layer moves around: `frame` for wire bytes and who owns them, `spill`
//! for the stream bytes that have arrived but not yet been consumed as a frame,
//! and `id` for the `PeerId` and `SessionId`. `stream_framing` is the outer length-prefix syntax a byte stream wraps
//! around each frame, and `failure_chain` is the plain first-and-consequence
//! failure record a cleanup path retains. `error_sets` spells an exact error
//! set where Zig cannot infer one, `CarriedError` carries an error between
//! separately compiled archives, `ErrorName` keeps only its name, and
//! `id_issuer` spends an in-memory id only when the operation it names
//! commits. `pressure` is the limiter that holds one limit's bytes under its soft
//! and hard marks, with the allocator that counts through one. Nothing down here knows a thing about the
//! message model above it.

const std = @import("std");

pub const id = @import("id.zig");
pub const handle_table = @import("handle_table.zig");
pub const bearer_table = @import("bearer_table.zig");
pub const frame = @import("frame.zig");
pub const spill = @import("spill.zig");
pub const break_cause = @import("break_cause.zig");
pub const failure_chain = @import("failure_chain.zig");
pub const error_sets = @import("error_sets.zig");
pub const id_issuer = @import("id_issuer.zig");
pub const stream_framing = @import("stream_framing.zig");
pub const decimal = @import("decimal.zig");
pub const utf8 = @import("utf8.zig");
pub const thread_affinity = @import("thread_affinity.zig");
pub const identity_hash = @import("identity_hash.zig");
pub const inline_rows = @import("inline_rows.zig");
pub const pressure = @import("pressure.zig");

pub const Frame = frame.Frame;
pub const FrameShape = frame.FrameShape;
pub const FrameView = frame.FrameView;
pub const Spill = spill.Spill;
pub const FailureChain = failure_chain.FailureChain;
pub const CarriedError = @import("carried_error.zig").CarriedError;
pub const ErrorName = @import("carried_error.zig").ErrorName;
pub const refuseErrorValues = @import("carried_error.zig").refuseErrorValues;
pub const FailureClassification = failure_chain.Classification;
pub const latchFailure = failure_chain.latch;
pub const PeerId = id.PeerId;
pub const SessionId = id.SessionId;

/// Advance at most one lap in a nonempty ring. Subtract the distance
/// to the end before wrapping so even a full lap fits in usize.
pub inline fn ringIndex(head: usize, distance: usize, capacity: usize) usize {
    std.debug.assert(head < capacity and distance <= capacity);
    const remaining = capacity - head;
    return if (distance >= remaining) distance - remaining else head + distance;
}
