//! SIGINT/SIGTERM drain for CLI services and finite product operations.
//!
//! A stop sets a latch and writes one byte to the stop pipe, whose read end
//! stays readable from then on. A wait that must end on a stop polls the end
//! `install` returns beside its own descriptor, so a stop from any thread or
//! signal ends it. Other long waits read the latch every `poll_ms` (chunked sleep,
//! `waitAcceptable`, `stepReadable`). Zig's threaded Io retries on EINTR and
//! treats accept-after-close `BADF` as a programmer panic, so a stop path must
//! not close a listen FD another thread is blocked in `accept` on.
const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;

/// Poll cadence for stop watches and interruptible serve/accept loops.
pub const poll_ms: i32 = 50;

pub const InstallError = error{ ProcessFdQuotaExceeded, SystemFdQuotaExceeded } || posix.UnexpectedError;

var g_stop = std.atomic.Value(bool).init(false);
/// The stop pipe's ends, or -1 before `install`. Both stay open for the life
/// of the process.
var g_stop_read = std.atomic.Value(posix.fd_t).init(-1);
var g_stop_write = std.atomic.Value(posix.fd_t).init(-1);

fn handleStop(_: posix.SIG) callconv(.c) void {
    // errno belongs to the code the signal interrupted, and the write may set it.
    const saved = if (builtin.link_libc) std.c._errno().* else {};
    defer if (builtin.link_libc) {
        std.c._errno().* = saved;
    };
    requestStop();
}

/// Open the stop pipe and install process-wide SIGINT/SIGTERM handlers once,
/// and return the pipe's read end, which a wait polls and never reads.
/// Idempotent. A verb calls it before it starts a thread, so on Darwin, where
/// the ends take close-on-exec after the pipe opens, no child can inherit them.
pub fn install() InstallError!posix.fd_t {
    const installed = g_stop_read.load(.seq_cst);
    if (installed != -1) return installed;
    const ends = try openStopPipe();
    if (g_stop_read.cmpxchgStrong(-1, ends[0], .seq_cst, .seq_cst)) |first| {
        // Another thread installed first, and stops reach its pipe.
        for (ends) |fd| closeFd(fd);
        return first;
    }
    g_stop_write.store(ends[1], .seq_cst);
    const act = posix.Sigaction{
        .handler = .{ .handler = handleStop },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.INT, &act, null);
    posix.sigaction(posix.SIG.TERM, &act, null);
    // A stop requested before the write end was published wrote no byte.
    if (g_stop.load(.seq_cst)) wake(ends[1]);
    return ends[0];
}

pub fn stopRequested() bool {
    return g_stop.load(.seq_cst);
}

/// Set the stop latch and make the stop pipe readable. Async-signal-safe.
pub fn requestStop() void {
    g_stop.store(true, .seq_cst);
    const fd = g_stop_write.load(.seq_cst);
    if (fd != -1) wake(fd);
}

fn wake(fd: posix.fd_t) void {
    const byte = [1]u8{1};
    switch (posix.errno(posix.system.write(fd, &byte, byte.len))) {
        .SUCCESS => {},
        // tolerant: a full pipe already holds a byte, so the read end is readable and no stop is lost.
        .AGAIN => {},
        // The process holds both ends open for its whole life.
        else => unreachable,
    }
}

fn openStopPipe() InstallError![2]posix.fd_t {
    var ends: [2]posix.fd_t = undefined;
    // Darwin has no pipe2, so its ends take close-on-exec right after.
    const has_pipe2 = builtin.target.os.tag == .linux;
    const rc = if (has_pipe2) posix.system.pipe2(&ends, .{ .CLOEXEC = true }) else posix.system.pipe(&ends);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        else => |err| return posix.unexpectedErrno(err),
    }
    errdefer for (ends) |fd| closeFd(fd);
    if (!has_pipe2) for (ends) |fd| try setFdFlags(fd, posix.F.SETFD, posix.FD_CLOEXEC);
    // A fresh pipe has no other status flags to keep.
    try setFdFlags(ends[1], posix.F.SETFL, @bitCast(posix.O{ .NONBLOCK = true }));
    return ends;
}

fn setFdFlags(fd: posix.fd_t, cmd: i32, flags: u32) InstallError!void {
    const rc = if (builtin.link_libc)
        std.c.fcntl(fd, cmd, @as(c_int, @bitCast(flags)))
    else
        std.os.linux.fcntl(fd, cmd, flags);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn closeFd(fd: posix.fd_t) void {
    // best-effort: no reader is left on this end, and a failed close loses one descriptor.
    _ = posix.system.close(fd);
}

/// Drain a finite operation on INT/TERM. The operation owns its cleanup and
/// returns only caller-scoped data. Cancellation waits for that cleanup and
/// observes the operation's actual result, including completion racing a signal.
pub fn interruptible(comptime Payload: type, io: std.Io, comptime operation: anytype, args: std.meta.ArgsTuple(@TypeOf(operation))) anyerror!Payload {
    _ = try install();
    const Event = union(enum) { finished: anyerror!Payload, stopped: std.Io.Cancelable!void };
    var buffer: [2]Event = undefined;
    var select = std.Io.Select(Event).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.stopped, waitForStop, .{io});
    try select.concurrent(.finished, operation, args);
    switch (try select.await()) {
        .finished => |result| return result,
        .stopped => |result| {
            try result;
            while (select.cancel()) |event| switch (event) {
                .finished => |finished| return finished,
                .stopped => {},
            };
            unreachable; // The operation publishes exactly one result.
        },
    }
}

fn waitForStop(io: std.Io) std.Io.Cancelable!void {
    while (!stopRequested()) try std.Io.sleep(io, .fromMilliseconds(poll_ms), .awake);
}

/// Test-only: close the stop pipe so the next `install` opens one, as in a
/// process that has not installed yet. No wait may be polling the pipe, and
/// the handlers stay installed.
pub fn uninstallForTest() void {
    if (!builtin.is_test) @compileError("uninstallForTest is for tests: it closes the process stop pipe");
    const write_end = g_stop_write.swap(-1, .seq_cst);
    const read_end = g_stop_read.swap(-1, .seq_cst);
    if (write_end != -1) closeFd(write_end);
    if (read_end != -1) closeFd(read_end);
}

/// Test-only: clear the stop latch and empty the stop pipe so hermetic cases
/// can re-arm. A failure to empty the pipe ends the test run.
pub fn resetForTest() void {
    if (!builtin.is_test) @compileError("resetForTest is for tests: it clears the process stop latch");
    g_stop.store(false, .seq_cst);
    const fd = g_stop_read.load(.seq_cst);
    if (fd == -1) return;
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    var buf: [64]u8 = undefined;
    while (true) {
        const ready = posix.poll(&fds, 0) catch |err| std.debug.panic("stop pipe poll: {t}", .{err});
        if (ready == 0) return;
        _ = posix.read(fd, &buf) catch |err| std.debug.panic("stop pipe read: {t}", .{err});
    }
}
