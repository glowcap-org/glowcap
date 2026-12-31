//! Caller-owned out-of-band wake lifecycle (ADR-0014). The loop borrows the
//! descriptor. Shutdown drops the handler and drains exactly the operations
//! the backend admitted. A refused submission owns no completion.

const Completion = @import("../contract.zig").Completion;
const state = @import("state.zig");
const affinity = @import("affinity.zig");

pub fn Machine(comptime Self: type, comptime Types: type) type {
    const Fd = Types.Fd;
    const Channel = struct {
        fd: Fd,
        ctx: ?*anyopaque,
        handler: *const fn (?*anyopaque) void,
    };

    return union(enum) {
        idle,
        armed: Channel,
        rearm: Channel,
        cancel_due: Fd,
        draining_both,
        awaiting_recv,
        awaiting_cancel,

        /// Arm an ordinary recv on the caller-owned wake descriptor. Its
        /// completion runs `handler` on the loop thread and re-arms. The
        /// descriptor must outlive the loop's borrowed use (ADR-0014).
        /// A channel awaiting rearm still owns the registration.
        pub fn armWake(
            self: *Self,
            fd: Fd,
            ctx: ?*anyopaque,
            handler: *const fn (?*anyopaque) void,
        ) !void {
            affinity.assertOwnerOrUnclaimed(self);
            if (self.shutting_down or self.tearing_down) return error.ShuttingDown;
            if (self.wake != .idle) return error.WakeAlreadyRegistered;
            try submit(self, .{ .fd = fd, .ctx = ctx, .handler = handler });
        }

        fn submit(self: *Self, channel: Channel) !void {
            try self.backend.submitRecv(state.userData(.wake, 0), channel.fd);
            self.wake = .{ .armed = channel };
        }

        pub fn beginShutdown(self: *Self) void {
            self.wake = switch (self.wake) {
                .idle, .rearm => .idle,
                .armed => |channel| .{ .cancel_due = channel.fd },
                .cancel_due, .draining_both, .awaiting_recv, .awaiting_cancel => unreachable,
            };
        }

        /// Called before polling. Refusal leaves the same submission due.
        pub fn retry(self: *Self) !void {
            switch (self.wake) {
                .rearm => |channel| try submit(self, channel),
                .cancel_due => |fd| {
                    try self.backend.submitCancel(state.userData(.wake_cancel, 0), state.userData(.wake, 0), fd);
                    self.wake = .draining_both;
                },
                .idle, .armed, .draining_both, .awaiting_recv, .awaiting_cancel => {},
            }
        }

        pub fn onRecv(self: *Self, comp: Completion) !void {
            switch (self.wake) {
                .armed => |channel| {
                    // Under memory pressure the signal is still unread. Give
                    // the batch a chance to recycle buffers before retrying.
                    self.wake = .{ .rearm = channel };
                    if (comp.receiveMemoryPressure()) return;
                    if (comp.result <= 0) {
                        self.wake = .idle;
                        return;
                    }
                    channel.handler(channel.ctx);
                    try retry(self);
                },
                // If the receive beats submission, there is nothing to cancel.
                .cancel_due, .awaiting_recv => self.wake = .idle,
                .draining_both => self.wake = .awaiting_cancel,
                .idle, .rearm, .awaiting_cancel => unreachable,
            }
        }

        pub fn onCancel(self: *Self) void {
            self.wake = switch (self.wake) {
                .draining_both => .awaiting_recv,
                .awaiting_cancel => .idle,
                .idle, .armed, .rearm, .cancel_due, .awaiting_recv => unreachable,
            };
        }
    };
}
