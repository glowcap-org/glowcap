//! The completion resident when the backend refuses a close submission. The
//! descriptor then closes at once, and the backend says whether the
//! operations still armed on it complete (`closeCompletesArmed`). On epoll
//! they go with the descriptor, so the row counting them never retires: the
//! resident latches the cause, and its drain retires every other row and
//! returns that cause instead of waiting out its bound. On io_uring a ring receive holds its
//! socket past the close and completes, so the drain settles and nothing is
//! reported. The inproc adapter's rows behave as epoll's do: an armed receive
//! goes with the row.

const std = @import("std");
const builtin = @import("builtin");
const glowcap = @import("glowcap");

const net = glowcap.net;
const external = net.external_completion;
const linux = std.os.linux;

const Epoll = net.epoll_white_box.TestBackend;
const EpollResident = net.completion_resident.Resident(Epoll, net.tcp.CompletionPolicy(Epoll));

const HeldPlatform = @import("../support/held_platform.zig").HeldPlatform;
const FullListener = @import("../support/full_listener.zig").FullListener;
const Held = external.CompletionBackend(HeldPlatform);
const HeldResident = net.completion_resident.Resident(Held, external.ResidentPolicy(Held, external.PlatformRefused(HeldPlatform)));

const inproc = net.inproc_completion;
const Inproc = inproc.CompletionBackend(net.Backend);
const InprocResident = net.completion_resident.Resident(Inproc, inproc.ResidentPolicy(Inproc, net.tcp.CompletionPolicy(net.Backend)));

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

test "completion identity: cancellation, early claim and drain all retire a pending dial" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    for (std.enums.values(enum { drain, cancel, early_finish })) |action| {
        const full = try FullListener.open();
        defer full.close();
        var rig: EpollRig = undefined;
        try rig.init();

        var designator_buf: [32]u8 = undefined;
        const designator = try std.mem.print(&designator_buf, "127.0.0.1:{d}", .{full.port});
        const resident = rig.resident.resident();
        const ops = resident.vtable.dial.?;
        const request_id = 7;
        try std.testing.expect(ops.start_connect(resident.ctx, request_id, .hintless("tcp", designator), .{}, .application) == .admitted);
        const dial = rig.resident.dials.getPtr(request_id).?;
        try std.testing.expect(dial.state == .connecting);
        try std.testing.expectEqual(@as(u8, 1), dial.inflight);

        if (action == .early_finish) {
            const result = ops.finish_connect(resident.ctx, request_id);
            try std.testing.expect(result == .failed and result.failed.chain.cause == error.ProviderContract);
            try rig.resident.closeAndDrain(2_000);
            rig.resident.deinit();
            continue;
        }

        rig.refuseNext();
        if (action == .cancel) {
            const failure = ops.cancel_connect(resident.ctx, request_id).?;
            try std.testing.expectEqual(error.OutOfMemory, failure.cause);
            try std.testing.expect(dial.stranded);
        }
        try rig.expectStranded(&dial.inflight);
    }
}

test "close refused: the drain returns the cause of a receive the inproc adapter dropped with its row" {
    if (!(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var exchange = inproc.Exchange.init(allocator);
    defer exchange.deinit();
    var server = try Inproc.init(allocator, .{ .exchange = &exchange }, 32, 4, 64);
    defer server.deinit();
    try server.submitAccept(1, try server.openListener(.{ .inproc = "alpha" }));

    var refusing: RefuseOnce = .{};
    var resident = try InprocResident.init(allocator, try Inproc.init(refusing.allocator(), .{ .exchange = &exchange }, 32, 4, 64), .{});
    const fd = try resident.backend.startDial(2, .{ .inproc = "alpha" });
    var out: [4]net.completion.Completion = undefined;
    try std.testing.expectEqual(@as(usize, 1), try resident.backend.poll(&out, 1_000));
    try std.testing.expectEqual(@as(u64, 2), out[0].user_data);

    const id = try resident.adopt(fd);
    resident.resident().beforeWait(.park);
    const row = resident.conns.getPtr(id).?;
    try std.testing.expectEqual(@as(u8, 1), row.inflight);

    // Hold every spare seat, so the close's reservation must grow. It
    // cannot, and the row closes at once with its receive still armed.
    const ready = &resident.backend.ready;
    const spare = ready.items.capacity - ready.items.items.len - ready.reserved;
    try ready.reserve(allocator, spare);
    refusing.armed = true;
    try std.testing.expectError(error.OutOfMemory, resident.closeAndDrain(drain_bound_ms));
    try std.testing.expect(refusing.refused);
    try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), resident.stranded);

    ready.release(spare);
    row.inflight = 0;
    try resident.closeAndDrain(20);
    resident.deinit();
}

test "close refused: an inproc listener's armed accept goes with it" {
    if (!(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var exchange = inproc.Exchange.init(allocator);
    defer exchange.deinit();
    var refusing: RefuseOnce = .{};
    var backend = try Inproc.init(refusing.allocator(), .{ .exchange = &exchange }, 32, 4, 64);
    defer backend.deinit();
    const listen_fd = try backend.openListener(.{ .inproc = "alpha" });
    try backend.submitAccept(1, listen_fd);

    // The resident's `stopListen` path: hold every spare seat so the close's
    // reservation must grow, refuse it, and close the listener at once.
    const ready = &backend.ready;
    const spare = ready.items.capacity - ready.items.items.len - ready.reserved;
    try ready.reserve(allocator, spare);
    refusing.armed = true;
    try std.testing.expectError(error.OutOfMemory, backend.submitClose(2, listen_fd));
    try std.testing.expect(refusing.refused);
    backend.closeFd(listen_fd);
    ready.release(spare);

    // The accept completes nowhere, so its seat is back and a new listener
    // takes a new accept.
    try std.testing.expectEqual(@as(usize, 0), ready.reserved);
    try backend.submitAccept(3, try backend.openListener(.{ .inproc = "alpha" }));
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
