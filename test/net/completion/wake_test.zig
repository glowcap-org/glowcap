//! The completion loop's wake seam: an initial submission failure is
//! transactional and exact, a rearm failure escapes the loop with its cause,
//! and shutdown cancels an idle armed recv, or a racing ready wake, before
//! backend teardown, running no handler.

const std = @import("std");
const builtin = @import("builtin");
const glowcap = @import("glowcap");

const tcp = glowcap.net.tcp;
const completion = glowcap.net.completion;
const no_dial = @import("../../support/no_dial_locator.zig");
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;

const backend_support = @import("cross_arm_backend.zig");
const CrossArmBackend = backend_support.CrossArmBackend;
const makeServerPeer = backend_support.makeServerPeer;

fn countWake(ctx: ?*anyopaque) void {
    const count: *usize = @ptrCast(@alignCast(ctx.?));
    count.* += 1;
}

test "completion wake: initial submission failure is transactional and exact" {
    const allocator = std.testing.allocator;
    CrossArmBackend.chunks = &.{};
    CrossArmBackend.eof_when_exhausted = false;
    CrossArmBackend.fail_wake_submit_at = 1;
    defer CrossArmBackend.fail_wake_submit_at = null;

    var loop = try completion.Loop(CrossArmBackend, no_dial.Unsupported).init(
        allocator,
        makeServerPeer,
        null,
        .{ .max_conns = 1 },
    );
    defer loop.deinit();

    var wake_count: usize = 0;
    try std.testing.expectError(error.WakeSubmitRefused, loop.armWake(99, &wake_count, countWake));
    try loop.closeAndDrain();
    try std.testing.expectEqual(@as(usize, 0), wake_count);
}

const WakeRunProbe = struct {
    count: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn wake(ctx: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        self.done.store(true, .release);
    }
};

test "completion wake: a refused rearm can be retried or retired without a cancel" {
    const nudge = [_]u8{1};
    CrossArmBackend.chunks = &.{ &nudge, &nudge };
    defer CrossArmBackend.chunks = &.{};
    CrossArmBackend.eof_when_exhausted = false;
    CrossArmBackend.fail_wake_submit_at = 2;
    defer CrossArmBackend.fail_wake_submit_at = null;

    for ([_]bool{ false, true }) |resume_loop| {
        var loop = try completion.Loop(CrossArmBackend, no_dial.Unsupported).init(
            std.testing.allocator,
            makeServerPeer,
            null,
            .{ .max_conns = 1 },
        );
        defer loop.deinit();

        var probe: WakeRunProbe = .{};
        try loop.armWake(99, &probe, WakeRunProbe.wake);
        try std.testing.expectError(error.WakeAlreadyRegistered, loop.armWake(99, &probe, WakeRunProbe.wake));
        try std.testing.expectError(error.WakeSubmitRefused, loop.runUntil(&probe.done, 0));
        try std.testing.expectEqual(1, probe.count);
        try std.testing.expectError(error.WakeAlreadyRegistered, loop.armWake(99, &probe, WakeRunProbe.wake));
        if (resume_loop) {
            probe.done.store(false, .release);
            try loop.runUntil(&probe.done, 0);
            try std.testing.expectEqual(2, probe.count);
        }
        // A failed submission gave shutdown no operation to cancel.
        CrossArmBackend.refuse_cancel = !resume_loop;
        defer CrossArmBackend.refuse_cancel = false;
        try loop.closeAndDrain();
        try std.testing.expectEqual(@as(usize, if (resume_loop) 4 else 2), loop.backend.wake_submit_count);
    }
}

test "completion wake: a refused receive buffer growth keeps the wake armed for the next signal" {
    const Backend = switch (builtin.target.os.tag) {
        .linux => glowcap.net.epoll_white_box.TestBackend,
        else => if (builtin.target.os.tag.isDarwin())
            glowcap.net.kqueue_white_box.TestBackend
        else
            return error.SkipZigTest,
    };
    var failing = FailingOnce.init(std.testing.allocator, std.math.maxInt(usize));
    var loop = try completion.Loop(Backend, tcp.DialResolver).init(
        failing.allocator(),
        makeServerPeer,
        null,
        .{ .max_conns = 1 },
    );
    defer loop.deinit();
    const channel = try glowcap.net.wake_channel.WakeChannel.open();
    defer channel.deinit();

    var probe: WakeRunProbe = .{};
    try loop.armWake(channel.read, &probe, WakeRunProbe.wake);
    _ = try channel.nudge();

    // The pool's lazy growth is the next allocation. Its refusal completes the
    // wake receive with `OutOfMemory`, which must not retire the wake: the
    // loop re-arms and the still-readable channel runs the handler.
    failing.fail_index = failing.alloc_index;
    try loop.runUntil(&probe.done, 5_000);
    try std.testing.expect(failing.induced);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expect(loop.wake == .armed);
    try std.testing.expectEqual(@as(usize, 1), loop.backend.buffer_pool.items.items.len);
    try loop.closeAndDrain();
}

test "completion wake: shutdown drains exactly the admitted operations in either order" {
    CrossArmBackend.chunks = &.{};
    CrossArmBackend.eof_when_exhausted = false;
    defer CrossArmBackend.refuse_cancel = false;
    for ([_]bool{ false, true }) |cancel_first| {
        var loop = try completion.Loop(CrossArmBackend, no_dial.Unsupported).init(
            std.testing.allocator,
            makeServerPeer,
            null,
            .{ .max_conns = 1, .listen = 0 },
        );
        defer loop.deinit();

        var wake_count: usize = 0;
        try loop.armWake(99, &wake_count, countWake);
        // Leave the receive outstanding across a refused cancellation, then
        // force the two completions into separate polls on the retry.
        loop.backend.cancel_first = cancel_first;
        loop.backend.poll_limit = 1;
        CrossArmBackend.refuse_cancel = true;
        CrossArmBackend.saw_bounded_poll = false;
        try std.testing.expectError(error.SubmissionQueueFull, loop.closeAndDrain());
        try std.testing.expect(CrossArmBackend.saw_bounded_poll);
        try std.testing.expect(loop.backend.pending_recv != null);

        CrossArmBackend.refuse_cancel = false;
        try loop.closeAndDrain();
        try std.testing.expectEqual(0, wake_count);
        try std.testing.expectEqual(1, loop.backend.wake_submit_count);
        try std.testing.expect(loop.backend.pending_recv == null);
        try std.testing.expectEqual(0, loop.backend.ready_len);
    }
}

test "completion wake: a ready wake racing shutdown runs no handler and does not rearm" {
    const allocator = std.testing.allocator;
    const nudge = [_]u8{1};
    CrossArmBackend.chunks = &.{&nudge};
    defer CrossArmBackend.chunks = &.{};
    CrossArmBackend.eof_when_exhausted = false;
    CrossArmBackend.refuse_cancel = true;
    defer CrossArmBackend.refuse_cancel = false;

    var loop = try completion.Loop(CrossArmBackend, no_dial.Unsupported).init(
        allocator,
        makeServerPeer,
        null,
        .{ .max_conns = 1, .listen = 0 },
    );
    defer loop.deinit();

    var wake_count: usize = 0;
    try loop.armWake(99, &wake_count, countWake);
    try std.testing.expectError(error.SubmissionQueueFull, loop.closeAndDrain());
    try loop.closeAndDrain();

    try std.testing.expectEqual(@as(usize, 0), wake_count);
    try std.testing.expect(loop.backend.pending_recv == null);
}
