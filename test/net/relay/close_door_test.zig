//! The relay close met at every door: the driver's flushes and reads between
//! two `tryClose` calls decide our Close and the replies after it as
//! `tryClose` does, on a real stream over a scripted carrier.

const std = @import("std");
const glowcap = @import("glowcap");
const fixture = @import("../../support/relay_stream.zig");
const handshake = @import("../../support/handshake.zig");

const foundation = glowcap.foundation;
const net = glowcap.net;

const partner_close = [_]u8{ 0x88, 0 };
const ping = [_]u8{ 0x89, 0 };

test "clear-keyed-relay close is clean when the driver wrote our close and a later pong cannot be written" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .sends = &.{ .blocked, .sent, .failed }, .ended = true };
    carrier.script(&.{});
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);
    var dest: [8]u8 = undefined;

    try std.testing.expectEqual(.wait_write, stream.tryClose());
    try std.testing.expectEqual(@as(isize, 6), stream.tryFlushPending());
    carrier.fills = &.{.{ .bytes = &ping }};
    try std.testing.expectError(error.WouldBlock, stream.tryReadSome(&dest));
    try std.testing.expect(stream.hasPendingWrite());
    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
    try std.testing.expect(stream.lost_close == null);
}

const Ending = enum { partner_close, end_of_stream };

/// Our Close blocks in `tryClose`, its send fails in the driver's flush, and
/// the next `tryClose` reads how the stream ends.
fn closeLostInDriverFlush(ending: Ending) !?foundation.FailureChain {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{
        .writer = .fixed(&buffer),
        .sends = &.{ .blocked, .failed },
        .ended = ending == .end_of_stream,
    };
    carrier.script(switch (ending) {
        .partner_close => &partner_close,
        .end_of_stream => &.{},
    });
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(.wait_write, stream.tryClose());
    try std.testing.expectEqual(@as(isize, 0), stream.tryFlushPending());
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expect(stream.failure == null);
    const progress = stream.tryClose();
    try std.testing.expectEqual(@as(@TypeOf(progress), if (ending == .partner_close) .complete else .failed), progress);
    try std.testing.expect(stream.lost_close == null);
    return stream.failure;
}

test "clear-keyed-relay close is clean when the driver's flush loses our close and the partner's close follows" {
    try std.testing.expect(try closeLostInDriverFlush(.partner_close) == null);
}

test "clear-keyed-relay close fails with the driver's lost write first when the stream ends" {
    const failure = (try closeLostInDriverFlush(.end_of_stream)).?;
    try std.testing.expectEqual(error.SendFailed, failure.cause);
    try std.testing.expectEqual(@as(u16, 0), failure.secondary_count);
}

const Door = enum { blocking, nonblocking };

/// Our Close is written, a ping read with the receive half open stages a
/// pong, and one flush door meets its failed send.
fn replyAfterCloseFails(door: Door) !void {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{
        .writer = switch (door) {
            .blocking => fixture.Backpressure.failingWriter(&buffer),
            .nonblocking => .fixed(&buffer),
        },
        .sends = &.{ .sent, .failed },
    };
    carrier.script(&.{});
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);
    var dest: [8]u8 = undefined;

    try std.testing.expectEqual(.wait_read, stream.tryClose());
    carrier.fills = &.{.{ .bytes = &ping }};
    try std.testing.expectError(error.WouldBlock, stream.tryReadSome(&dest));
    try std.testing.expect(stream.hasPendingWrite());
    switch (door) {
        .blocking => try stream.flush(),
        .nonblocking => try std.testing.expectEqual(@as(isize, 0), stream.tryFlushPending()),
    }
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expectEqual(.open, stream.receive);
    try std.testing.expect(stream.failure == null);
    try std.testing.expect(stream.lost_close == null);
}

test "clear-keyed-relay blocking flush drops a pong after our close that cannot be written" {
    try replyAfterCloseFails(.blocking);
}

test "clear-keyed-relay nonblocking flush drops a pong after our close that cannot be written" {
    try replyAfterCloseFails(.nonblocking);
}

test "clear-keyed-relay read of the partner's close between two tryClose calls drops our lost close" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .fail_write = true };
    carrier.script(&.{});
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);
    var dest: [8]u8 = undefined;

    try std.testing.expectEqual(.wait_read, stream.tryClose());
    try std.testing.expect(stream.lost_close != null);
    carrier.fills = &.{.{ .bytes = &partner_close }};
    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expect(stream.lost_close == null);
    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
}

test "clear-keyed-relay stream destroyed before its close finishes reports our lost close first" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .fail_write = true };
    carrier.script(&.{});
    const stream = try fixture.createStream(&carrier);

    try std.testing.expectEqual(.wait_read, stream.tryClose());
    const failure = stream.destroy() orelse return error.TestExpectedLostClose;
    try std.testing.expectEqual(error.SendFailed, failure.cause);
    try std.testing.expectEqual(@as(u16, 0), failure.secondary_count);
}

test "clear-keyed-relay close holds our close as lost when its re-entry flush fails" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .sends = &.{ .blocked, .failed } };
    carrier.script(&.{});
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(.wait_write, stream.tryClose());
    try std.testing.expectEqual(.wait_read, stream.tryClose());
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expect(stream.failure == null);
    try std.testing.expectEqual(error.SendFailed, stream.lost_close.?.cause);
}

/// A `Connection` whose close transaction is the real stream's, so
/// `closeGracefully` runs against the stream's own `tryClose` and `takeFailure`.
const Joined = struct {
    stream: *fixture.Stream,

    fn close(_: *anyopaque) void {}
    fn socket(_: *anyopaque) ?std.Io.net.Socket.Handle {
        return null;
    }
    fn tryClose(ctx: *anyopaque) net.ConnectionCloseProgress {
        const self: *Joined = @ptrCast(@alignCast(ctx));
        return self.stream.tryClose();
    }
    fn take(ctx: *anyopaque) ?foundation.FailureChain {
        const self: *Joined = @ptrCast(@alignCast(ctx));
        return self.stream.takeFailure();
    }
};

/// Run `closeGracefully` at an already passed deadline over a stream whose
/// partner sends nothing.
fn closeAtDeadline(carrier: *fixture.Backpressure) !?foundation.FailureChain {
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, carrier);
    var joined: Joined = .{ .stream = &stream };
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var peer = handshake.stubPeer(std.testing.allocator);
    defer peer.deinit();
    var reader = std.Io.Reader.fixed("");
    var storage: [1]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    var conn = net.Connection.init(threaded.io(), &peer, &reader, &writer, .{
        .ctx = &joined,
        .close_fn = Joined.close,
        .try_close_fn = Joined.tryClose,
        .socket_handle_fn = Joined.socket,
        .take_failure_fn = Joined.take,
    });
    return conn.closeGracefully(0);
}

test "clear-keyed-relay close at the deadline fails with our lost close first and the timeout after it" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .fail_write = true };
    carrier.script(&.{});

    const failure = (try closeAtDeadline(&carrier)).?;
    try std.testing.expectEqual(error.SendFailed, failure.cause);
    try std.testing.expectEqual(error.CloseTimedOut, failure.secondary_cause.?);
    try std.testing.expectEqual(@as(u16, 1), failure.secondary_count);
}

test "clear-keyed-relay close at the deadline is the timeout alone when nothing was lost" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer) };
    carrier.script(&.{});

    const failure = (try closeAtDeadline(&carrier)).?;
    try std.testing.expectEqual(error.CloseTimedOut, failure.cause);
    try std.testing.expectEqual(@as(u16, 0), failure.secondary_count);
}

test "clear-keyed-relay taking the failure hands out our lost close once and destroy adds nothing" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .fail_write = true };
    carrier.script(&.{});
    const stream = try fixture.createStream(&carrier);

    try std.testing.expectEqual(.wait_read, stream.tryClose());
    const failure = stream.takeFailure().?;
    try std.testing.expectEqual(error.SendFailed, failure.cause);
    try std.testing.expect(stream.takeFailure() == null);
    try std.testing.expect(stream.destroy() == null);
}

const OpenDoor = enum { flush, try_flush_pending, try_write_some, blocking_pong };

/// A session that is not closing: `receive` open and no Close staged. One
/// flush door meets a hard send failure, which is the stream's, and the bytes
/// it could not send stay pending.
fn failedFlushWhileOpen(door: OpenDoor) !void {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{
        .writer = switch (door) {
            .flush, .blocking_pong => fixture.Backpressure.failingWriter(&buffer),
            .try_flush_pending, .try_write_some => .fixed(&buffer),
        },
        .fail_write = true,
    };
    carrier.script(if (door == .blocking_pong) &ping else &.{});
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    switch (door) {
        .flush => {
            try stream.writeData("data");
            try std.testing.expectError(error.WriteFailed, stream.flush());
        },
        .try_flush_pending => {
            try stream.writeData("data");
            try std.testing.expectEqual(@as(isize, -1), stream.tryFlushPending());
        },
        .try_write_some => try std.testing.expectEqual(@as(isize, -1), stream.tryWriteSome("data")),
        .blocking_pong => try std.testing.expectError(error.ReadFailed, stream.nextDataFrame()),
    }
    try std.testing.expect(stream.hasPendingWrite());
    try std.testing.expectEqual(.open, stream.receive);
    try std.testing.expectEqual(.none, stream.local_close);
    try std.testing.expect(stream.lost_close == null);
    const failure = stream.takeFailure().?;
    const expected: anyerror = if (door == .try_flush_pending or door == .try_write_some) error.SendFailed else error.WriteFailed;
    try std.testing.expectEqual(expected, failure.cause);
    try std.testing.expect(stream.takeFailure() == null);
}

test "clear-keyed-relay blocking flush on an open session fails with the write and keeps its bytes" {
    try failedFlushWhileOpen(.flush);
}

test "clear-keyed-relay nonblocking flush on an open session fails with the write and keeps its bytes" {
    try failedFlushWhileOpen(.try_flush_pending);
}

test "clear-keyed-relay application write on an open session fails with the flush's write and keeps its bytes" {
    try failedFlushWhileOpen(.try_write_some);
}

test "clear-keyed-relay blocking pong on an open session fails the read with the write and keeps its bytes" {
    try failedFlushWhileOpen(.blocking_pong);
}

test "clear-keyed-relay blocking flush that loses our close holds it and the partner's close drops it" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = fixture.Backpressure.failingWriter(&buffer) };
    carrier.script(&.{});
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);
    var dest: [8]u8 = undefined;

    try stream.writeFrame(.close, &.{});
    try std.testing.expectEqual(.pending, stream.local_close);
    try stream.flush();
    try std.testing.expectEqual(.done, stream.local_close);
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expectEqual(error.WriteFailed, stream.lost_close.?.cause);
    try std.testing.expect(stream.failure == null);

    carrier.fills = &.{.{ .bytes = &partner_close }};
    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expect(stream.lost_close == null);
    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
}

test "clear-keyed-relay close fails with the held failure first when the stream ends and our close cannot be written" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .sends = &.{ .blocked, .failed } };
    carrier.script(&.{});
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(.wait_write, stream.tryClose());
    try std.testing.expectEqual(.pending, stream.local_close);
    stream.noteFailure(error.ConnectionResetByPeer);
    try std.testing.expectEqual(false, try stream.nextDataFrame());
    try std.testing.expectEqual(.ended, stream.receive);

    try std.testing.expectEqual(.failed, stream.tryClose());
    const failure = stream.failure.?;
    try std.testing.expectEqual(error.ConnectionResetByPeer, failure.cause);
    try std.testing.expectEqual(error.SendFailed, failure.secondary_cause.?);
    try std.testing.expect(stream.lost_close == null);
}
