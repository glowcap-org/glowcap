//! Readiness to completion for the epoll backend: the one nonblocking
//! syscall a readiness event earns.
//!
//! epoll reports that a descriptor is ready, not that a transfer finished, so
//! `recv`, `accept`, and `send` attempt the transfer the pending operation
//! names, and `connectFailure` reads a finished connect's result. A null
//! completion means the descriptor would block: the operation stays armed,
//! because every submitted operation must still complete exactly once.
//! `epoll.zig` owns registration, the pending rows, and the wait.

const std = @import("std");
const linux = std.os.linux;

const completion = @import("loop.zig");
const BufferPool = @import("buffer_pool.zig").BufferPool;
const socket_tcp = @import("socket_tcp.zig");
const Pending = @import("readiness_pending.zig").Pending;

const Fd = linux.fd_t;
const tcp_os = socket_tcp.Os.linux;

pub fn recv(pool: *BufferPool, fd: Fd, user_data: u64) ?completion.Completion {
    const index = (pool.acquire() catch |err| return .{
        // A refused acquisition creates no lease, so no recycle is owed:
        // the receive fails once with the exact cause.
        .user_data = user_data,
        .result = -1,
        .failure = err,
    }) orelse return .{
        .user_data = user_data,
        .result = -1,
        .recv_no_buffer = true,
    };
    const buffer = pool.buffer(index);
    const result = linux.recvfrom(fd, buffer.ptr, buffer.len, linux.MSG.DONTWAIT, null, null);
    switch (linux.errno(result)) {
        .SUCCESS => {
            const count: usize = @intCast(result);
            if (count == 0) {
                pool.release(index);
                return .{ .user_data = user_data, .result = 0 };
            }
            return .{
                .user_data = user_data,
                .result = @intCast(count),
                .borrowed = .recv(buffer[0..count], index),
            };
        },
        .AGAIN, .INTR => {
            pool.release(index);
            return null;
        },
        else => |err| {
            pool.release(index);
            return .{
                .user_data = user_data,
                .result = -1,
                .failure = completion.failureFromErrno(err),
            };
        },
    }
}

/// Accept one connection with `flags` (`accept4`), and refuse it with the
/// exact cause when `TCP_NODELAY` cannot be set.
pub fn accept(fd: Fd, user_data: u64, flags: u32) ?completion.Completion {
    const result = linux.accept4(fd, null, null, flags);
    switch (linux.errno(result)) {
        .SUCCESS => {
            const accepted: Fd = @intCast(result);
            if (!socket_tcp.setNodelay(tcp_os, accepted)) {
                _ = linux.close(accepted);
                return .{
                    .user_data = user_data,
                    .result = -1,
                    .failure = error.SocketConfigurationFailed,
                    .failure_origin = .retired_arrival,
                };
            }
            return .{ .user_data = user_data, .result = accepted };
        },
        .AGAIN, .INTR => return null,
        else => |err| return .{
            .user_data = user_data,
            .result = -1,
            .failure = socket_tcp.acceptFailure(err),
        },
    }
}

pub fn send(fd: Fd, pending: Pending.Send) ?completion.Completion {
    const result = linux.sendto(
        fd,
        pending.bytes.ptr,
        pending.bytes.len,
        linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL,
        null,
        0,
    );
    return switch (linux.errno(result)) {
        .SUCCESS => .{ .user_data = pending.ud, .result = @intCast(result) },
        .AGAIN, .INTR => null,
        else => |err| .{
            .user_data = pending.ud,
            .result = -1,
            .failure = completion.failureFromErrno(err),
        },
    };
}

/// A connect's result once its descriptor is writable: null on success,
/// else the socket's pending error.
pub fn connectFailure(fd: Fd) ?anyerror {
    var socket_error: i32 = 0;
    var length: u32 = @sizeOf(i32);
    const result = linux.getsockopt(
        fd,
        linux.SOL.SOCKET,
        linux.SO.ERROR,
        std.mem.asBytes(&socket_error),
        &length,
    );
    if (linux.errno(result) != .SUCCESS) return error.GetsockoptFailed;
    return if (socket_error == 0)
        null
    else
        completion.failureFromErrno(@fromBackingInt(@intCast(socket_error)));
}
