const std = @import("std");

const c = @import("c_abi_shared");

test "connection release waits for admitted foreign operations" {
    const FakeStream = struct {
        io: std.Io,
        shutdown_called: *std.Io.Semaphore,
        deinitialized: *std.atomic.Value(bool),

        pub fn shutdown(self: *@This()) void {
            self.shutdown_called.post(self.io);
        }

        pub fn deinit(self: *@This()) void {
            self.deinitialized.store(true, .release);
        }
    };
    const Payload = c.FramedConnection(FakeStream);
    const Operation = struct {
        payload: *Payload,
        entered: *std.Io.Semaphore,
        leave: *std.Io.Semaphore,

        fn run(self: @This()) void {
            self.payload.operations.acquire() catch unreachable;
            self.entered.post(self.payload.stream.io);
            self.leave.waitUncancelable(self.payload.stream.io);
            self.payload.operations.release(self.payload.stream.io);
        }
    };

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var shutdown_called: std.Io.Semaphore = .{ .permits = 0 };
    var deinitialized: std.atomic.Value(bool) = .init(false);
    const payload = try Payload.begin(std.testing.allocator, 1);
    payload.stream = .{
        .io = io,
        .shutdown_called = &shutdown_called,
        .deinitialized = &deinitialized,
    };

    var entered: std.Io.Semaphore = .{ .permits = 0 };
    var leave: std.Io.Semaphore = .{ .permits = 0 };
    var operation = try io.concurrent(Operation.run, .{Operation{
        .payload = payload,
        .entered = &entered,
        .leave = &leave,
    }});
    entered.waitUncancelable(io);

    var destroy = try io.concurrent(Payload.destroy, .{payload});
    shutdown_called.waitUncancelable(io);
    try std.testing.expect(!deinitialized.load(.acquire));
    try std.testing.expectError(error.Closing, payload.operations.acquire());

    leave.post(io);
    operation.await(io);
    destroy.await(io);
    try std.testing.expect(deinitialized.load(.acquire));
}

test "connection shutdown propagates its exact cause once" {
    const FakeStream = struct {
        io: std.Io,
        shutdown_calls: *usize,

        pub fn shutdown(self: *@This()) error{InterruptRefused}!void {
            self.shutdown_calls.* += 1;
            return error.InterruptRefused;
        }

        pub fn deinit(_: *@This()) void {}
    };
    const Payload = c.FramedConnection(FakeStream);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var shutdown_calls: usize = 0;
    const payload = try Payload.begin(std.testing.allocator, 1);
    payload.stream = .{ .io = threaded.io(), .shutdown_calls = &shutdown_calls };

    try std.testing.expectError(error.InterruptRefused, Payload.shutdown(payload));
    try Payload.shutdown(payload);
    try std.testing.expectEqual(@as(usize, 1), shutdown_calls);
    try Payload.destroy(payload);
}

test "connection release returns its shutdown cause after cleanup" {
    const FakeStream = struct {
        io: std.Io,
        deinitialized: *bool,

        pub fn shutdown(_: *@This()) error{InterruptRefused}!void {
            return error.InterruptRefused;
        }

        pub fn deinit(self: *@This()) void {
            self.deinitialized.* = true;
        }
    };
    const Payload = c.FramedConnection(FakeStream);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var deinitialized = false;
    const payload = try Payload.begin(std.testing.allocator, 1);
    payload.stream = .{ .io = threaded.io(), .deinitialized = &deinitialized };

    try std.testing.expectError(error.InterruptRefused, Payload.destroy(payload));
    try std.testing.expect(deinitialized);
}

test "connection direction gates serialize peers and preserve full duplex" {
    const GateTask = struct {
        io: std.Io,
        gate: *std.Io.Mutex,
        attempted: *std.Io.Semaphore,
        entered: *std.Io.Semaphore,
        leave: *std.Io.Semaphore,

        fn run(self: @This()) void {
            self.attempted.post(self.io);
            self.gate.lockUncancelable(self.io);
            defer self.gate.unlock(self.io);
            self.entered.post(self.io);
            self.leave.waitUncancelable(self.io);
        }
    };

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var gates: c.ConnDirectionGates = .{};
    var attempted: std.Io.Semaphore = .{ .permits = 0 };
    var first_entered: std.Io.Semaphore = .{ .permits = 0 };
    var second_entered: std.Io.Semaphore = .{ .permits = 0 };
    var write_entered: std.Io.Semaphore = .{ .permits = 0 };
    var first_leave: std.Io.Semaphore = .{ .permits = 0 };
    var second_leave: std.Io.Semaphore = .{ .permits = 0 };
    var write_leave: std.Io.Semaphore = .{ .permits = 0 };

    var first_read = try io.concurrent(GateTask.run, .{GateTask{
        .io = io,
        .gate = &gates.read,
        .attempted = &attempted,
        .entered = &first_entered,
        .leave = &first_leave,
    }});
    attempted.waitUncancelable(io);
    first_entered.waitUncancelable(io);

    var second_read = try io.concurrent(GateTask.run, .{GateTask{
        .io = io,
        .gate = &gates.read,
        .attempted = &attempted,
        .entered = &second_entered,
        .leave = &second_leave,
    }});
    attempted.waitUncancelable(io);

    var write = try io.concurrent(GateTask.run, .{GateTask{
        .io = io,
        .gate = &gates.write,
        .attempted = &attempted,
        .entered = &write_entered,
        .leave = &write_leave,
    }});
    attempted.waitUncancelable(io);
    // The writer enters while the first reader still owns the read gate; the
    // second reader cannot enter until that first reader leaves.
    write_entered.waitUncancelable(io);
    write_leave.post(io);
    write.await(io);

    first_leave.post(io);
    first_read.await(io);
    second_entered.waitUncancelable(io);
    second_leave.post(io);
    second_read.await(io);
}

test "a full barrier refuses admission without sealing or losing a call" {
    const Stream = struct {
        io: std.Io = std.Io.failing,

        pub fn writeFrame(_: *@This(), _: []const u8) error{UnexpectedWrite}!void {
            unreachable;
        }

        fn failed(_: *c.FramedConnection(@This()), _: error{UnexpectedWrite}) void {
            unreachable;
        }
    };
    const Payload = c.FramedConnection(Stream);
    const payload = try Payload.begin(std.testing.allocator, 1);
    defer payload.freeStorage();
    payload.stream = .{};
    defer c.lastErrorClear();
    const frame: c.GlowcapFrame = .{ .bytes = "x", .len = 1, .shape = c.GLOWCAP_FRAME_SHAPE_BYTE };
    const barrier = &payload.operations;
    const full = std.math.maxInt(usize) >> 1;
    barrier.counter.state.store(full, .monotonic);
    try std.testing.expectError(error.ConcurrencyUnavailable, barrier.acquire());
    try std.testing.expectEqual(c.GLOWCAP_ERR_IO, payload.writeFrame(&frame, Stream.failed));
    try std.testing.expectEqual(full, barrier.counter.active());
    barrier.release(std.Io.failing);
    try barrier.acquire();
    try std.testing.expect(barrier.beginShutdown());
    try std.testing.expectError(error.Closing, barrier.acquire());
    try std.testing.expectEqual(c.GLOWCAP_ERR_CLOSED, payload.writeFrame(&frame, Stream.failed));
    try std.testing.expectEqual(full, barrier.counter.active());
}

test "the call that drains a sealed barrier counts down under the gate" {
    // Stand in for the closer at the exact point release tries to take
    // its gate. A scheduled thread might not run before a timed sample.
    const Closer = struct {
        barrier: c.ForeignCallBarrier = .{},
        observed: ?usize = null,

        fn handOff(ctx: ?*anyopaque, _: *const u32, _: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.observed = self.barrier.counter.active();
            self.barrier.gate.unlock(std.Io.failing);
        }
    };
    var closer: Closer = .{};
    var table = std.Io.failing.vtable.*;
    table.futexWaitUncancelable = Closer.handOff;
    const io: std.Io = .{ .userdata = &closer, .vtable = &table };
    const barrier = &closer.barrier;
    try barrier.acquire();
    try barrier.acquire();
    try std.testing.expect(barrier.beginShutdown());
    try std.testing.expect(!barrier.beginShutdown());

    barrier.gate.lockUncancelable(io);
    barrier.release(io);
    try std.testing.expectEqual(null, closer.observed);
    barrier.release(io);
    try std.testing.expectEqual(@as(?usize, 1), closer.observed);
    try std.testing.expectEqual(0, barrier.counter.active());
    try std.testing.expectError(error.Closing, barrier.acquire());
    try std.testing.expect(barrier.gate.tryLock());
    barrier.gate.unlock(io);
}
