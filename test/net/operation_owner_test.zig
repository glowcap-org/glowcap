const std = @import("std");
const glowcap = @import("glowcap");

const net = glowcap.net;

test "cancelable operation interrupts blocking I/O before retirement" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    const Attempt = struct {
        io: std.Io,
        retired: *std.atomic.Value(bool),
        operation: net.CancelableOperation = undefined,

        fn run(self: *@This()) std.Io.Cancelable!void {
            try std.Io.sleep(self.io, std.Io.Duration.fromSeconds(30), .real);
        }

        fn retire(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.retired.store(true, .release);
        }
    };

    var retired = std.atomic.Value(bool).init(false);
    var attempt = Attempt{ .io = io, .retired = &retired };
    try owner.startCancelable(&attempt.operation, Attempt.run, .{&attempt}, &attempt, Attempt.retire);

    const started = std.Io.Clock.now(.real, io);
    try std.testing.expect(owner.cancel(&attempt.operation));
    try std.testing.expect(!owner.cancel(&attempt.operation));
    owner.shutdown();
    owner.join();
    const elapsed = started.durationTo(std.Io.Clock.now(.real, io));

    try std.testing.expect(retired.load(.acquire));
    try std.testing.expect(elapsed.nanoseconds < std.Io.Duration.fromSeconds(2).nanoseconds);
}

/// One cancelable operation whose retirements the test counts.
const Counted = struct {
    io: std.Io,
    sleep_s: i64,
    retired: std.atomic.Value(u32) = .init(0),
    operation: net.CancelableOperation = undefined,

    fn run(self: *Counted) std.Io.Cancelable!void {
        if (self.sleep_s != 0) try std.Io.sleep(self.io, std.Io.Duration.fromSeconds(self.sleep_s), .real);
    }

    fn retire(raw: *anyopaque) void {
        const self: *Counted = @ptrCast(@alignCast(raw));
        _ = self.retired.fetchAdd(1, .acq_rel);
    }

    fn start(self: *Counted, owner: *net.OperationOwner) !void {
        try owner.startCancelable(&self.operation, Counted.run, .{self}, self, Counted.retire);
    }
};

/// Shuts the owner down from inside `startCancelable`, after the starting
/// operation is registered and before its task exists, then waits until the
/// sweep has retired `earlier`. The sweep queues the newest registration
/// first, so by then it has decided the starting operation too.
const ShutdownBetweenRegisterAndStart = struct {
    owner: *net.OperationOwner,
    earlier: *Counted,
    starting: *Counted,
    threaded: *std.Io.Threaded,
    refuse_start: bool,
    starting_retired_early: bool = false,

    fn run(raw: *anyopaque) void {
        const self: *ShutdownBetweenRegisterAndStart = @ptrCast(@alignCast(raw));
        self.owner.shutdown();
        while (self.earlier.retired.load(.acquire) == 0) std.Thread.yield() catch {}; // tolerant: a refused yield spins once more
        self.starting_retired_early = self.starting.retired.load(.acquire) != 0;
        // Only the test thread starts tasks now, and the earlier task has
        // been joined, so no other thread reads the limit.
        if (self.refuse_start) self.threaded.concurrent_limit = .nothing;
    }
};

test "shutdown between registration and task start leaves the operation to its start" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    var earlier: Counted = .{ .io = io, .sleep_s = 30 };
    try earlier.start(&owner);
    var starting: Counted = .{ .io = io, .sleep_s = 0 };
    var hook: ShutdownBetweenRegisterAndStart = .{
        .owner = &owner,
        .earlier = &earlier,
        .starting = &starting,
        .threaded = &threaded,
        .refuse_start = false,
    };
    net.operation_owner.white_box.onNextRegistered(&owner, .{ .ctx = &hook, .run = ShutdownBetweenRegisterAndStart.run });

    try starting.start(&owner);
    try std.testing.expect(!hook.starting_retired_early);
    owner.join();
    try std.testing.expectEqual(@as(u32, 1), starting.retired.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), earlier.retired.load(.acquire));
}

test "a start refused after shutdown swept its registration returns the refusal unretired" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    var earlier: Counted = .{ .io = io, .sleep_s = 30 };
    try earlier.start(&owner);
    var starting: Counted = .{ .io = io, .sleep_s = 0 };
    var hook: ShutdownBetweenRegisterAndStart = .{
        .owner = &owner,
        .earlier = &earlier,
        .starting = &starting,
        .threaded = &threaded,
        .refuse_start = true,
    };
    net.operation_owner.white_box.onNextRegistered(&owner, .{ .ctx = &hook, .run = ShutdownBetweenRegisterAndStart.run });

    try std.testing.expectError(error.ConcurrencyUnavailable, starting.start(&owner));
    try std.testing.expect(!hook.starting_retired_early);
    owner.join();
    // The refusal hands the operation back: the caller retires it, not the owner.
    try std.testing.expectEqual(@as(u32, 0), starting.retired.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), earlier.retired.load(.acquire));
}
