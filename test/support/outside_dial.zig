//! A loopback connect from outside a completion backend, so the ring posts no
//! completion of its own for it, and a delayed dialer thread that makes one.

const std = @import("std");
const net = @import("glowcap").net;
const wait = @import("wait.zig");

const linux = std.os.linux;
const completion = net.completion;

/// A blocking loopback connect from outside the backend, so the ring posts no
/// completion of its own for it. Returns the connected descriptor.
pub fn connect(port: u16) !i32 {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    var addr: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

/// The longest the dialer can run past `wait.default_deadline_ms`: its opening
/// delay plus one blocking connect after the last sleep.
const dial_overrun_ms: i32 = 1_000;

/// How long a test waits on the backend for the dial's completion.
const dial_wait_ms: i32 = wait.accept_deadline_ms + dial_overrun_ms;

/// A delayed dial from outside the backend. The backend exposes no "poller has
/// parked" signal, so the delay is a sleep: it waits for the test thread to
/// reach its `poll`. A refused connect is recorded by cause and retried until
/// the test finishes or the shared deadline passes, and a connect that
/// succeeds clears the cause. The test's `poll` takes `dial_wait_ms`, so a
/// dialer that never connects ends the wait too, and `finish` then names the
/// cause of the last refusal.
pub const Dial = struct {
    const Cause = enum(u8) { none, socket_failed, connect_failed };

    port: u16,
    cause: std.atomic.Value(Cause) = .init(.none),
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    joined: bool = false,

    pub fn start(self: *Dial) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Dial) void {
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 150 * std.time.ns_per_ms }, null);
        var waited_ms: u64 = 0;
        while (!self.done.load(.acquire) and waited_ms < wait.default_deadline_ms) : (waited_ms += 50) {
            if (connect(self.port)) |fd| {
                _ = linux.nanosleep(&.{ .sec = 0, .nsec = 50 * std.time.ns_per_ms }, null);
                _ = linux.close(fd);
                self.cause.store(.none, .release);
                return;
            } else |err| {
                self.cause.store(switch (err) {
                    error.SocketFailed => .socket_failed,
                    error.ConnectFailed => .connect_failed,
                }, .release);
                _ = linux.nanosleep(&.{ .sec = 0, .nsec = 50 * std.time.ns_per_ms }, null);
            }
        }
    }

    /// Stop the dialer and report the cause of a dial that never connected.
    pub fn finish(self: *Dial) !void {
        self.done.store(true, .release);
        if (!self.joined) self.thread.join();
        self.joined = true;
        switch (self.cause.load(.acquire)) {
            .none => {},
            .socket_failed => return error.DialSocketFailed,
            .connect_failed => return error.DialConnectFailed,
        }
    }

    /// One bounded wait for the dial's completion. An empty wait stops the
    /// dialer first, so the failure is its recorded cause.
    pub fn reap(self: *Dial, backend: anytype, out: []completion.Completion) !void {
        const n = try backend.poll(out, dial_wait_ms);
        if (n == 1) return;
        try self.finish();
        return error.DialNeverCompleted;
    }
};
