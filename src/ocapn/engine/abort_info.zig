//! Bounded local failure evidence retained by one protocol Peer.
//!
//! This is diagnostic data, not process policy: the protocol transition and
//! its returned error remain authoritative. The record preserves one primary,
//! one later consequence, and a saturating consequence count without adding a
//! journal or allocation to every peer.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const abort_projection = @import("abort_projection.zig");

pub const AbortInfo = struct {
    /// Protocol classification of the Zig cause, independent of a boundary-
    /// supplied diagnostic name.
    domain: abort_projection.Domain,
    kind: ?model.AbortKind,
    /// Static abort text chosen by the protocol projection, empty when it
    /// chose none. One pointer holds it (`messageText`).
    message: [*:0]const u8,
    /// Stable `@errorName` or process-lifetime boundary name.
    error_name: []const u8,
    /// Name of the failure publishing the protocol abort, when that was a
    /// separate act. The archive that failed names it, because another
    /// archive numbers its errors differently.
    abort_delivery_error_name: foundation.ErrorName = .none,
    /// Name of the first cleanup/consequence after the primary, named by the
    /// archive that recorded it.
    secondary_error_name: foundation.ErrorName = .none,
    /// Saturating count of every cleanup/consequence after the primary.
    secondary_error_count: u8 = 0,
    /// The primary ended this session (`recordEnd`). False for a failure
    /// recorded on a session it did not end: a projection whose session stayed
    /// open, an abort that could not be encoded, a refused cleanup.
    ended_session: bool = false,
    /// `error_name` is a boundary's own text (`recordChain`), which carries no
    /// terminator, so it cannot move to `secondary_error_name`.
    boundary_named: bool = false,

    pub fn messageText(self: *const AbortInfo) [:0]const u8 {
        return std.mem.span(self.message);
    }

    comptime {
        foundation.refuseErrorValues(AbortInfo);
    }
};

pub fn record(target: *?AbortInfo, cause: anyerror) void {
    target.* = fromCause(cause, @errorName(cause));
}

/// Replace the current record with one exact bounded causal chain. Boundary-
/// supplied primary names remain diagnostic identity. The Zig cause continues
/// to own protocol classification.
pub fn recordChain(target: *?AbortInfo, chain: foundation.FailureChain) void {
    var info = fromCause(chain.cause, chain.primaryName());
    info.boundary_named = chain.cause_name != null;
    if (chain.secondary_cause) |err| info.secondary_error_name = .of(err);
    info.secondary_error_count = @intCast(@min(
        chain.secondary_count,
        @as(u16, std.math.maxInt(u8)),
    ));
    target.* = info;
}

pub fn recordAbortDelivery(target: *?AbortInfo, cause: anyerror) void {
    const info = &(target.* orelse {
        record(target, cause);
        return;
    });
    info.abort_delivery_error_name = .of(cause);
}

pub fn recordSecondary(target: *?AbortInfo, cause: anyerror) void {
    const info = &(target.* orelse {
        record(target, cause);
        return;
    });
    if (info.secondary_error_name.text == null) info.secondary_error_name = .of(cause);
    info.secondary_error_count +|= 1;
}

/// Record `cause` as what ended the session. The first such cause stands, and
/// a later one is its consequence. A record of the same cause becomes the end,
/// because a boundary can project a failure before its caller ends the session.
pub fn recordEnd(target: *?AbortInfo, cause: anyerror) void {
    if (target.*) |*held| {
        if (held.ended_session) return recordSecondary(target, cause);
        if (!std.mem.eql(u8, held.error_name, @errorName(cause))) recordAhead(target, cause);
    } else record(target, cause);
    target.*.?.ended_session = true;
}

/// Record `cause` as the primary ahead of a record that ended nothing, which
/// becomes its first consequence. A boundary's own name stays the primary.
pub fn recordAhead(target: *?AbortInfo, cause: anyerror) void {
    const held = target.* orelse return record(target, cause);
    std.debug.assert(!held.ended_session);
    if (held.boundary_named) return recordSecondary(target, cause);
    record(target, cause);
    const info = &target.*.?;
    info.abort_delivery_error_name = held.abort_delivery_error_name;
    // Every other record holds an `@errorName`, which ends in a zero byte.
    info.secondary_error_name = .{ .text = held.error_name.ptr[0..held.error_name.len :0].ptr };
    info.secondary_error_count = held.secondary_error_count +| 1;
}

fn fromCause(cause: anyerror, name: []const u8) AbortInfo {
    const classified = abort_projection.classify(cause);
    return .{
        .domain = classified.domain,
        .kind = if (classified.abort) |abort| abort.kind else null,
        .message = if (classified.abort) |abort| abort.message.ptr else "",
        .error_name = name,
    };
}
