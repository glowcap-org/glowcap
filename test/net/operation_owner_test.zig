const std = @import("std");
const glowcap = @import("glowcap");

const net = glowcap.net;
const wait = @import("../support/wait.zig");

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

fn joined(operation: *net.CancelableOperation) bool {
    return net.operation_owner.white_box.joined(operation);
}

fn waitJoined(io: std.Io, counted: *Counted) !void {
    try wait.until(io, wait.default_deadline_ms, &counted.operation, joined);
}

fn waitRetired(io: std.Io, counted: *Counted) !void {
    try wait.until(io, wait.default_deadline_ms, counted, struct {
        fn retired(self: *Counted) bool {
            return self.retired.load(.acquire) != 0;
        }
    }.retired);
}

/// Shuts the owner down from inside `startCancelable`, after the starting
/// operation is registered and before its task exists. The sweep waits for
/// this start's admission, so it reaches the operation only once its start
/// has returned.
const ShutdownBetweenRegisterAndStart = struct {
    owner: *net.OperationOwner,
    threaded: *std.Io.Threaded,
    refuse_start: bool,

    fn run(raw: *anyopaque) void {
        const self: *ShutdownBetweenRegisterAndStart = @ptrCast(@alignCast(raw));
        self.owner.shutdown();
        // Only the test thread starts tasks, so no other thread reads the
        // limit.
        if (self.refuse_start) self.threaded.concurrent_limit = .nothing;
    }
};

test "a start across shutdown has its task cancelled and keeps the operation for its holder" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    const started = std.Io.Clock.now(.real, io);
    var earlier: Counted = .{ .io = io, .sleep_s = 30 };
    try earlier.start(&owner);
    errdefer _ = owner.cancel(&earlier.operation);
    var starting: Counted = .{ .io = io, .sleep_s = 30 };
    var hook: ShutdownBetweenRegisterAndStart = .{
        .owner = &owner,
        .threaded = &threaded,
        .refuse_start = false,
    };
    net.operation_owner.white_box.onNextRegistered(&owner, .{ .ctx = &hook, .run = ShutdownBetweenRegisterAndStart.run });

    try starting.start(&owner);
    errdefer _ = owner.cancel(&starting.operation);
    try waitJoined(io, &starting);
    try std.testing.expectEqual(@as(u32, 0), starting.retired.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), earlier.retired.load(.acquire));

    try std.testing.expect(owner.reap(&starting.operation));
    try std.testing.expect(owner.cancel(&earlier.operation));
    owner.join();
    try std.testing.expectEqual(@as(u32, 1), starting.retired.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), earlier.retired.load(.acquire));
    const elapsed = started.durationTo(std.Io.Clock.now(.real, io));
    try std.testing.expect(elapsed.nanoseconds < std.Io.Duration.fromSeconds(5).nanoseconds);
}

test "a start refused across shutdown hands nothing to the owner" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    var earlier: Counted = .{ .io = io, .sleep_s = 30 };
    try earlier.start(&owner);
    errdefer _ = owner.cancel(&earlier.operation);
    var starting: Counted = .{ .io = io, .sleep_s = 0 };
    var hook: ShutdownBetweenRegisterAndStart = .{
        .owner = &owner,
        .threaded = &threaded,
        .refuse_start = true,
    };
    net.operation_owner.white_box.onNextRegistered(&owner, .{ .ctx = &hook, .run = ShutdownBetweenRegisterAndStart.run });

    try std.testing.expectError(error.ConcurrencyUnavailable, starting.start(&owner));
    try waitJoined(io, &earlier);
    try std.testing.expectEqual(@as(u32, 0), earlier.retired.load(.acquire));
    try std.testing.expect(owner.reap(&earlier.operation));
    owner.join();
    // The refusal hands the operation back: the caller retires it, not the owner.
    try std.testing.expectEqual(@as(u32, 0), starting.retired.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), earlier.retired.load(.acquire));
}

test "a holder that released before shutdown is retired once, by the worker" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    var released: Counted = .{ .io = io, .sleep_s = 30 };
    try released.start(&owner);
    errdefer _ = owner.cancel(&released.operation);
    var held: Counted = .{ .io = io, .sleep_s = 30 };
    try held.start(&owner);
    errdefer _ = owner.cancel(&held.operation);
    try std.testing.expect(owner.cancel(&released.operation));
    owner.shutdown();
    try waitRetired(io, &released);
    try waitJoined(io, &held);
    try std.testing.expectEqual(@as(u32, 0), held.retired.load(.acquire));
    try std.testing.expect(!owner.cancel(&released.operation));

    try std.testing.expect(owner.cancel(&held.operation));
    owner.join();
    try std.testing.expectEqual(@as(u32, 1), released.retired.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), held.retired.load(.acquire));
}

test "join after every holder released returns with nothing active" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    var first: Counted = .{ .io = io, .sleep_s = 30 };
    try first.start(&owner);
    errdefer _ = owner.cancel(&first.operation);
    var second: Counted = .{ .io = io, .sleep_s = 0 };
    try second.start(&owner);
    errdefer _ = owner.cancel(&second.operation);
    owner.shutdown();
    try waitJoined(io, &first);
    try waitJoined(io, &second);
    try std.testing.expectEqual(@as(usize, 2), net.operation_owner.white_box.active(&owner));
    try std.testing.expectEqual(@as(usize, 0), net.operation_owner.white_box.retired(&owner));

    try std.testing.expect(owner.reap(&first.operation));
    try std.testing.expect(owner.cancel(&second.operation));
    owner.join();
    try std.testing.expectEqual(@as(usize, 0), net.operation_owner.white_box.active(&owner));
    try std.testing.expectEqual(@as(usize, 2), net.operation_owner.white_box.retired(&owner));
}

/// Holds the worker between its drain and its exit decision until the test
/// thread has released an operation and requested `join`: the order the relay
/// runtime's `deinit` takes.
const ReleaseAndJoinAfterDrain = struct {
    owner: *net.OperationOwner,
    drained: std.atomic.Value(bool) = .init(false),

    fn run(raw: *anyopaque) void {
        const self: *ReleaseAndJoinAfterDrain = @ptrCast(@alignCast(raw));
        self.drained.store(true, .release);
        while (!net.operation_owner.white_box.joinRequested(self.owner)) std.atomic.spinLoopHint();
    }

    fn hasDrained(self: *ReleaseAndJoinAfterDrain) bool {
        return self.drained.load(.acquire);
    }
};

test "a release between the worker's drain and join is retired before the worker exits" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var owner: net.OperationOwner = undefined;
    try owner.init(io);
    defer owner.join();

    var held: Counted = .{ .io = io, .sleep_s = 30 };
    try held.start(&owner);
    errdefer _ = owner.cancel(&held.operation);
    var hook: ReleaseAndJoinAfterDrain = .{ .owner = &owner };
    net.operation_owner.white_box.onNextDrained(&owner, .{ .ctx = &hook, .run = ReleaseAndJoinAfterDrain.run });
    owner.shutdown();
    try wait.until(io, wait.default_deadline_ms, &hook, ReleaseAndJoinAfterDrain.hasDrained);
    try std.testing.expect(joined(&held.operation));

    try std.testing.expect(owner.cancel(&held.operation));
    owner.join();
    try std.testing.expectEqual(@as(u32, 1), held.retired.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), net.operation_owner.white_box.active(&owner));
}
