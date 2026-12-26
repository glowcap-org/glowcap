//! One active C relay listener's projected locator, lifecycle flags, and
//! claim-once terminal failure. Registration/retry remains owned by RawListener.

const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");
const net = @import("net");

pub fn State(comptime Runtime: type) type {
    return struct {
        const Self = @This();

        runtime: *Runtime,
        raw: net.relay.RawListener,
        locator: model.PeerLocator,
        route_id: u64,
        io_mutex: net.sync.SpinLock = .{},
        stopped: std.atomic.Value(bool) = .init(false),
        closed: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),
        /// Under the runtime lock. No reactor poll still borrows this listener.
        retired: bool = false,
        events: std.atomic.Value(u32) = .init(0),
        /// False from a published ACCEPT until the driver's next
        /// `finish_accept`, so an arrival it has not taken cannot wake the
        /// reactor again. A failed listener stays disarmed.
        accept_armed: std.atomic.Value(bool) = .init(true),
        failure_mutex: net.sync.SpinLock = .{},
        failure: ?foundation.FailureChain = null,

        /// Whether the reactor polls this listener's readiness now.
        pub fn polled(self: *const Self) bool {
            return !self.stopped.load(.acquire) and self.accept_armed.load(.acquire);
        }

        pub fn noteFailure(self: *Self, later: foundation.FailureChain) void {
            self.failure_mutex.lock();
            defer self.failure_mutex.unlock();
            foundation.latchFailure(&self.failure, later);
        }

        pub fn claimFailure(self: *Self) ?foundation.FailureChain {
            self.failure_mutex.lock();
            defer self.failure_mutex.unlock();
            const failure = self.failure;
            self.failure = null;
            return failure;
        }
    };
}

pub fn Setup(comptime Runtime: type, comptime Listener: type) type {
    return struct {
        runtime: *Runtime,
        raw: ?net.relay.RawListener,
        route_id: u64,
        state: Phase = .running,
        failure: ?net.netlayer.ListenFailure = null,
        listener: ?*Listener = null,
        announced: bool = false,

        pub const Phase = enum { running, succeeded, failed, cancelled, retired };
    };
}
