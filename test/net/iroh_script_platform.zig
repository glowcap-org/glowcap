//! The scripted platform the iroh completion backend tests run on. It owns
//! no socket: a test sets these flags and the next poll reports the library's
//! readiness signal in the shape asked for.

const std = @import("std");
const net = @import("net");
const iroh = @import("iroh");
const stub = @import("iroh_sidecar_stub.zig");

pub var readiness_user_data: ?u64 = null;
pub var emit_platform_readiness = false;
/// Emit the readiness record in the shape a refused buffer growth produces.
pub var emit_refused_readiness = false;
pub var delegated_accepts: usize = 0;

pub fn reset() void {
    stub.reset();
    readiness_user_data = null;
    emit_platform_readiness = false;
    emit_refused_readiness = false;
    delegated_accepts = 0;
}

/// A resident over the stub library, with no endpoint behind it.
pub fn resident(io: std.Io) iroh.Resident {
    return .{
        .io = io,
        .endpoint = @ptrFromInt(1),
        .reachability = .local_discovery,
    };
}

pub const Platform = struct {
    pub const Fd = i32;
    pub const adapter_depth = 0;
    pub const ConnectTarget = void;

    pub fn deinit(_: *Platform) void {}
    pub fn submitRecv(_: *Platform, user_data: u64, fd: Fd) !void {
        if (fd == 100) readiness_user_data = user_data;
    }
    pub fn submitSend(_: *Platform, _: u64, _: Fd, _: []const u8) !void {}
    pub fn recycleBorrowed(_: *Platform, _: net.completion.Completion) void {}
    pub fn submitAccept(_: *Platform, _: u64, _: Fd) !void {
        delegated_accepts += 1;
    }
    /// No submission queue here, so a peek is a zero-timeout poll.
    pub fn peek(self: *Platform, out: []net.completion.Completion) !usize {
        return self.poll(out, 0);
    }

    pub fn poll(_: *Platform, out: []net.completion.Completion, _: i32) !usize {
        if (!emit_platform_readiness) return 0;
        emit_platform_readiness = false;
        if (emit_refused_readiness) {
            emit_refused_readiness = false;
            out[0] = .{
                .user_data = readiness_user_data orelse return error.ReadinessNotArmed,
                .result = -1,
                .failure = error.OutOfMemory,
            };
            return 1;
        }
        out[0] = .{
            .user_data = readiness_user_data orelse return error.ReadinessNotArmed,
            .result = 1,
            .recv_no_buffer = true,
        };
        return 1;
    }
};
