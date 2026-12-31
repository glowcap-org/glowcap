//! Stable failure fact for byte carriers below transport protocol semantics.
//!
//! A carrier reports where transport establishment or byte movement failed and
//! the exact bounded causal chain. Operations and connections add lifecycle
//! identity when projecting this fact. Carrier code does not own process
//! policy or a diagnostic journal.

const foundation = @import("foundation");
const carrier_detail = @import("carrier_detail.zig");

pub const Phase = enum(u8) {
    resolve,
    connect,
    secure_handshake,
    websocket_upgrade,
    registration,
    receive,
    transmit,
    shutdown,
};

pub const Detail = carrier_detail.Detail;

pub const Failure = struct {
    phase: Phase,
    chain: foundation.FailureChain,
    detail: Detail = .{},

    pub fn init(phase: Phase, cause: anyerror) Failure {
        return .{ .phase = phase, .chain = .init(cause) };
    }
};

/// A carrier's cause chain with the phase and detail its reporter named, when
/// it named them. A bare chain has no phase, so none is guessed. `Failure`
/// keeps its mandatory phase at the boundaries that always have one.
pub const Report = struct {
    chain: foundation.FailureChain,
    phase: ?Phase = null,
    /// The resident observed a failed write. Its readiness event can
    /// still be queued, and the carrier need not name a phase.
    lost_send: bool = false,
    detail: Detail = .{},

    pub fn init(cause: anyerror) Report {
        return .{ .chain = .init(cause) };
    }
};
