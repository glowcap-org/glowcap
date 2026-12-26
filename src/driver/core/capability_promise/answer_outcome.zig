//! What a settled answer stands for on this side of its session: the one
//! reading of a resolution chain's end that the lift of a settled answer, the
//! settle of a promise subscribed to one, and the close accounting that asks
//! what that settle will write all share.

const engine = @import("engine");
const model = @import("model");

const capability = @import("../capability.zig");
const capability_promise = @import("../capability_promise.zig");
const host_mod = @import("../host.zig");
const pipeline_target = @import("../host/pipeline_target.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;

/// The reason a send to a promise that settled to data breaks with: the one a
/// message to a non-object gets.
pub const uncallable_reason = @errorName(error.UncallableTarget);

pub const AnswerOutcome = union(enum) {
    /// A near, far, or routed reference in the session's own names.
    reference: model.Reference,
    /// A capability another session holds. The stored form is the handoff give
    /// the partner redeems, which names nothing on this side, so the
    /// capability is the one the answer's private forwarder holds.
    projected: capability.Ref,
    data: struct { stored: *const engine.AnswerPayload, argument: model.Argument },
    broken: engine.Broken,
    pending: engine.AnswerTarget,

    pub fn read(self: *Host, session: *HostSession, outcome: engine.resolution_chain.Outcome) AnswerOutcome {
        const terminal = switch (outcome) {
            .terminal => |terminal| terminal,
            .terminal_break => |message| return .{ .broken = .unnamed(message) },
            .pending => |next| return .{ .pending = next },
        };
        const stored = terminal.target.payload;
        if (pipeline_target.destination(self, session, stored)) |ref| return .{ .projected = ref };
        const argument = switch (terminal.resolution) {
            .fulfill => |argument| argument,
            .@"break" => |reason| return .{ .broken = .partner(reason.message) },
        };
        if (argument != .reference) return .{ .data = .{ .stored = stored, .argument = argument } };
        return switch (argument.reference) {
            .near, .far, .routed => .{ .reference = argument.reference },
            // A chain ends at a promise only through a pending outcome.
            .promise => unreachable,
            .sturdy => .{ .broken = .unnamed(uncallable_reason) },
            .broken => |broken| .{ .broken = .partner(broken.message) },
        };
    }
};

/// A capability another session holds: its home, and the kind the home named
/// it under.
pub const RemoteTarget = struct {
    peer_handle: engine.PeerHandle,
    kind: model.RefKind,

    /// Null for a route whose home or import is gone.
    pub fn fromRoute(route: ?engine.Node.Routed) ?RemoteTarget {
        const found = route orelse return null;
        return .{ .peer_handle = found.peer_handle, .kind = found.target.far.kind };
    }

    /// Null for a capability that ends at no session: an actor here, or a
    /// promise that settled to none.
    pub fn fromCapability(self: *Host, ref: capability.Ref) ?RemoteTarget {
        const end = capability_promise.chainEnd(self, ref) orelse return null;
        return switch (self.capabilities.resolve(end.ref) orelse return null) {
            .remote => |remote| .{ .peer_handle = remote.peer_handle, .kind = remote.far.kind },
            .local, .deferred => null,
        };
    }
};
