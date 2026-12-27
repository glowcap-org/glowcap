//! A closing runtime asks the residents a provider package leased it to shut
//! down, and its close waits for each one's record. The package's release then
//! joins nothing. A resident the caller lends is never asked.

const std = @import("std");
const glowcap = @import("glowcap");
const residents = @import("residents.zig");
const pending = @import("../core_host/pending_fixture.zig");
const Rig = @import("../host_runtime_step/pressure_rig.zig").Rig;

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const net = glowcap.net;
const er = net.multiplexed_resident;

/// A resident with no connections: only its readiness and its shutdown.
const Resident = struct {
    wake: net.wake_channel.WakeChannel,
    /// What the first `shutdown` call answers.
    first: er.TeardownOutcome = .pending,
    /// What the call after the record answers.
    claimed: er.TeardownOutcome = .complete,
    calls: usize = 0,
    record_ready: bool = false,
    released: usize = 0,
    /// Whether `shutdown` had answered its last call before the release.
    settled_at_release: bool = false,
    settled: bool = false,
    /// A runtime this resident fails as it hands over its record, as a
    /// provider that breaks its contract inside a drained batch does.
    fails_at_record: ?*driver.HostRuntime = null,

    const vtable = net.MultiplexedResident.VTable{
        .readiness_fd = readinessFd,
        .drain_ready = drainReady,
        .try_read = tryRead,
        .try_write = tryWrite,
        .conn_close = connClose,
        .conn_remote_key = connRemoteKey,
        .shutdown = shutdown,
    };

    fn of(ctx: *anyopaque) *Resident {
        return @ptrCast(@alignCast(ctx));
    }

    fn resident(self: *Resident) net.MultiplexedResident {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The background work ended: publish the record.
    fn finish(self: *Resident) !void {
        self.record_ready = true;
        _ = try self.wake.nudge();
    }

    fn readinessFd(ctx: *anyopaque) i32 {
        return of(ctx).wake.read;
    }

    fn drainReady(ctx: *anyopaque, out: []er.ReadyEvent) er.ContractError!usize {
        const self = of(ctx);
        self.wake.drain() catch return error.ProviderContract;
        if (!self.record_ready or out.len == 0) return 0;
        self.record_ready = false;
        if (self.fails_at_record) |failed| failed.noteTerminalFailure(error.ProviderContract);
        out[0] = .{ .subject = 0, .events = er.ev_shutdown };
        return 1;
    }

    fn shutdown(ctx: *anyopaque) er.TeardownOutcome {
        const self = of(ctx);
        self.calls += 1;
        const outcome = if (self.calls == 1) self.first else self.claimed;
        self.settled = outcome != .pending;
        return outcome;
    }

    fn tryRead(_: *anyopaque, _: usize, _: []u8) isize {
        return -1;
    }

    fn tryWrite(_: *anyopaque, _: usize, _: []const u8) isize {
        return -1;
    }

    fn connClose(_: *anyopaque, _: usize, _: er.CloseMode) er.TeardownOutcome {
        return .complete;
    }

    fn connRemoteKey(_: *anyopaque, _: usize) er.ContractError!?glowcap.crypto.PeerKey {
        return null;
    }

    fn sameConfiguration(_: *anyopaque, _: *anyopaque) anyerror!bool {
        return false;
    }

    fn release(ctx: *anyopaque) ?driver.OperationFailure {
        const self = of(ctx);
        self.released += 1;
        self.settled_at_release = self.settled;
        return null;
    }
};

const profile: model.transport.Metadata = .{
    .symbol = "shutdown-fixture",
    .designator_scheme = .key,
    .wire_framing = .byte_stream,
    .max_packet_bytes = residents.frame_cap + 2048,
};

const Unhandled = struct {
    count: usize = 0,
    cause: ?anyerror = null,

    fn report(ctx: *anyopaque, failure: driver.OperationFailure) void {
        const self: *Unhandled = @ptrCast(@alignCast(ctx));
        self.count += 1;
        self.cause = failure.chain.cause;
    }
};

const Scene = struct {
    threaded: std.Io.Threaded,
    observed: residents.ObservedOpen = .{},
    unhandled: Unhandled = .{},
    resident: Resident,
    runtime: driver.HostRuntime,

    /// `lent_then_package` lends the resident and then names it in a package.
    const Lease = enum { package, lent, lent_then_package };

    fn init(self: *Scene, lease: Lease) !void {
        self.* = .{
            .threaded = std.Io.Threaded.init(std.testing.allocator, .{}),
            .resident = .{ .wake = try net.wake_channel.WakeChannel.open() },
            .runtime = undefined,
        };
        var options = self.observed.steppedOpts();
        options.unhandled_failure = .{ .ctx = &self.unhandled, .report = Unhandled.report };
        self.runtime = try driver.HostRuntime.init(std.testing.allocator, self.threaded.io(), .{}, .ephemeral, options);
        const registration: driver.HostRuntime.ProviderRegistration = .{ .profile = profile, .resident = self.resident.resident() };
        if (lease != .package) _ = try self.runtime.addResident(profile, self.resident.resident());
        if (lease != .lent) {
            var packaged = registration;
            if (lease == .lent_then_package) packaged.profile.symbol = "shutdown-fixture-again";
            try self.runtime.addProviderPackage(.{
                .registrations = &.{packaged},
                .owner = .{ .ctx = &self.resident, .same_configuration = Resident.sameConfiguration, .release = Resident.release },
            });
        }
    }

    fn deinit(self: *Scene) void {
        self.runtime.deinit();
        self.resident.wake.deinit();
        self.threaded.deinit();
    }

    /// Step until the close stops moving without the resident's record.
    fn settleSteps(self: *Scene) !void {
        for (0..8) |_| _ = try self.runtime.stepAny(0);
    }
};

test "a close waits for a leased resident's shutdown record and then completes" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();

    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try std.testing.expectEqual(@as(usize, 1), scene.resident.calls);
    try std.testing.expectEqual(driver.CloseOutcome.pending, scene.runtime.closeOutcome());

    try scene.resident.finish();
    // The step that claims the shutdown completes the close and says so.
    try std.testing.expectEqual(@as(?net.Progress, .idle), try scene.runtime.stepAny(0));
    try std.testing.expectEqual(@as(usize, 2), scene.resident.calls);
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 0), scene.resident.released);
}

test "the release that follows a completed close finds the resident shut down" {
    var scene: Scene = undefined;
    try scene.init(.package);
    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try scene.resident.finish();
    try scene.settleSteps();
    scene.deinit();
    try std.testing.expectEqual(@as(usize, 1), scene.resident.released);
    try std.testing.expect(scene.resident.settled_at_release);
}

test "a shutdown that completes within its verb completes the close in the same step" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();
    scene.resident.first = .complete;

    scene.runtime.beginClose(.cancel);
    // The step may park for its whole budget. It must not: nothing would
    // wake it, and the step that completes the close says so.
    try std.testing.expectEqual(@as(?net.Progress, .idle), try scene.runtime.stepAny(20_000));
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 1), scene.resident.calls);
}

test "a parked step wakes on the shutdown record" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();

    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try scene.resident.finish();
    try std.testing.expectEqual(@as(?net.Progress, .idle), try scene.runtime.stepAny(20_000));
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
}

test "a shutdown that fails within its verb is reported and completes the close" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();
    scene.resident.first = .{ .failed = .init(error.ShutdownFixtureFailed) };

    scene.runtime.beginClose(.cancel);
    try std.testing.expectEqual(@as(?net.Progress, .idle), try scene.runtime.stepAny(20_000));
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 1), scene.unhandled.count);
}

test "a resident lent before a package names it stays the caller's" {
    var scene: Scene = undefined;
    try scene.init(.lent_then_package);
    defer scene.deinit();

    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 0), scene.resident.calls);
}

test "a resident the caller lends is never asked to shut down" {
    var scene: Scene = undefined;
    try scene.init(.lent);
    defer scene.deinit();

    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 0), scene.resident.calls);
}

test "a failed shutdown reaches the unhandled-failure observer and the close completes" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();
    scene.resident.claimed = .{ .failed = .init(error.ShutdownFixtureFailed) };

    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try scene.resident.finish();
    try scene.settleSteps();
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 1), scene.unhandled.count);
    try std.testing.expectEqual(@as(?anyerror, error.ShutdownFixtureFailed), scene.unhandled.cause);
}

test "a release before the record arrives runs without a second ask" {
    var scene: Scene = undefined;
    try scene.init(.package);
    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try std.testing.expectEqual(driver.CloseOutcome.pending, scene.runtime.closeOutcome());
    scene.deinit();
    try std.testing.expectEqual(@as(usize, 1), scene.resident.calls);
    try std.testing.expectEqual(@as(usize, 1), scene.resident.released);
    try std.testing.expect(!scene.resident.settled_at_release);
}

test "a record nobody asked for changes nothing" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();
    try scene.resident.finish();
    _ = try scene.runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 0), scene.resident.calls);
    try std.testing.expectEqual(driver.CloseOutcome.pending, scene.runtime.closeOutcome());
}

test "a terminal failure ends the wait for a shutdown record" {
    var scene: Scene = undefined;
    try scene.init(.package);
    scene.runtime.beginClose(.cancel);
    try scene.settleSteps();
    try std.testing.expectEqual(driver.CloseOutcome.pending, scene.runtime.closeOutcome());

    // The record arrives in the batch that fails the runtime, which calls
    // no resident from then on.
    scene.resident.fails_at_record = &scene.runtime;
    try scene.resident.finish();
    try std.testing.expectError(error.LoopTerminal, scene.runtime.stepAny(0));
    try std.testing.expect(scene.runtime.closeOutcome() != .pending);
    try std.testing.expectEqual(@as(usize, 1), scene.resident.calls);
    scene.deinit();
    try std.testing.expectEqual(@as(usize, 1), scene.resident.released);
    try std.testing.expect(!scene.resident.settled_at_release);
}

test "a runtime that failed before its close asks no resident" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();

    scene.runtime.noteTerminalFailure(error.ProviderContract);
    scene.runtime.beginClose(.cancel);
    // tolerant: a failed runtime's step reports the failure this test latched.
    for (0..4) |_| _ = scene.runtime.stepAny(0) catch {};
    try std.testing.expectEqual(@as(usize, 0), scene.resident.calls);
    try std.testing.expect(scene.runtime.closeOutcome() != .pending);
}

test "a close asks no resident before its carriers retire" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .leased = true, .close_pends = true });
    defer rig.destroy();

    rig.runtime.beginClose(.cancel);
    for (0..8) |_| _ = try rig.stepQuiet();
    // The resident still holds the connection's close.
    try std.testing.expect(rig.resident.close_calls != 0);
    try std.testing.expectEqual(@as(usize, 0), rig.resident.shutdown_calls);
    try std.testing.expectEqual(driver.CloseOutcome.pending, rig.runtime.closeOutcome());

    rig.resident.close_ready = true;
    _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.resident.shutdown_calls);
    try std.testing.expectEqual(driver.CloseOutcome.closed, rig.runtime.closeOutcome());
}

test "a settle that completes the close just before a park still asks the resident" {
    var scene: Scene = undefined;
    try scene.init(.package);
    defer scene.deinit();
    scene.resident.first = .complete;

    // A local answer nobody has given holds a finishing close open.
    var resolver: u64 = 0;
    const holder = try pending.spawn(scene.runtime.core, pending.Holder, .{ .resolver = &resolver });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try scene.runtime.core.sendApplicationValues(holder, "hold", &.{}, arena.allocator());
    scene.runtime.core.releaseCapabilityTerminal(holder);
    try scene.settleSteps();
    try std.testing.expect(resolver != 0);

    scene.runtime.beginClose(.{ .finish = .unbounded });
    try scene.settleSteps();
    try std.testing.expectEqual(driver.CloseOutcome.pending, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 0), scene.resident.calls);

    // The settle arrives with its wake already read, so the step applies it
    // after its opening close work and nothing is left to end a park.
    const mailbox = try scene.runtime.settleMailbox();
    try mailbox.post(scene.threaded.io(), resolver, .{ .fulfilled = .{ .void = {} } });
    try mailbox.drainWake();
    const io = scene.threaded.io();
    const before = std.Io.Clock.awake.now(io);
    try std.testing.expectEqual(@as(?net.Progress, .idle), try scene.runtime.stepAny(5_000));
    const waited = before.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expectEqual(driver.CloseOutcome.closed, scene.runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 1), scene.resident.calls);
    try std.testing.expect(waited < 2_500);
}

test "a step that retires the close's last carrier as it returns wakes the step that asks" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .leased = true });
    defer rig.destroy();
    const runtime = &rig.runtime;
    // A stepped embedder parks on this descriptor between steps.
    var parked = [_]std.posix.pollfd{.{ .fd = try runtime.readinessDescriptor(), .events = std.posix.POLL.IN, .revents = 0 }};

    // A local answer nobody has given holds a finishing close open.
    var resolver: u64 = 0;
    const holder = try pending.spawn(runtime.core, pending.Holder, .{ .resolver = &resolver });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try runtime.core.sendApplicationValues(holder, "hold", &.{}, arena.allocator());
    runtime.core.releaseCapabilityTerminal(holder);
    for (0..8) |_| _ = try rig.stepQuiet();
    try std.testing.expect(resolver != 0);

    runtime.beginClose(.{ .finish = .unbounded });
    for (0..8) |_| _ = try rig.stepQuiet();
    try std.testing.expectEqual(driver.CloseOutcome.pending, runtime.closeOutcome());
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&parked, 0));

    // The step applies the settle after its opening close work, closes the
    // wire, and returns for the closed session before it could ask.
    const mailbox = try runtime.settleMailbox();
    try mailbox.post(rig.threaded.io(), resolver, .{ .fulfilled = .{ .void = {} } });
    try mailbox.drainWake();
    _ = try rig.stepQuiet();
    try std.testing.expectEqual(@as(usize, 0), rig.resident.shutdown_calls);
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&parked, 0));
    _ = try rig.stepQuiet();
    try std.testing.expectEqual(@as(usize, 1), rig.resident.shutdown_calls);
    try std.testing.expectEqual(driver.CloseOutcome.closed, runtime.closeOutcome());
}

/// A dialing resident that offers `shutdown` and notes whether it was asked
/// while a dial was still in flight.
const DialingResident = struct {
    const Dialer = residents.AcceptOwnershipResident;
    var runtime: *driver.HostRuntime = undefined;
    var calls: usize = 0;
    var asked_mid_dial: bool = false;

    const vtable = offered: {
        var table = Dialer.vtable;
        table.shutdown = shutdown;
        break :offered table;
    };

    fn shutdown(ctx: *anyopaque) er.TeardownOutcome {
        const dialer: *Dialer = @ptrCast(@alignCast(ctx));
        calls += 1;
        if (dialer.pending_connect != null) asked_mid_dial = true;
        return .complete;
    }

    fn closeRuntime(_: *anyopaque) void {
        runtime.beginClose(.{ .finish = .{ .ms = 20 } });
    }

    fn sameConfiguration(_: *anyopaque, _: *anyopaque) anyerror!bool {
        return false;
    }

    fn release(_: *anyopaque) ?driver.OperationFailure {
        return null;
    }
};

test "a close asks no resident while a blocking dial on it is in flight" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var dialer = try DialingResident.Dialer.init();
    defer dialer.deinit();
    dialer.hold_connect = true;
    dialer.dial_start_hook = DialingResident.closeRuntime;
    DialingResident.calls = 0;
    DialingResident.asked_mid_dial = false;

    var options = residents.opts;
    options.handshake = .{ .ms = 200 };
    var runtime = try driver.HostRuntime.init(std.testing.allocator, threaded.io(), .{}, .ephemeral, options);
    defer runtime.deinit();
    DialingResident.runtime = &runtime;
    try runtime.addProviderPackage(.{
        .registrations = &.{.{
            .profile = .{ .symbol = DialingResident.Dialer.transport, .designator_scheme = .address },
            .resident = .{ .ctx = &dialer, .vtable = &DialingResident.vtable },
        }},
        .owner = .{ .ctx = &dialer, .same_configuration = DialingResident.sameConfiguration, .release = DialingResident.release },
    });

    // The close begins inside the dial's start, so its grace expires inside
    // the wait that follows, with the dial still unanswered.
    const dialed = runtime.connectLocator(.{
        .transport = DialingResident.Dialer.transport,
        .designator = "remote.test:1",
        .hints = glowcap.ocapn.model.Hints.emptyFalse(),
    }, .inherit);
    try std.testing.expectError(error.HandshakeTimedOut, dialed);
    try std.testing.expectEqual(@as(usize, 1), dialer.cancel_connect_calls);
    try std.testing.expectEqual(@as(usize, 0), DialingResident.calls);
    // The step after the dial unwinds asks, and the close completes.
    _ = try runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 1), DialingResident.calls);
    try std.testing.expect(!DialingResident.asked_mid_dial);
    try std.testing.expect(runtime.closeOutcome() != .pending);
}
