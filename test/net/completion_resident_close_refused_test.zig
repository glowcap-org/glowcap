//! The completion resident's drain over the epoll backend when that backend
//! refuses a close submission. Its close then drops the armed operations with
//! the descriptor, so the row they counted can never retire: the drain holds
//! to its bound and the resident latches the refusal for its owner. The
//! refusal is the backend's own allocator refusing to reserve the close's
//! completions.

const std = @import("std");
const builtin = @import("builtin");
const glowcap = @import("glowcap");

const net = glowcap.net;
const linux = std.os.linux;

const Backend = net.epoll_white_box.TestBackend;
const Resident = net.completion_resident.Resident(Backend, net.tcp.CompletionPolicy(Backend));

test "close refused: a drain whose close the backend refuses latches the cause of the stranded receive" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var resident = try Resident.init(std.testing.allocator, try Backend.init(failing.allocator(), 64, 8, 4096), .{});
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);

    const id = try resident.adopt(fds[0]);
    resident.resident().beforeWait(.park);
    const row = resident.conns.getPtr(id).?;
    try std.testing.expectEqual(@as(u8, 1), row.inflight);

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.TimedOut, resident.closeAndDrain(20));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), resident.failure);

    // The receive the backend dropped never completes. Release the rig.
    failing.fail_index = std.math.maxInt(usize);
    row.inflight = 0;
    try resident.closeAndDrain(20);
    resident.deinit();
}
