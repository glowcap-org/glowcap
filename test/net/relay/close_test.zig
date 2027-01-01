//! The relay close: the drain over a fake stream, the close handshake on a
//! real stream over a scripted carrier, and the completion carrier's barrier.

const std = @import("std");
const glowcap = @import("glowcap");
const admission = @import("../../support/relay_admission.zig");
const fixture = @import("../../support/relay_stream.zig");

const foundation = glowcap.foundation;
const net = glowcap.net;
const relay_net = net.relay;
const admissionBackend = admission.admissionBackend;
const deinitAdmissionBackend = admission.deinitAdmissionBackend;
const openAdmissionRelay = admission.openAdmissionRelay;

const FakeReader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn buffered(self: *FakeReader) []const u8 {
        return self.bytes[self.pos..];
    }

    pub fn bufferedLen(self: *FakeReader) usize {
        return self.bytes.len - self.pos;
    }

    pub fn toss(self: *FakeReader, len: usize) void {
        self.pos += len;
    }
};

const FakeSource = struct {
    reader: *FakeReader,
    pending_write: bool = false,
    flush_result: isize = 0,
    fill: Fill = .would_block,

    const Fill = enum { progress, would_block, closed };

    pub fn tryFill(self: *FakeSource) error{ReadFailed}!Fill {
        return self.fill;
    }

    pub fn dropPendingWrite(self: *FakeSource) void {
        self.pending_write = false;
    }

    pub fn hasPendingWrite(self: *const FakeSource) bool {
        return self.pending_write;
    }

    pub fn tryFlush(self: *FakeSource) isize {
        return self.flush_result;
    }

    pub fn takeFailure(_: *FakeSource) ?foundation.FailureChain {
        return null;
    }
};

const FakeStream = struct {
    source: FakeSource,
    remaining: u64 = 0,
    receive: relay_net.white_box.Stream.Receive = .open,
    /// The drain runs once our Close has left.
    local_close: relay_net.white_box.Stream.LocalClose = .done,
    lost_close: ?foundation.FailureChain = null,
    failure: ?anyerror = null,

    const Step = enum { data, handled, closed };

    pub fn noteFailure(self: *FakeStream, err: anyerror) void {
        self.failure = self.failure orelse err;
    }

    pub fn noteSourceFailure(self: *FakeStream, err: anyerror) void {
        self.noteFailure(err);
    }

    pub fn noteFrameFailure(self: *FakeStream, err: anyerror) void {
        self.noteFailure(err);
    }

    pub fn applyFrame(self: *FakeStream, header: relay_net.FrameHeader, _: []const u8, _: anytype) error{WriteFailed}!Step {
        return switch (header.opcode) {
            .binary, .continuation => data: {
                self.remaining = header.len;
                break :data if (header.len == 0) .handled else .data;
            },
            .ping => control: {
                self.source.pending_write = true;
                break :control .handled;
            },
            .pong => .handled,
            .close => closed: {
                self.receive = .partner_closed;
                break :closed .closed;
            },
            else => unreachable,
        };
    }
};

test "clear-keyed-relay close discards in-flight data before the peer close" {
    const wire = [_]u8{ 0x82, 3, 'o', 'l', 'd', 0x88, 0 };
    var reader: FakeReader = .{ .bytes = &wire };
    var stream: FakeStream = .{ .source = .{ .reader = &reader } };

    try std.testing.expectEqual(.closed, relay_net.white_box.drainAfterLocalClose(&stream));
    try std.testing.expectEqual(wire.len, reader.pos);
    try std.testing.expectEqual(@as(u64, 0), stream.remaining);
    try std.testing.expectEqual(@as(?anyerror, null), stream.failure);
}

test "clear-keyed-relay close requests write readiness for a blocked pong" {
    const wire = [_]u8{ 0x89, 0 };
    var reader: FakeReader = .{ .bytes = &wire };
    var stream: FakeStream = .{
        .source = .{
            .reader = &reader,
            .flush_result = net.multiplexed_resident.would_block,
        },
    };

    try std.testing.expectEqual(.wait_write, relay_net.white_box.drainAfterLocalClose(&stream));
    try std.testing.expect(stream.source.pending_write);
    try std.testing.expectEqual(@as(?anyerror, null), stream.failure);
}

test "clear-keyed-relay close ignores a reply that cannot be written when the peer close follows" {
    const wire = [_]u8{ 0x89, 0, 0x88, 0 };
    var reader: FakeReader = .{ .bytes = &wire };
    var stream: FakeStream = .{ .source = .{ .reader = &reader, .flush_result = -1 } };

    try std.testing.expectEqual(.closed, relay_net.white_box.drainAfterLocalClose(&stream));
    try std.testing.expectEqual(@as(?anyerror, null), stream.failure);
    try std.testing.expect(!stream.source.pending_write);
}

test "clear-keyed-relay close ignores a lost reply when the stream ends at a frame boundary" {
    const wire = [_]u8{ 0x89, 0 };
    var reader: FakeReader = .{ .bytes = &wire };
    var stream: FakeStream = .{ .source = .{ .reader = &reader, .flush_result = -1, .fill = .closed } };

    try std.testing.expectEqual(.ended, relay_net.white_box.drainAfterLocalClose(&stream));
    try std.testing.expectEqual(@as(?anyerror, null), stream.failure);
    try std.testing.expect(!stream.source.pending_write);
}

test "clear-keyed-relay close reports truncation, not the lost reply, when the stream ends inside a frame" {
    const wire = [_]u8{ 0x89, 0, 0x82, 5, 'a' };
    var reader: FakeReader = .{ .bytes = &wire };
    var stream: FakeStream = .{ .source = .{ .reader = &reader, .flush_result = -1, .fill = .closed } };

    try std.testing.expectEqual(.failed, relay_net.white_box.drainAfterLocalClose(&stream));
    try std.testing.expectEqual(@as(?anyerror, error.Truncated), stream.failure);
}

test "clear-keyed-relay close drops every lost reply before the peer close" {
    const wire = [_]u8{ 0x89, 0, 0x89, 0, 0x88, 0 };
    var reader: FakeReader = .{ .bytes = &wire };
    var stream: FakeStream = .{ .source = .{ .reader = &reader, .flush_result = -1 } };

    try std.testing.expectEqual(.closed, relay_net.white_box.drainAfterLocalClose(&stream));
    try std.testing.expectEqual(wire.len, reader.pos);
    try std.testing.expectEqual(@as(?anyerror, null), stream.failure);
    try std.testing.expect(!stream.source.pending_write);
}

test "clear-keyed-relay read ends the stream cleanly when the echo of the partner's close cannot be written" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = fixture.Backpressure.failingWriter(&buffer) };
    carrier.reader = .fixed(&.{ 0x88, 0 });
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(false, try stream.nextDataFrame());
    try std.testing.expectEqual(.partner_closed, stream.receive);
    try std.testing.expectEqual(.done, stream.local_close);
    try std.testing.expect(stream.lost_close == null);
    try std.testing.expect(stream.failure == null);
}

test "clear-keyed-relay read ends the stream cleanly when the echo of the partner's close cannot be staged" {
    var buffer: [2]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = fixture.Backpressure.failingWriter(&buffer) };
    carrier.reader = .fixed(&.{ 0x88, 0 });
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(false, try stream.nextDataFrame());
    try std.testing.expectEqual(.done, stream.local_close);
    try std.testing.expect(stream.lost_close == null);
    try std.testing.expect(stream.failure == null);
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
}

test "clear-keyed-relay blocking flush drops the echo of the partner's close it cannot write" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = fixture.Backpressure.failingWriter(&buffer) };
    carrier.reader = .fixed(&.{ 0x88, 0 });
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);
    var dest: [8]u8 = undefined;

    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expect(stream.hasPendingWrite());
    try stream.flush();
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expect(stream.failure == null);
}

const partner_close = [_]u8{ 0x88, 0 };

fn closeStream(carrier: *fixture.Backpressure, stream: *fixture.Stream, buffer: *[64]u8, wire: []const u8) void {
    carrier.writer = .fixed(buffer);
    carrier.reader = .fixed(wire);
    fixture.initStream(stream, carrier);
}

test "clear-keyed-relay staged echo of the partner's close that fails to flush later is not the stream's failure" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .fail_write = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &partner_close);
    var dest: [8]u8 = undefined;

    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expect(stream.hasPendingWrite());
    try std.testing.expect(stream.tryFlushPending() >= 0);
    try std.testing.expect(!stream.hasPendingWrite());
    try std.testing.expect(stream.failure == null);
    try std.testing.expect(carrier.noted == null);
    try std.testing.expectEqual(.done, stream.local_close);
    try std.testing.expect(stream.lost_close == null);
    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
}

test "clear-keyed-relay close completes when the partner's close was read and our close cannot be written" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .fail_write = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &partner_close);
    var dest: [8]u8 = undefined;

    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
    try std.testing.expect(!stream.hasPendingWrite());
}

test "clear-keyed-relay close fails with the write when the stream ended without a close and ours cannot be written" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .fail_write = true, .ended = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &.{});
    var dest: [8]u8 = undefined;

    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expectEqual(.failed, stream.tryClose());
    try std.testing.expectEqual(error.SendFailed, stream.failure.?.cause);
}

test "clear-keyed-relay close completes when the stream ended without a close and ours is written" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .blocked = false, .ended = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &.{});
    var dest: [8]u8 = undefined;

    try std.testing.expectError(error.EndOfStream, stream.tryReadSome(&dest));
    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
    try std.testing.expectEqual(@as(u8, 0x88), carrier.sent[0]);
}

test "clear-keyed-relay close completes when the partner's close follows our close that cannot be written" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .fail_write = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &partner_close);

    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
    try std.testing.expect(stream.lost_close == null);
}

test "clear-keyed-relay close fails with the write when the stream ends without the partner's close" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .fail_write = true, .ended = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &.{});

    try std.testing.expectEqual(.failed, stream.tryClose());
    try std.testing.expectEqual(error.SendFailed, stream.failure.?.cause);
    try std.testing.expect(stream.lost_close == null);
}

const AfterLostReply = enum { partner_close, end_of_stream, read_failure };

/// Our Close leaves, the drain answers a ping, the pong would block, and on
/// the next entry its send fails. That lost pong is a reply, not our Close.
fn closeAfterLostReply(ending: AfterLostReply) !?glowcap.foundation.FailureChain {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{
        .writer = .fixed(&buffer),
        .sends = &.{ .sent, .blocked, .failed },
        .ended = ending == .end_of_stream,
        .fills = switch (ending) {
            .partner_close => &.{.{ .bytes = &partner_close }},
            .end_of_stream => &.{},
            .read_failure => &.{.{ .fail = error.ConnectionResetByPeer }},
        },
    };
    carrier.script(&.{ 0x89, 0 });
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(.wait_write, stream.tryClose());
    try std.testing.expectEqual(@as(usize, 6), carrier.sent_len);
    const verdict = stream.tryClose();
    try std.testing.expectEqual(@as(@TypeOf(verdict), if (ending == .read_failure) .failed else .complete), verdict);
    try std.testing.expect(!stream.hasPendingWrite());
    return stream.failure;
}

test "clear-keyed-relay close after a lost reply completes on the partner's close" {
    try std.testing.expect(try closeAfterLostReply(.partner_close) == null);
}

test "clear-keyed-relay close after a lost reply completes when the stream ends at a frame boundary" {
    try std.testing.expect(try closeAfterLostReply(.end_of_stream) == null);
}

test "clear-keyed-relay close after a lost reply fails with the read, naming no write" {
    const failure = (try closeAfterLostReply(.read_failure)).?;
    try std.testing.expectEqual(error.ConnectionResetByPeer, failure.cause);
    try std.testing.expectEqual(@as(u16, 0), failure.secondary_count);
}

const DrainFailure = enum { read_failure, truncation };

/// Our Close cannot be written, then the drain fails one way. The lost write
/// is the close's first failure and the drain's failure follows it.
fn closeLostThenDrainFails(failure: DrainFailure) !foundation.FailureChain {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{
        .writer = .fixed(&buffer),
        .fail_write = true,
        .ended = failure == .truncation,
        .fills = switch (failure) {
            .read_failure => &.{.{ .fail = error.ConnectionResetByPeer }},
            .truncation => &.{},
        },
    };
    carrier.script(switch (failure) {
        .read_failure => &.{},
        .truncation => &.{ 0x82, 5, 'a' },
    });
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(.failed, stream.tryClose());
    try std.testing.expectEqual(.done, stream.local_close);
    try std.testing.expect(stream.lost_close == null);
    return stream.failure.?;
}

test "clear-keyed-relay close fails with the lost write first when the drain read fails" {
    const failure = try closeLostThenDrainFails(.read_failure);
    try std.testing.expectEqual(error.SendFailed, failure.cause);
    try std.testing.expectEqual(error.ConnectionResetByPeer, failure.secondary_cause.?);
    try std.testing.expectEqual(@as(u16, 1), failure.secondary_count);
}

test "clear-keyed-relay close fails with the lost write first when the drain finds the stream truncated" {
    const failure = try closeLostThenDrainFails(.truncation);
    try std.testing.expectEqual(error.SendFailed, failure.cause);
    try std.testing.expectEqual(error.Truncated, failure.secondary_cause.?);
    try std.testing.expectEqual(@as(u16, 1), failure.secondary_count);
}

test "clear-keyed-relay close names the protocol cause of a malformed header met in the drain" {
    var buffer: [64]u8 = undefined;
    var carrier: fixture.Backpressure = .{ .writer = .fixed(&buffer), .blocked = false };
    carrier.script(&.{ 0xc2, 0 });
    var stream: fixture.Stream = undefined;
    fixture.initStream(&stream, &carrier);

    try std.testing.expectEqual(.failed, stream.tryClose());
    const failure = stream.failure orelse return error.TestExpectedProtocolCause;
    try std.testing.expectEqual(error.ProtocolViolation, failure.cause);
    try std.testing.expectEqual(@as(u16, 0), failure.secondary_count);
}

test "clear-keyed-relay close keeps an untaken read failure first when our close cannot be written" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .fail_write = true, .ended = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &.{ 0x82, 5 });
    var dest: [8]u8 = undefined;

    try std.testing.expectError(error.ReadFailed, stream.tryReadSome(&dest));
    try std.testing.expectEqual(.failed, stream.tryClose());
    try std.testing.expectEqual(error.Truncated, stream.failure.?.cause);
    try std.testing.expectEqual(error.SendFailed, stream.failure.?.secondary_cause.?);
}

test "clear-keyed-relay close completes when the transport goodbye fails after the partner's close" {
    var carrier: fixture.Backpressure = .{ .writer = undefined, .blocked = false, .fail_shutdown = true };
    var stream: fixture.Stream = undefined;
    var buffer: [64]u8 = undefined;
    closeStream(&carrier, &stream, &buffer, &partner_close);

    try std.testing.expectEqual(.complete, stream.tryClose());
    try std.testing.expect(stream.failure == null);
    try std.testing.expect(carrier.noted == null);
}

test "clear-keyed-relay partial application send gives way to one close frame" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);

    try backend.submitSend(9, fd, "payload");
    backend.platform.pending_send.?.result = 1;
    try backend.submitClose(10, fd);

    // The send is owed as soon as it is staged, and takes the one slot. The
    // partial platform send lands next pass, when the rest is submitted.
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 9), completions[0].user_data);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.send_submits);
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 2), backend.platform.send_submits);
    try std.testing.expect(backend.platform.pending_send != null);
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expect(backend.platform.pending_close != null);
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 10), completions[0].user_data);
}

test "clear-keyed-relay defers Loop shutdown until its WebSocket close drains" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);

    backend.shutdownFd(fd);
    try std.testing.expectEqual(@as(usize, 0), backend.platform.shutdown_calls);
    try backend.submitClose(11, fd);

    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    // The drained close shuts the socket down as it submits the socket's close.
    try std.testing.expectEqual(@as(usize, 1), backend.platform.shutdown_calls);
    try std.testing.expect(backend.platform.pending_close != null);
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 11), completions[0].user_data);
}

test "clear-keyed-relay shuts the socket down under a close whose close frame cannot be sent" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);

    // The relay answers nothing, so this receive stays armed on the socket.
    try backend.submitRecv(12, fd);
    backend.platform.fail_send = true;
    try backend.submitClose(13, fd);

    // A ring keeps that receive past the socket's close. Only the shutdown
    // ends it, so the close cannot leave without one.
    try std.testing.expectEqual(@as(usize, 1), backend.platform.close_submits);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.shutdown_calls);

    var completions: [2]net.completion.Completion = undefined;
    var close: ?net.completion.Completion = null;
    for (0..4) |_| {
        for (completions[0..try backend.poll(&completions, 0)]) |comp| {
            if (comp.user_data == 13) close = comp;
        }
    }
    const result = close orelse return error.MissingCloseCompletion;
    try std.testing.expectEqual(@as(i32, -1), result.result);
    try std.testing.expectEqual(error.SubmitFailed, result.failure.?);
}

test "clear-keyed-relay reports a failed close frame after a successful socket close" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);

    try backend.submitClose(13, fd);
    const write = backend.platform.pending_send.?;
    backend.platform.pending_send = .{ .user_data = write.user_data, .result = -1, .failure = error.BrokenPipe };
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 13), completions[0].user_data);
    try std.testing.expectEqual(@as(i32, -1), completions[0].result);
    try std.testing.expectEqual(error.BrokenPipe, completions[0].failure.?);
}

test "clear-keyed-relay shuts the socket down under a close its relay will not read" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);

    try backend.submitClose(11, fd);
    // The relay reads nothing, so the close frame's write stays in flight.
    const write = backend.platform.pending_send.?;
    backend.platform.pending_send = null;
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 0), backend.platform.shutdown_calls);
    // A waiting close bounds the sleep, so the loop wakes to end it.
    const wait = backend.waitBoundMs(-1);
    try std.testing.expect(wait >= 0 and wait <= relay_net.white_box.close_grace_ms);

    var conns = backend.conns.valueIterator();
    conns.next().?.*.close.grace_due_ms = 0;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 1), backend.platform.shutdown_calls);
    try std.testing.expectEqual(@as(i32, -1), backend.waitBoundMs(-1));

    // The shutdown fails the write, and the failure closes the socket.
    backend.platform.pending_send = .{ .user_data = write.user_data, .result = -1, .failure = error.BrokenPipe };
    var close: ?net.completion.Completion = null;
    for (0..4) |_| {
        if (try backend.poll(&completions, 0) == 1 and completions[0].user_data == 11) close = completions[0];
    }
    const result = close orelse return error.MissingCloseCompletion;
    try std.testing.expectEqual(@as(i32, -1), result.result);
    try std.testing.expectEqual(error.CloseTimedOut, result.failure.?);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

test "clear-keyed-relay shuts the socket down under a close whose answer to the relay's close is never read" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);

    // The relay sends its close and reads nothing, so the answer stays in
    // flight, and the receive is withheld until that answer leaves.
    try backend.submitRecv(12, fd);
    var relay_close = partner_close;
    try backend.platform.completeRecv(&relay_close);
    var completions: [2]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    const write = backend.platform.pending_send.?;
    backend.platform.pending_send = null;

    try backend.submitClose(13, fd);
    try std.testing.expectEqual(@as(usize, 0), backend.platform.shutdown_calls);
    const wait = backend.waitBoundMs(-1);
    try std.testing.expect(wait >= 0 and wait <= relay_net.white_box.close_grace_ms);

    var conns = backend.conns.valueIterator();
    conns.next().?.*.close.grace_due_ms = 0;
    _ = try backend.poll(&completions, 0);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.shutdown_calls);

    // The shutdown fails the write, and the failure closes the socket.
    backend.platform.pending_send = .{ .user_data = write.user_data, .result = -1, .failure = error.BrokenPipe };
    var settled = false;
    for (0..4) |_| {
        for (completions[0..try backend.poll(&completions, 0)]) |completion| {
            if (completion.user_data == 13) settled = true;
        }
    }
    try std.testing.expect(settled);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

test "close ownership: a failed wrapped close consumes the descriptor" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);
    backend.platform.close_result = -1;

    try backend.submitClose(10, fd);
    var completions: [1]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 10), completions[0].user_data);
    try std.testing.expectEqual(@as(i32, -1), completions[0].result);
    try std.testing.expectEqual(error.CloseFailed, completions[0].failure.?);
    try std.testing.expectEqual(@as(usize, 0), backend.platform.close_calls);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.close_submits);
    try std.testing.expectEqual(@as(usize, 0), backend.conns.count());
}

test "close ownership: a failed wrapped close waits for the pending receive" {
    var backend = try admissionBackend(std.testing.allocator);
    defer deinitAdmissionBackend(&backend);
    const fd = try openAdmissionRelay(&backend);
    const conn = backend.conns.get(1).?;

    try backend.submitRecv(53, fd);
    backend.platform.close_result = -1;
    backend.platform.close_before_recv = true;
    try backend.submitClose(54, fd);

    var completions: [2]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(u64, 53), completions[0].user_data);
    try std.testing.expect(conn.pending.get(.recv));
    try std.testing.expectEqual(.in_flight, conn.inner_close);

    try std.testing.expectEqual(@as(usize, 0), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 0), backend.platform.close_calls);
    try std.testing.expectEqual(.failed, conn.inner_close);

    backend.closeFd(fd);
    try std.testing.expectEqual(@as(usize, 0), backend.platform.close_calls);
    try std.testing.expectEqual(@as(usize, 1), backend.conns.count());

    try std.testing.expectEqual(@as(usize, 1), try backend.poll(&completions, 0));
    try std.testing.expectEqual(@as(usize, 0), backend.platform.close_calls);
    try std.testing.expectEqual(@as(usize, 1), backend.platform.close_submits);
    try std.testing.expectEqual(@as(u64, 54), completions[0].user_data);
    try std.testing.expectEqual(@as(i32, -1), completions[0].result);
    try std.testing.expectEqual(error.CloseFailed, completions[0].failure.?);
}
