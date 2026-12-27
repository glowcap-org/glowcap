//! One active C relay listener's projected locator, lifecycle flags, and
//! claim-once terminal failure. Registration/retry remains owned by RawListener.

const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");
const net = @import("net");

pub fn State(comptime Runtime: type) type {
    return struct {
        const Self = @This();
        const Readiness = enum(u8) { armed, ready, announced };

        runtime: *Runtime,
        raw: net.relay.RawListener,
        locator: model.PeerLocator,
        route_id: u64,
        io_mutex: net.sync.SpinLock = .{},
        stopped: std.atomic.Value(bool) = .init(false),
        /// The reactor takes exclusive ownership of raw and failure while
        /// joining. Driver calls check this phase under io_mutex.
        io_state: enum { live, failed, joining, closed } = .live,
        /// Under the runtime lock. No reactor poll still borrows this listener.
        retired: bool = false,
        /// Only finish_accept rearms an announced arrival. Retirement
        /// replaces any arrival with one final notification.
        readiness: std.atomic.Value(Readiness) = .init(.armed),
        failure: ?foundation.FailureChain = null,

        /// Whether the reactor polls this listener's readiness now.
        pub fn polled(self: *const Self) bool {
            return !self.stopped.load(.acquire) and self.readiness.load(.acquire) == .armed;
        }

        /// Stop withdraws even an arrival the reactor was still publishing.
        /// The runtime lock orders stop and retirement with both drain and
        /// the check for records left after a short drain.
        pub fn pendingLocked(self: *const Self) ?enum { accept, listen } {
            if (self.readiness.load(.acquire) != .ready) return null;
            if (!self.stopped.load(.acquire)) return .accept;
            return if (self.retired) .listen else null;
        }

        pub fn publish(self: *Self) void {
            self.readiness.store(.ready, .release);
            self.runtime.signalReady();
        }

        pub fn noteFailure(self: *Self, later: foundation.FailureChain) void {
            foundation.latchFailure(&self.failure, later);
        }

        pub fn claimFailure(self: *Self) ?foundation.FailureChain {
            const failure = self.failure;
            self.failure = null;
            return failure;
        }
    };
}

pub fn Setup(comptime Listener: type) type {
    return struct {
        raw: ?net.relay.RawListener,
        route_id: u64,
        state: Phase = .running,
        failure: ?net.netlayer.ListenFailure = null,
        listener: ?*Listener = null,
        announced: bool = false,

        pub const Phase = enum { running, succeeded, cancelled, retired };
    };
}
