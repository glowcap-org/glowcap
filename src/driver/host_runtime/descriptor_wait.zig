//! The host's one descriptor wait, shared by the operational wait
//! (`pump.waitAnySource`, non-parking branch) and the terminal signal wait
//! (`step.waitForTerminalSignal`). The caller builds the rows in
//! `extra_fd_scratch` and this owns everything after: the raw poll, the pacing
//! of a temporary kernel refusal, and the precise hard result.
//!
//! A refused poll (`SystemResources`) is paced work, not a fault. The kernel
//! gives memory back as other work finishes, so the wait rests for at most the
//! caller's bound and `actions.memory_retry_ms`, then lets the caller go round
//! again. The refusal arms one due (`descriptor_refusal_due_ms`) that holds the
//! poll off as well as the rest, so a caller that returns at once, such as a
//! zero-timeout step, makes no raw descriptor poll until the due. It still
//! reads the clock and, on the stepped face, queries the ready set (`epoll_wait`
//! or `kevent`) in zero time. It serves an already-ready resident or wake
//! before resting. Every other failure is hard: it latches (`failures.latchTerminal`)
//! and returns its exact cause.

const std = @import("std");

const net = @import("net");

const actions = @import("actions.zig");
const providers = @import("providers.zig");
const runtime = @import("../host_runtime.zig");

const HostRuntime = runtime.HostRuntime;

/// The time until which the selected owner can wait. A poll is an explicit
/// request to examine descriptors without sleeping.
pub const Wait = union(enum) {
    poll,
    forever,
    deadline: i64,

    pub fn forDuration(now_ms: i64, duration_ms: i32) Wait {
        if (duration_ms < 0) return .forever;
        if (duration_ms == 0) return .poll;
        return .{ .deadline = now_ms +| duration_ms };
    }

    pub fn sooner(self: Wait, deadline: ?i64) Wait {
        const candidate = deadline orelse return self;
        return switch (self) {
            .poll => self,
            .forever => .{ .deadline = candidate },
            .deadline => |current| .{ .deadline = @min(current, candidate) },
        };
    }

    /// What is left of the wait at `now_ms`. Only a deadline reads it, so a
    /// caller holding no reading for a poll or an unbounded wait passes null.
    pub fn remaining(self: Wait, now_ms: ?i64) i32 {
        return switch (self) {
            .poll => 0,
            .forever => -1,
            .deadline => |deadline| @intCast(@min(@max(0, deadline -| now_ms.?), std.math.maxInt(i32))),
        };
    }
};

const Mode = enum {
    /// Rows are the residents in rotation, then the mailbox and ready wakes.
    /// Pressure may select a ready row from the ready set.
    operational,
    /// Rows are the mailbox and ready wakes alone. Pressure only rests, and
    /// the operational set is never examined.
    terminal,
};

const Result = union(enum) {
    /// The row at this index is ready, as `net.waitAnyDescriptor` reports it.
    ready: usize,
    /// The wait ran its whole bound with nothing ready.
    timeout,
    /// The descriptor retry is due before the selected wait ends.
    paced,
};

const Error = net.WaitError || net.readiness.QueryError || error{Canceled};

/// Members the ready set can hold at once: every resident's readiness
/// descriptor, every `watchFd` descriptor, and the two wakes
/// (`providers.wait_signal_rows`). A late mailbox is inside that bound.
fn members(residents: usize, listeners: usize) usize {
    return residents + listeners + providers.wait_signal_rows;
}

/// Reserve the stepped face's query rows before a registration that would
/// outgrow the stack buffer publishes anything to the kernel. The blocking
/// face keeps no set.
pub fn reserveQuery(self: *HostRuntime, residents: usize, listeners: usize) !void {
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| try stepped.ready_query.reserve(self.allocator, members(residents, listeners)),
    }
}

/// Wait for a row of `extra_fd_scratch` to be ready, for at most `timeout_ms`
/// (negative waits forever, zero never blocks and never rests).
/// With no row nothing but the caller's I/O task can end the wait sooner, so
/// it sleeps for the bound and a cancellation returns `Canceled`. That is the
/// only way this wait reports one.
///
/// A due armed by a refusal stands for the kernel as well as for the rest: while
/// it is in the future the poll is not issued at all, and the wait takes the
/// cold path of selecting from the ready set (operational only) and resting to
/// the due. At or after the due the poll runs once. It clears the due on
/// success and arms the next on a fresh refusal. The wait measures from
/// `sampled_ms`, the caller's reading taken after its last flush, attempt, or
/// wait. A caller holding none passes null, and the wait then reads the clock
/// once at entry if a deadline or a live due needs it. Either way the deadline
/// the bound names survives a refusal, a cold query, and a rest that returns
/// early.
pub fn wait(self: *HostRuntime, mode: Mode, limit: Wait, sampled_ms: ?i64) Error!Result {
    const rows = self.extra_fd_scratch.items.len;
    if (rows == 0) {
        const budget = limit.remaining(if (limit == .deadline) sampled_ms orelse net.clock.nowMs(self.io) else null);
        if (budget == 0) return .timeout;
        const sleep_ms = if (budget < 0) std.math.maxInt(i32) else budget;
        try std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(sleep_ms), .awake);
        return .timeout;
    }
    // Admission reserved these rows (`providers.reserveWaitScratch`).
    std.debug.assert(rows <= self.poll_scratch.capacity);
    self.poll_scratch.items.len = rows;
    const armed_ms = self.descriptor_refusal_due_ms;
    const now_ms = sampled_ms orelse if (limit == .deadline or armed_ms != null) net.clock.nowMs(self.io) else null;
    const timeout_ms = limit.remaining(now_ms);
    if (armed_ms) |due_ms| if (due_ms > now_ms.?) return cold(self, mode, limit, due_ms);
    const ready = net.waitAnyDescriptor(self.poll_scratch.items, timeout_ms, self.extra_fd_scratch.items) catch |err| switch (err) {
        error.SystemResources => {
            const due_ms = net.clock.nowMs(self.io) +| actions.memory_retry_ms;
            self.descriptor_refusal_due_ms = due_ms;
            return cold(self, mode, limit, due_ms);
        },
        else => |hard| return failed(self, hard),
    };
    self.descriptor_refusal_due_ms = null;
    return if (ready) |index| .{ .ready = index } else .timeout;
}

/// A hard failure ends the wait. It latches before it surfaces, so a caller
/// that drops the result still leaves the cause on the runtime. A terminal
/// wait's cause chains behind the retained primary.
fn failed(self: *HostRuntime, cause: Error) Error {
    self.noteTerminalFailure(cause);
    return cause;
}

/// A live refusal deadline paces descriptor polling. A stepped owner still
/// selects any row already ready. Both its query and the rest count against
/// the same deadline as the original wait.
fn cold(self: *HostRuntime, mode: Mode, limit: Wait, due_ms: i64) Error!Result {
    if (mode == .operational) if (try selected(self)) |index| return .{ .ready = index };
    if (limit == .poll) return .timeout;
    const queried_ms = net.clock.nowMs(self.io);
    const budget = limit.remaining(queried_ms);
    if (budget == 0) return .timeout;
    const until_due = due_ms -| queried_ms;
    if (until_due <= 0) return .paced;
    rest(self, @intCast(@min(until_due, if (budget < 0) std.math.maxInt(i32) else budget)));
    return if (limit == .deadline and limit.remaining(net.clock.nowMs(self.io)) == 0) .timeout else .paced;
}

/// The first row, in rows order, the ready set reports ready now: the
/// resident rotation first, then the mailbox and ready wakes. A foreign
/// `watchFd` descriptor belongs to the embedder and is never a row. Null on
/// the blocking face, which keeps no set.
fn selected(self: *HostRuntime) Error!?usize {
    const stepped = switch (self.drive) {
        .blocking => return null,
        .stepped => |*stepped| stepped,
    };
    const total = members(self.residents.items.len, self.listener_fds.items.len);
    return stepped.ready_query.firstReady(&stepped.ready_set, total, self.extra_fd_scratch.items) catch |err| failed(self, err);
}

/// Sleep `ms` with cancellation held off for exactly that long, as the poll it
/// replaces could not be cancelled. A sleep that ends early is an early
/// return, never a failure: the caller goes round again.
fn rest(self: *HostRuntime, ms: i32) void {
    if (ms <= 0) return;
    const prior = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(prior);
    std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(ms), .awake) catch |err| switch (err) {
        // tolerant: protection is blocked, so this arm is only a contract
        // violation by a custom `Io`, and an early return costs one re-poll.
        error.Canceled => {},
    };
}
