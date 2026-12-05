//! A loopback listener whose accept queue is full, for a dial that must stay
//! connecting. With a backlog of zero the kernel queues one connection, the
//! filler, and drops every later handshake. Linux only.

const std = @import("std");
const linux = std.os.linux;

pub const FullListener = struct {
    listener: i32,
    filler: i32,
    port: u16,

    pub fn open() !FullListener {
        const listener: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        errdefer _ = linux.close(listener);
        var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(listener, @ptrCast(&address), len)));
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(listener, 0)));
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(listener, @ptrCast(&address), &len)));

        const filler: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0));
        errdefer _ = linux.close(filler);
        _ = linux.connect(filler, @ptrCast(&address), len); // tolerant: the poll below reads the outcome
        var poll_fds = [_]linux.pollfd{.{ .fd = filler, .events = linux.POLL.OUT, .revents = 0 }};
        if (linux.poll(&poll_fds, 1, 2_000) != 1) return error.FillerNeverConnected;
        return .{ .listener = listener, .filler = filler, .port = std.mem.bigToNative(u16, address.port) };
    }

    pub fn close(self: FullListener) void {
        _ = linux.close(self.filler);
        _ = linux.close(self.listener);
    }
};
