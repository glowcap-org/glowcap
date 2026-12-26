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

test "releasing the older of two I/O backends keeps the handler the younger cancels with" {
    if (posix.Sigaction == void) return error.SkipZigTest;

    const embedder: posix.Sigaction = .{
        .handler = .{ .handler = embedderHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var before: posix.Sigaction = undefined;
    posix.sigaction(.IO, &embedder, &before);
    defer posix.sigaction(.IO, &before, null);

    var older = c.io_threads.init(std.testing.allocator);
    var younger = c.io_threads.init(std.testing.allocator);
    const cancelling = installed(.IO);
    try std.testing.expect(cancelling != @intFromPtr(&embedderHandler));

    older.deinit();
    try std.testing.expectEqual(cancelling, installed(.IO));
    younger.deinit();
    try std.testing.expectEqual(cancelling, installed(.IO));
}
