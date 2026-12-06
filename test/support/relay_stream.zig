//! A relay stream over a carrier whose write window a test controls.

const std = @import("std");
const glowcap = @import("glowcap");
const net = glowcap.net;
pub const Stream = net.relay.white_box.Stream;
const Carrier = net.relay.white_box.carrier.Stream;
const would_block = net.multiplexed_resident.would_block;

pub const Backpressure = struct {
    reader: std.Io.Reader = .fixed(&.{}),
    writer: std.Io.Writer,
    blocked: bool = true,
    sent: [64]u8 = undefined,
    sent_len: usize = 0,
    /// A hard send failure: `flush` returns -1 with `SendFailed` noted.
    fail_write: bool = false,
    /// A fill past the buffered input reports the end of the stream.
    ended: bool = false,
    /// A shutdown fails hard with `SendFailed` noted.
    fail_shutdown: bool = false,
    noted: ?glowcap.foundation.FailureChain = null,
    /// One outcome per fill, ahead of `ended`: bytes the fill appends to
    /// the input, or a read failure with that cause noted.
    fills: []const FillStep = &.{},
    /// One outcome per flush with bytes pending, ahead of `blocked` and
    /// `fail_write`.
    sends: []const SendStep = &.{},
    /// Every call to `try_flush`, with or without bytes pending.
    flushes: usize = 0,
    input: [64]u8 = undefined,

    pub const FillStep = union(enum) { bytes: []const u8, fail: anyerror };
    pub const SendStep = enum { sent, blocked, failed };

    /// Read from storage that scripted fills extend, starting with `initial`.
    pub fn script(self: *@This(), initial: []const u8) void {
        self.reader = .fixed(&self.input);
        @memcpy(self.input[0..initial.len], initial);
        self.reader.end = initial.len;
    }

    /// A writer whose every drain fails, so a blocking flush fails hard.
    pub fn failingWriter(buffer: []u8) std.Io.Writer {
        return .{ .vtable = &.{ .drain = failingDrain }, .buffer = buffer };
    }

    fn failingDrain(_: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
        return error.WriteFailed;
    }

    fn flush(ctx: *anyopaque) isize {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.flushes += 1;
        const bytes = self.writer.buffered();
        if (bytes.len == 0) return 0;
        const step: SendStep = if (self.sends.len != 0) next: {
            defer self.sends = self.sends[1..];
            break :next self.sends[0];
        } else if (self.fail_write) .failed else if (self.blocked) .blocked else .sent;
        if (step == .failed) {
            self.noted = .init(error.SendFailed);
            return -1;
        }
        if (step == .blocked) return would_block;
        @memcpy(self.sent[self.sent_len..][0..bytes.len], bytes);
        self.sent_len += bytes.len;
        self.writer.end = 0;
        return @intCast(bytes.len);
    }

    fn handle(_: *anyopaque) std.Io.net.Socket.Handle {
        unreachable;
    }

    fn fill(ctx: *anyopaque) error{ReadFailed}!net.relay.white_box.carrier.Fill {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.fills.len == 0) return if (self.ended) .closed else .would_block;
        defer self.fills = self.fills[1..];
        switch (self.fills[0]) {
            .bytes => |bytes| {
                @memcpy(self.input[self.reader.end..][0..bytes.len], bytes);
                self.reader.end += bytes.len;
                return .progress;
            },
            .fail => |cause| {
                self.noted = .init(cause);
                return error.ReadFailed;
            },
        }
    }

    fn pending(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.writer.end != 0;
    }

    fn drop(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.writer.end = 0;
    }

    fn shutdown(ctx: *anyopaque) error{ ReadFailed, WriteFailed }!net.relay.white_box.carrier.Shutdown {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.fail_shutdown) return .complete;
        self.noted = .init(error.SendFailed);
        return error.WriteFailed;
    }

    fn failure(ctx: *anyopaque) ?glowcap.foundation.FailureChain {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const noted = self.noted;
        self.noted = null;
        return noted;
    }

    const vtable: Carrier.VTable = .{
        .socket_handle = handle,
        .try_fill = fill,
        .try_flush = flush,
        .has_pending_write = pending,
        .drop_pending_write = drop,
        .try_shutdown = shutdown,
        .take_failure = failure,
        .deinit_outcome = failure,
    };
};

fn source(carrier: *Backpressure) Carrier {
    return .{ .ctx = carrier, .reader = &carrier.reader, .writer = &carrier.writer, .vtable = &Backpressure.vtable };
}

/// A stream on the heap with its own carrier lease, for a test that calls
/// `destroy`.
pub fn createStream(carrier: *Backpressure) !*Stream {
    var lease = try net.relay.white_box.CarrierLease.init(std.testing.allocator, std.testing.io);
    errdefer _ = lease.releaseOutcome();
    return Stream.create(std.testing.allocator, lease, source(carrier), @splat(0x51));
}

pub fn initStream(stream: *Stream, carrier: *Backpressure) void {
    stream.* = .{
        .source = source(carrier),
        .ws_reader = undefined,
        .ws_writer = undefined,
        .carrier = undefined,
        .allocator = std.testing.allocator,
        .remaining = 0,
        .fragmented = false,
        .receive = .open,
        .local_close = .none,
        .lost_close = null,
        .failure = null,
        .mask_rng = std.Random.DefaultCsprng.init(@splat(0x51)),
    };
}
