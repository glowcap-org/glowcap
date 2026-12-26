//! Two C ABI handles can each own an I/O backend and be released in either
//! order. The younger one cancels a blocked call by signalling its thread, so
//! releasing the older must not put back the disposition it found.

const std = @import("std");
const posix = std.posix;

const c = @import("c_abi_shared");

var embedder_signals: std.atomic.Value(u32) = .init(0);

/// Counts, so an optimized build cannot fold it into the backend's own empty
/// handler and leave the two with one address.
fn embedderHandler(_: posix.SIG) callconv(.c) void {
    _ = embedder_signals.fetchAdd(1, .monotonic);
}

/// The address of the handler the process runs for `signal`.
fn installed(signal: posix.SIG) usize {
    var current: posix.Sigaction = undefined;
    posix.sigaction(signal, null, &current);
    return @intFromPtr(current.handler.handler);
}

test "both signal handlers survive either backend release order" {
    if (posix.Sigaction == void) return error.SkipZigTest;

    const embedder: posix.Sigaction = .{
        .handler = .{ .handler = embedderHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    for ([_]usize{ 0, 1 }) |first| {
        var io: posix.Sigaction = undefined;
        var pipe: posix.Sigaction = undefined;
        posix.sigaction(.IO, &embedder, &io);
        defer posix.sigaction(.IO, &io, null);
        posix.sigaction(.PIPE, &embedder, &pipe);
        defer posix.sigaction(.PIPE, &pipe, null);

        var backends = [_]std.Io.Threaded{
            try c.io_threads.init(std.testing.allocator),
            try c.io_threads.init(std.testing.allocator),
        };
        const cancel = installed(.IO);
        const broken_pipe = installed(.PIPE);
        for ([_]usize{ cancel, broken_pipe }) |handler| {
            try std.testing.expect(handler != @intFromPtr(&embedderHandler));
            try std.testing.expect(handler != @intFromPtr(posix.SIG.IGN));
            try std.testing.expect(handler != @intFromPtr(posix.SIG.DFL));
        }
        for ([_]usize{ first, 1 - first }) |index| {
            backends[index].deinit();
            try std.testing.expectEqual(cancel, installed(.IO));
            try std.testing.expectEqual(broken_pipe, installed(.PIPE));
        }
    }
}
