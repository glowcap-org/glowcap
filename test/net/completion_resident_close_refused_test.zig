//! The completion resident when the backend refuses a close submission. The
//! descriptor then closes at once, and the backend says whether the
//! operations still armed on it complete (`closeCompletesArmed`). On epoll
//! they go with the descriptor, so the row counting them never retires: the
//! resident latches the cause, and its drain retires every other row and
//! returns that cause instead of waiting out its bound. On io_uring a ring receive holds its
//! socket past the close and completes, so the drain settles and nothing is
//! reported.

const std = @import("std");
const builtin = @import("builtin");
const glowcap = @import("glowcap");

const net = glowcap.net;
const external = net.external_completion;
const linux = std.os.linux;

const Epoll = net.epoll_white_box.TestBackend;
const EpollResident = net.completion_resident.Resident(Epoll, net.tcp.CompletionPolicy(Epoll));

const HeldPlatform = @import("../support/held_platform.zig").HeldPlatform;
const Held = external.CompletionBackend(HeldPlatform);
const HeldResident = net.completion_resident.Resident(Held, external.ResidentPolicy(Held, external.PlatformRefused(HeldPlatform)));

/// Longer than the build runner's 30 s per-test timeout: a drain that waited
/// on a stranded row until this bound would fail the test.
const drain_bound_ms = 60_000;

/// Refuses the next allocation once armed, then allocates again: epoll
/// refuses a close when it cannot reserve the close's completions.
const RefuseOnce = struct {
    armed: bool = false,
    refused: bool = false,

    fn allocator(self: *RefuseOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *RefuseOnce = @ptrCast(@alignCast(ctx));
        if (self.armed) {
            self.armed = false;
            self.refused = true;
            return null;
        }
        return std.testing.allocator.rawAlloc(len, alignment, ret);
    }

    /// An armed refusal also refuses growth in place, so it lands on the
    /// next allocation.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *RefuseOnce = @ptrCast(@alignCast(ctx));
        return !self.armed and std.testing.allocator.rawResize(memory, alignment, new_len, ret);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *RefuseOnce = @ptrCast(@alignCast(ctx));
        if (self.armed) return null;
        return std.testing.allocator.rawRemap(memory, alignment, new_len, ret);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ret);
    }
};

const EpollRig = struct {
    refusing: RefuseOnce,
    resident: EpollResident,

    fn init(self: *EpollRig) !void {
        self.refusing = .{};
        self.resident = try EpollResident.init(std.testing.allocator, try Epoll.init(self.refusing.allocator(), 64, 8, 4096), .{});
    }

    fn refuseNext(self: *EpollRig) void {
        self.refusing.armed = true;
    }

    /// Expect the drain to return the refusal at once, then release the rig:
    /// the operation the backend dropped never completes, so the test clears
    /// the count it holds.
    fn expectStranded(self: *EpollRig, inflight: *u8) !void {
        try std.testing.expectError(error.OutOfMemory, self.resident.closeAndDrain(drain_bound_ms));
        try std.testing.expect(self.refusing.refused);
        try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), self.resident.failure);
        try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), self.resident.stranded);

        inflight.* = 0;
        try self.resident.closeAndDrain(20);
        self.resident.deinit();
    }
};

fn socketPair() ![2]i32 {
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &fds)));
    return fds;
}

test "close refused: the drain returns the cause of a receive epoll dropped with the descriptor" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var rig: EpollRig = undefined;
    try rig.init();
    const fds = try socketPair();
    defer _ = linux.close(fds[1]);

    const id = try rig.resident.adopt(fds[0]);
    rig.resident.resident().beforeWait(.park);
    const row = rig.resident.conns.getPtr(id).?;
    try std.testing.expectEqual(@as(u8, 1), row.inflight);

    rig.refuseNext();
    try rig.expectStranded(&row.inflight);
}

test "close refused: a connection close that epoll strands fails, and the drain returns its cause" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var rig: EpollRig = undefined;
    try rig.init();
    const fds = try socketPair();
    defer _ = linux.close(fds[1]);

    const id = try rig.resident.adopt(fds[0]);
    const resident = rig.resident.resident();
    resident.beforeWait(.park);
    const row = rig.resident.conns.getPtr(id).?;
    try std.testing.expectEqual(@as(u8, 1), row.inflight);

    rig.refuseNext();
    switch (resident.vtable.conn_close(resident.ctx, id, .no_wait)) {
        .failed => |report| try std.testing.expectEqual(error.OutOfMemory, report.chain.cause),
        else => return error.TestExpectedFailure,
    }
    try rig.expectStranded(&row.inflight);
}

test "close refused: the drain retires a healthy connection beside a stranded one, then returns the cause" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var rig: EpollRig = undefined;
    try rig.init();
    const first = try socketPair();
    defer _ = linux.close(first[1]);
    const second = try socketPair();
    defer _ = linux.close(second[1]);

    _ = try rig.resident.adopt(first[0]);
    _ = try rig.resident.adopt(second[0]);
    rig.resident.resident().beforeWait(.park);

    // The drain's first close submission is refused. The second allocates
    // and completes.
    rig.refuseNext();
    try std.testing.expectError(error.OutOfMemory, rig.resident.closeAndDrain(drain_bound_ms));
    try std.testing.expectEqual(@as(usize, 1), rig.resident.conns.count());
    var rows = rig.resident.conns.valueIterator();
    const stranded = rows.next().?;
    try std.testing.expect(stranded.stranded);
    try rig.expectStranded(&stranded.inflight);
}

/// A loopback listener whose accept queue is full: with a backlog of zero
/// the kernel queues one connection and drops every later handshake, so a
/// dial to it stays connecting.
const FullListener = struct {
    listener: i32,
    filler: i32,
    port: u16,

    fn open() !FullListener {
        const listener: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        errdefer _ = linux.close(listener);
        var address: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(listener, @ptrCast(&address), len)));
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(listener, 0)));
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(listener, @ptrCast(&address), &len)));

        const filler: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0));
        errdefer _ = linux.close(filler);
        _ = linux.connect(filler, @ptrCast(&address), len); // tolerant: the poll below reads the outcome
        var poll_fds = [_]linux.pollfd{.{ .fd = filler, .events = linux.POLL.OUT, .revents = 0 }};
        if (linux.poll(&poll_fds, 1, 2_000) != 1) return error.FillerNeverConnected;
        return .{ .listener = listener, .filler = filler, .port = std.mem.bigToNative(u16, address.port) };
    }

    fn close(self: FullListener) void {
        _ = linux.close(self.filler);
        _ = linux.close(self.listener);
    }
};

test "close refused: the drain returns the cause of a connect epoll dropped with the descriptor" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const full = try FullListener.open();
    defer full.close();
    var rig: EpollRig = undefined;
    try rig.init();

    var designator_buf: [32]u8 = undefined;
    const designator = try std.mem.print(&designator_buf, "127.0.0.1:{d}", .{full.port});
    const resident = rig.resident.resident();
    const request_id = 7;
    try std.testing.expect(resident.vtable.dial.?.start_connect(resident.ctx, request_id, .hintless("tcp", designator), .{}, .application) == .admitted);
    const dial = rig.resident.dials.getPtr(request_id).?;
    try std.testing.expect(dial.state == .connecting);
    try std.testing.expectEqual(@as(u8, 1), dial.inflight);

    rig.refuseNext();
    try rig.expectStranded(&dial.inflight);
}

test "close refused: a receive io_uring still completes settles the drain with no failure" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var resident = try HeldResident.init(std.testing.allocator, try Held.initWithPlatform(std.testing.allocator, .{ .providers = &.{} }, try HeldPlatform.init(std.testing.allocator), 16, 256), .{});
    var released = false;
    defer if (!released) resident.deinit();
    const fds = try socketPair();
    defer _ = linux.close(fds[1]);

    const id = try resident.adopt(fds[0]);
    if (!resident.backend.closeCompletesArmed(fds[0])) return error.SkipZigTest; // the epoll fallback
    resident.resident().beforeWait(.park);
    try std.testing.expectEqual(@as(u8, 1), resident.conns.getPtr(id).?.inflight);

    resident.backend.platform.refuse_close = true;
    try resident.closeAndDrain(drain_bound_ms);
    try std.testing.expect(!resident.backend.platform.refuse_close);
    try std.testing.expectEqual(@as(?anyerror, null), resident.failure);
    try std.testing.expectEqual(@as(?anyerror, null), resident.stranded);
    released = true;
    resident.deinit();
}
