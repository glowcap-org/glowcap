//! Stream-shaped connection lifetime and frame operations at the C waist.

const std = @import("std");
const frame = @import("frame.zig");
const result = @import("result.zig");
const last_error = @import("last_error.zig");

const GlowcapFrame = frame.GlowcapFrame;
const GlowcapManagedFrame = frame.GlowcapManagedFrame;
const GLOWCAP_OK = result.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = result.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INVALID_ARGUMENT = result.GLOWCAP_ERR_INVALID_ARGUMENT;
const GLOWCAP_ERR_INTERNAL = result.GLOWCAP_ERR_INTERNAL;
const GLOWCAP_ERR_CLOSED = result.GLOWCAP_ERR_CLOSED;
const GLOWCAP_ERR_IO = result.GLOWCAP_ERR_IO;
const GLOWCAP_ERR_MALFORMED = result.GLOWCAP_ERR_MALFORMED;
const GLOWCAP_ERR_FRAME_TOO_LARGE = result.GLOWCAP_ERR_FRAME_TOO_LARGE;
const setLastError = last_error.set;

pub const ForeignCallBarrier = @import("net_admission").Barrier;

/// Per-direction serialization for one stream-shaped foreign connection.
/// `ForeignCallBarrier` owns lifetime admission, not stream state: two reads
/// share decoder/spill state and two writes share encoder/buffer state, while
/// one read and one write are valid full-duplex operations. Keeping distinct
/// gates makes that contract structural at every transport archive.
pub const ConnDirectionGates = struct {
    read: std.Io.Mutex = .init,
    write: std.Io.Mutex = .init,
};

/// Modest caps on a stream-shaped transport connection's per-direction buffers.
/// Neither buffer needs to hold a whole frame: `writeFrame` streams a large
/// outbound frame straight through the write buffer, and an inbound frame
/// larger than the read buffer accumulates in the connection's bounded spill
/// (`net.Spill`) while it is in flight. Steady per-connection memory is
/// therefore these two buffers, not `max_frame_bytes`.
const connection_read_buf_bytes: usize = 16 * 1024;
const connection_write_buf_bytes: usize = 64 * 1024;
/// Default frame cap for direct blocking transport frame-shuttle APIs. Keeping
/// this below the Host protocol default preserves small per-connection buffers
/// unless the caller opts into larger frames.
pub const raw_transport_default_frame_cap: usize = 4096;

/// One framed connection owns its stream, the buffers the stream borrows,
/// and admission for both directions. Each transport supplies its stream type
/// and reports failures through its own archive's diagnostic slot.
pub fn FramedConnection(comptime Stream: type) type {
    return struct {
        stream: Stream,
        operations: ForeignCallBarrier = .{},
        directions: ConnDirectionGates = .{},
        read_buf: []u8,
        write_buf: []u8,
        allocator: std.mem.Allocator,

        const Payload = @This();
        const WriteResult = @typeInfo(@TypeOf(Stream.writeFrame)).@"fn".return_type.?;
        pub const WriteError = @typeInfo(WriteResult).error_union.error_set;
        const ShutdownResult = @typeInfo(@TypeOf(Stream.shutdown)).@"fn".return_type.?;

        /// Allocate a connection payload and its buffers, leaving `.stream` for
        /// the caller to install once the connection is established. On any
        /// failure before install, release it with `freeStorage`.
        pub fn begin(alloc: std.mem.Allocator, max_frame_bytes: usize) error{OutOfMemory}!*Payload {
            const read_buf = try alloc.alloc(u8, @min(max_frame_bytes, connection_read_buf_bytes));
            errdefer alloc.free(read_buf);
            const write_buf = try alloc.alloc(u8, @min(max_frame_bytes, connection_write_buf_bytes));
            errdefer alloc.free(write_buf);
            const payload = try alloc.create(Payload);
            payload.* = .{
                .stream = undefined,
                .read_buf = read_buf,
                .write_buf = write_buf,
                .allocator = alloc,
            };
            return payload;
        }

        /// Free storage only while the stream is absent or after it has closed.
        pub fn freeStorage(payload: *Payload) void {
            const alloc = payload.allocator;
            alloc.free(payload.read_buf);
            alloc.free(payload.write_buf);
            alloc.destroy(payload);
        }

        /// Seal new operations and interrupt those already blocked in transport
        /// I/O without releasing storage.
        pub fn shutdown(payload: *Payload) ShutdownResult {
            if (payload.operations.beginShutdown()) {
                return payload.stream.shutdown();
            }
            return;
        }

        /// Release an established payload: interrupt I/O, join every admitted C
        /// call, then close the stream and free its buffers.
        pub fn destroy(payload: *Payload) ShutdownResult {
            // The release is a barrier even when shutdown refuses: admitted
            // calls still join and every owned byte is reclaimed before the
            // exact shutdown result reaches the caller.
            defer {
                payload.operations.wait(payload.stream.io);
                payload.stream.deinit();
                payload.freeStorage();
            }
            return shutdown(payload);
        }

        pub fn readFrame(
            payload: *Payload,
            out_frame: *GlowcapManagedFrame,
            comptime onConnectionLost: fn (*Payload) void,
        ) i32 {
            payload.operations.acquire() catch |err| return last_error.failAdmission(err);
            defer payload.operations.release(payload.stream.io);
            payload.directions.read.lockUncancelable(payload.stream.io);
            defer payload.directions.read.unlock(payload.stream.io);
            const f = payload.stream.readFrame() catch |err| return switch (err) {
                error.Closed => GLOWCAP_ERR_CLOSED,
                error.MalformedFrame => GLOWCAP_ERR_MALFORMED,
                error.FrameTooLarge => GLOWCAP_ERR_FRAME_TOO_LARGE,
                error.TruncatedFrame => blk: {
                    setLastError("read_frame: stream closed mid-frame", .{});
                    break :blk GLOWCAP_ERR_IO;
                },
                error.ConnectionLost => blk: {
                    onConnectionLost(payload);
                    break :blk GLOWCAP_ERR_IO;
                },
                error.OutOfMemory => GLOWCAP_ERR_INTERNAL,
            };
            out_frame.* = frame.managed(f);
            return GLOWCAP_OK;
        }

        pub fn writeFrame(
            payload: *Payload,
            frame_in: *const GlowcapFrame,
            comptime onWriteErr: fn (*Payload, WriteError) void,
        ) i32 {
            payload.operations.acquire() catch |err| return last_error.failAdmission(err);
            defer payload.operations.release(payload.stream.io);
            const bytes_ptr = frame_in.bytes orelse return GLOWCAP_ERR_NULL_POINTER;
            payload.directions.write.lockUncancelable(payload.stream.io);
            defer payload.directions.write.unlock(payload.stream.io);

            payload.stream.writeFrame(bytes_ptr[0..frame_in.len]) catch |err| {
                onWriteErr(payload, err);
                return GLOWCAP_ERR_IO;
            };
            return GLOWCAP_OK;
        }
    };
}
