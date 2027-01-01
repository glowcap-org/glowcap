//! Relay write admission remains authoritative when the carrier cannot flush.
//! A caller retries only bytes the stream has not adopted.

const std = @import("std");
const glowcap = @import("glowcap");
const net = glowcap.net;
const fixture = @import("../../support/relay_stream.zig");
const Stream = fixture.Stream;
const would_block = net.multiplexed_resident.would_block;

test "relay write admits a buffered prefix exactly once under carrier backpressure" {
    var buffer: [2048]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer) };
    var stream: Stream = undefined;
    fixture.initStream(&stream, &carrier);
    try std.testing.expectEqual(@as(isize, 3), stream.tryWriteSome("one"));
    try std.testing.expect(stream.hasPendingWrite());
    try std.testing.expectEqual(would_block, stream.tryWriteSome("two"));
    try std.testing.expectEqual(@as(usize, 9), carrier.writer.end);
    carrier.blocked = false;
    try std.testing.expectEqual(@as(isize, 3), stream.tryWriteSome("two"));
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expectEqual(@as(usize, 18), carrier.sent_len);
    for ([_][]const u8{ "one", "two" }, 0..) |payload, i| {
        const wire = carrier.sent[i * 9 ..][0..9];
        try std.testing.expectEqual(@as(u8, 0x82), wire[0]);
        try std.testing.expectEqual(@as(u8, 0x83), wire[1]);
        for (payload, 0..) |byte, j|
            try std.testing.expectEqual(byte, wire[6 + j] ^ wire[2 + j % 4]);
    }
    try std.testing.expectEqual(@as(?glowcap.foundation.FailureChain, null), stream.takeFailure());
}

const Ending = enum { partner_close, end_of_stream };
const Door = enum { shim, raw, nonblocking };

/// End the receive half one way, then write through one door. RFC 6455
/// section 5.5.1 forbids the data frame, so the door refuses it with
/// `Closed` and stages nothing.
fn expectRefusedAfter(ending: Ending, door: Door) !void {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .blocked = false, .ended = ending == .end_of_stream };
    carrier.reader = .fixed(switch (ending) {
        .partner_close => &.{ 0x88, 0 },
        .end_of_stream => &.{},
    });
    var stream: Stream = undefined;
    fixture.initStream(&stream, &carrier);
    var dest: [8]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expectEqual(@as(isize, if (ending == .partner_close) 6 else 0), stream.tryFlushPending());
    const sent = carrier.sent_len;

    try expectRefusedThrough(door, &stream, &carrier);
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expectEqual(sent, carrier.sent_len);
}

/// Write through one door and expect the refusal before anything is
/// flushed or staged, with `Closed` as the stream's failure. A lost Close of
/// ours held on the stream comes first, with `Closed` after it.
fn expectRefusedThrough(door: Door, stream: *Stream, carrier: *fixture.Backpressure) !void {
    const lost_close = stream.lost_close != null;
    const flushes = carrier.flushes;
    const staged = carrier.writer.end;
    switch (door) {
        .shim => {
            const source: net.relay.white_box.WsSource = .{ .rs = stream };
            try std.testing.expectError(error.WriteFailed, source.writeAll("data"));
        },
        .raw => {
            var raw: net.relay.RawConnection = .{ .stream = stream };
            try std.testing.expectError(error.WriteFailed, raw.writeAll("data"));
        },
        .nonblocking => try std.testing.expectEqual(@as(isize, -1), stream.tryWriteSome("data")),
    }
    try std.testing.expectEqual(flushes, carrier.flushes);
    try std.testing.expectEqual(staged, carrier.writer.end);
    const failure = stream.takeFailure().?;
    if (lost_close) {
        try std.testing.expectEqual(error.SendFailed, failure.cause);
        try std.testing.expectEqual(error.Closed, failure.secondary_cause.?);
    } else try std.testing.expectEqual(error.Closed, failure.cause);
}

test "relay shim write refuses application data once the receive half has ended" {
    for (std.enums.values(Ending)) |ending| try expectRefusedAfter(ending, .shim);
}

test "relay raw connection write refuses application data once the receive half has ended" {
    for (std.enums.values(Ending)) |ending| try expectRefusedAfter(ending, .raw);
}

test "relay nonblocking write refuses application data once the receive half has ended" {
    for (std.enums.values(Ending)) |ending| try expectRefusedAfter(ending, .nonblocking);
}

const CloseSend = enum { blocked, written, failed };

/// Stage our Close and leave it pending behind a blocked carrier, written,
/// or dropped with a failed send, then write through one door.
fn expectRefusedAfterClose(send: CloseSend, door: Door) !void {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{
        .writer = .fixed(&buffer),
        .blocked = send == .blocked,
        .fail_write = send == .failed,
    };
    var stream: Stream = undefined;
    fixture.initStream(&stream, &carrier);
    const progress = stream.tryClose();
    try std.testing.expectEqual(@as(@TypeOf(progress), if (send == .blocked) .wait_write else .wait_read), progress);
    try std.testing.expectEqual(@as(Stream.LocalClose, if (send == .blocked) .pending else .done), stream.local_close);
    try std.testing.expectEqual(send == .failed, stream.lost_close != null);
    try expectRefusedThrough(door, &stream, &carrier);
}

test "relay write doors refuse application data once our close is staged" {
    for (std.enums.values(CloseSend)) |send| {
        for (std.enums.values(Door)) |door| try expectRefusedAfterClose(send, door);
    }
}

test "relay nonblocking write after the receive half ended refuses before it flushes" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer) };
    var stream: Stream = undefined;
    fixture.initStream(&stream, &carrier);
    try std.testing.expectEqual(@as(isize, 3), stream.tryWriteSome("one"));
    try std.testing.expectEqual(false, try stream.nextDataFrame());
    try std.testing.expectEqual(.ended, stream.receive);
    try std.testing.expect(stream.hasPendingWrite());

    try expectRefusedThrough(.nonblocking, &stream, &carrier);
    try std.testing.expect(stream.hasPendingWrite());
}
