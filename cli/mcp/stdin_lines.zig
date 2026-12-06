//! Newline-delimited messages from a descriptor. A wait for the next message
//! sleeps in the kernel until the descriptor is readable or hung up, the
//! caller's deadline passes, or a stop is requested. It never wakes on a timer
//! of its own, and no other thread ever closes the descriptor this one reads.
const std = @import("std");
const clock = @import("../operability/clock.zig");

const posix = std.posix;

/// What ended a call to `Lines.next`.
pub const Next = union(enum) {
    /// A whole non-empty line, trimmed and owned by the caller.
    line: []u8,
    /// The writer closed its end. An unterminated last line is not a message.
    end,
    /// The deadline passed before a line arrived.
    deadline,
    /// A stop was requested, by a signal or by any thread.
    stopped,
};

/// What ended one wait in the kernel.
const Wake = enum { readable, deadline, stopped };

pub const Lines = struct {
    fd: posix.fd_t,
    /// The stop pipe's read end from `signals.install`. The wait ends as
    /// `stopped` once it is readable.
    stop_fd: posix.fd_t,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    /// Inside a line longer than `buf`, discarding up to its newline.
    skipping: bool = false,

    /// The next non-empty line, or what ended the wait for it. `deadline_ms`
    /// is an instant on `clock.nowMs`, or null to wait without one. A line
    /// already buffered returns without waiting. A line longer than `buf` is
    /// discarded through its newline and then refused as `MessageTooLong`, so
    /// the next call starts at a message boundary. A buffered line returns
    /// even after a stop, and a stop wins over input that is ready in the
    /// same wait.
    pub fn next(self: *Lines, gpa: std.mem.Allocator, deadline_ms: ?i64) !Next {
        while (true) {
            if (std.mem.findScalar(u8, self.buf[self.start..self.end], '\n')) |i| {
                const line = self.buf[self.start .. self.start + i];
                self.start += i + 1;
                if (self.skipping) {
                    self.skipping = false;
                    return error.MessageTooLong;
                }
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                return .{ .line = try gpa.dupe(u8, trimmed) };
            }
            if (self.start > 0) {
                const held = self.end - self.start;
                @memmove(self.buf[0..held], self.buf[self.start..self.end]);
                self.end = held;
                self.start = 0;
            }
            if (self.end == self.buf.len) {
                self.skipping = true;
                self.end = 0;
            }
            switch (try self.waitReadable(deadline_ms)) {
                .readable => {},
                .deadline => return .deadline,
                .stopped => return .stopped,
            }
            const n = try posix.read(self.fd, self.buf[self.end..]);
            if (n == 0) return .end;
            self.end += n;
        }
    }

    /// Wait in the kernel for the descriptor, the deadline, or a stop, which
    /// makes `stop_fd` readable.
    fn waitReadable(self: *const Lines, deadline_ms: ?i64) !Wake {
        var fds = [_]posix.pollfd{
            .{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = self.stop_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        while (true) {
            const timeout: i32 = if (deadline_ms) |deadline| timeout: {
                const ms = deadline - clock.nowMs();
                if (ms <= 0) return .deadline;
                break :timeout @intCast(@min(ms, std.math.maxInt(i32)));
            } else -1;
            if (try posix.poll(&fds, timeout) == 0) continue;
            if (fds[1].revents != 0) return .stopped;
            return .readable;
        }
    }
};
