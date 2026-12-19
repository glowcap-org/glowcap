//! What a registered descriptor waits to do, for the readiness backends
//! (epoll, kqueue) that turn a readiness edge into one completion. io_uring
//! tracks this in the kernel. These backends track it here, one row per fd.

const std = @import("std");
const completion = @import("loop.zig");

/// Read and write are tracked separately because one connection can have a
/// recv and a send outstanding at the same time. Tagged unions carry the op
/// kind so poll sites cannot misread a recv as an accept or a send as a
/// connect.
pub const Pending = struct {
    pub const Send = struct { ud: u64, bytes: []const u8 };

    read: union(enum) {
        idle,
        recv: u64,
        accept: u64,
        poll: u64,
    } = .idle,
    write: union(enum) {
        idle,
        send: Send,
        connect: u64,
        poll: u64,
    } = .idle,

    /// The completions a close owes for every operation still armed on this
    /// row. The completion loop counts ops in flight and defers a
    /// connection's teardown until each one retires, so every submitted op
    /// must yield a completion. io_uring posts a cancellation for a recv or
    /// send still pending when its fd closes. A readiness backend drops the
    /// fd from its kernel set and must synthesize them, or a close while a
    /// recv is armed strands the connection slot forever. Appends at most
    /// `max_cancellations`, which the caller reserved before touching state.
    pub fn cancelInto(self: Pending, ready: *completion.ReadyQueue) void {
        switch (self.read) {
            .idle => {},
            .recv, .accept, .poll => |ud| ready.appendAssumeCapacity(.{ .user_data = ud, .result = -1 }),
        }
        switch (self.write) {
            .idle => {},
            .send => |send| ready.appendAssumeCapacity(.{ .user_data = send.ud, .result = -1 }),
            .connect, .poll => |ud| ready.appendAssumeCapacity(.{ .user_data = ud, .result = -1 }),
        }
    }

    pub const max_cancellations = 2;
};

const Fd = std.posix.fd_t;
pub const Rows = std.AutoHashMap(Fd, Pending);

pub const Reservation = struct {
    rows: *Rows,
    fd: Fd,
    pending: *Pending,
    inserted: bool,

    pub fn rollback(self: Reservation) void {
        if (!self.inserted) return;
        std.debug.assert(self.pending.read == .idle and self.pending.write == .idle);
        std.debug.assert(self.rows.remove(self.fd));
    }
};

pub fn reserve(rows: *Rows, fd: Fd) !Reservation {
    const entry = try rows.getOrPut(fd);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    return .{ .rows = rows, .fd = fd, .pending = entry.value_ptr, .inserted = !entry.found_existing };
}

pub const Direction = enum { read, write };

fn targetDirection(row: *const Pending, target: u64) !Direction {
    switch (row.read) {
        .recv, .poll => |ud| if (ud == target) return .read,
        .idle, .accept => {},
    }
    switch (row.write) {
        .poll => |ud| if (ud == target) return .write,
        .idle, .send, .connect => {},
    }
    return error.InvalidCancelTarget;
}

/// A kernel refusal leaves both directions armed. After disarming, neither
/// retiring the target nor acknowledging the cancellation may fail.
pub fn cancel(backend: anytype, fd: Fd, target: u64, acknowledgement: u64, comptime disarm: anytype) !void {
    const row = backend.pending.getPtr(fd) orelse return error.InvalidCancelTarget;
    const direction = try targetDirection(row, target);
    try backend.ready.ensureUnusedCapacity(backend.allocator, 2);
    var next = row.*;
    switch (direction) {
        .read => next.read = .idle,
        .write => next.write = .idle,
    }
    try disarm(backend, fd, direction, next);
    if (next.read == .idle and next.write == .idle) {
        std.debug.assert(backend.pending.remove(fd));
    } else {
        row.* = next;
    }
    backend.ready.appendAssumeCapacity(.{ .user_data = target, .result = -1 });
    backend.ready.appendAssumeCapacity(.{ .user_data = acknowledgement, .result = 0 });
}

/// Reserve space for the close itself as well as the operations it retires.
/// An idle descriptor has no row.
pub fn retire(backend: anytype, fd: Fd) !void {
    try backend.ready.ensureUnusedCapacity(backend.allocator, Pending.max_cancellations + 1);
    if (backend.pending.fetchRemove(fd)) |entry| entry.value.cancelInto(&backend.ready);
}
