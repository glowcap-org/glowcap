//! Count operations across shutdown. The seal and count share one word
//! so a start either precedes the seal and must drain, or is refused.
//! The owner must still prevent calls from racing final handle release.

const std = @import("std");

const sealed_bit = @as(usize, 1) << (@bitSizeOf(usize) - 1);
const count_mask = sealed_bit - 1;

/// A worker that can poll for a short registration uses just the counter.
pub const Counter = struct {
    state: std.atomic.Value(usize) = .init(0),

    pub fn acquire(self: *Counter) error{ Closing, ConcurrencyUnavailable }!void {
        var state = self.state.load(.acquire);
        while (true) {
            // A full count is the last unsealed word.
            if (state >= count_mask)
                return if (state == count_mask) error.ConcurrencyUnavailable else error.Closing;
            state = self.state.cmpxchgWeak(state, state + 1, .acquire, .monotonic) orelse return;
        }
    }

    pub fn release(self: *Counter) void {
        const previous = self.state.fetchSub(1, .release);
        std.debug.assert(previous & count_mask != 0);
    }

    /// Only the first closer owns the shutdown wake.
    pub fn seal(self: *Counter) bool {
        return self.state.fetchOr(sealed_bit, .acq_rel) & sealed_bit == 0;
    }

    pub fn isSealed(self: *const Counter) bool {
        return self.state.load(.acquire) & sealed_bit != 0;
    }

    pub fn active(self: *const Counter) usize {
        return self.state.load(.acquire) & count_mask;
    }
};

/// Calls that may block need a sleeping waiter. Only the last call after
/// shutdown takes the gate. New admissions and shutdown never wait on it.
pub const Barrier = struct {
    gate: std.Io.Mutex = .init,
    drained: std.Io.Condition = .init,
    counter: Counter = .{},

    pub fn acquire(self: *Barrier) bool {
        self.counter.acquire() catch |err| switch (err) {
            error.Closing, error.ConcurrencyUnavailable => return false,
        };
        return true;
    }

    pub fn beginShutdown(self: *Barrier) bool {
        return self.counter.seal();
    }

    pub fn release(self: *Barrier, io: std.Io) void {
        const word = &self.counter.state;
        var state = word.load(.acquire);
        while (state != (sealed_bit | 1)) {
            std.debug.assert(state & count_mask != 0);
            state = word.cmpxchgWeak(state, state - 1, .release, .acquire) orelse return;
        }
        // Sealed with one call left, the count cannot change under us.
        // Publish zero under the gate so wait cannot return and free the
        // barrier while this call still has a wake to send.
        self.gate.lockUncancelable(io);
        defer self.gate.unlock(io);
        word.store(sealed_bit, .release);
        self.drained.signal(io);
    }

    pub fn wait(self: *Barrier, io: std.Io) void {
        self.gate.lockUncancelable(io);
        defer self.gate.unlock(io);
        while (self.counter.active() != 0)
            self.drained.waitUncancelable(io, &self.gate);
    }
};
