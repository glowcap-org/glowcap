//! Newline-delimited messages from a descriptor, read without blocking past
//! the stop latch. Each wait polls for at most `signals.poll_ms`, so a client
//! that holds its end open and says nothing cannot keep the server alive after
//! a stop, and no other thread ever closes the descriptor this one reads.
const std = @import("std");
const signals = @import("../operability/signals.zig");

const posix = std.posix;

pub const Lines = struct {
    fd: posix.fd_t,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    /// Inside a line longer than `buf`, discarding up to its newline.
    skipping: bool = false,

    /// The next non-empty line, trimmed and owned by the caller, or null at
    /// end of stream or once a stop is requested. A line longer than `buf` is
    /// discarded through its newline and then refused as `MessageTooLong`, so
    /// the next call starts at a message boundary.
    pub fn next(self: *Lines, gpa: std.mem.Allocator) !?[]u8 {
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
                return try gpa.dupe(u8, trimmed);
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
            if (!try self.waitReadable()) return null;
            const n = try posix.read(self.fd, self.buf[self.end..]);
            // An unterminated last line is not a message.
            if (n == 0) return null;
            self.end += n;
        }
    }

    /// True once the descriptor is readable or hung up, false on a stop.
    fn waitReadable(self: *const Lines) !bool {
        var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
        while (!signals.stopRequested()) {
            if (try posix.poll(&fds, signals.poll_ms) != 0) return true;
        }
        return false;
    }
};
