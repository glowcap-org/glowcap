//! A stepped runtime returns to its embedder when the Host's scheduler
//! yields. An actor that tells itself keeps the Host's work queue full, and
//! each step still ends after a finite slice, answers progress, and leaves
//! the readiness descriptor raised for the work that remains.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const driver_core = driver.core;

const harness = @import("harness.zig");

const SelfTeller = struct {
    remaining: *usize,
    own: *const driver_core.Capability,

    pub fn handle(self: *SelfTeller, turn: *driver_core.HostTurn, _: ?[]const u8, _: driver_core.Args) !driver_core.Value {
        if (self.remaining.* != 0) {
            self.remaining.* -= 1;
            try turn.tell(self.own.*, "again", &.{});
        }
        return .void;
    }
};

test "host runtime: a stepped drain returns to the embedder at each scheduler yield" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{}, .ephemeral, harness.steppedQuiet());
    defer runtime.deinit();
    const core = runtime.core;

    const turns = 16 * runtime.core.opts.host_work_quantum;
    var remaining: usize = turns;
    var own: driver_core.Capability = undefined;
    const reservation = try core.reserveFreshCapability(null);
    const actor = try core.vat.spawn(driver_core.Hosting(SelfTeller), .{ .inner = .{ .remaining = &remaining, .own = &own } });
    own = core.adoptReservedLocalCapability(reservation, actor);
    defer core.releaseCapabilityTerminal(own, null);

    const call = try core.callLocalCapability(allocator, own, "again", &.{}, 512);
    defer call.deinit();

    var fds = [_]std.posix.pollfd{.{ .fd = try runtime.readinessDescriptor(), .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expect((try runtime.stepAny(0)) != null);
    try std.testing.expect(remaining != 0);
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 0));

    var steps: usize = 1;
    while (try runtime.stepAny(0)) |_| steps += 1;
    try std.testing.expectEqual(@as(usize, 0), remaining);
    try std.testing.expect(steps > 2);
    try std.testing.expect(steps <= turns);
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
}

test "host runtime: a close that completes over yielded work leaves the readiness descriptor quiet" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{}, .ephemeral, harness.steppedQuiet());
    defer runtime.deinit();
    const core = runtime.core;

    var remaining: usize = 16 * runtime.core.opts.host_work_quantum;
    var own: driver_core.Capability = undefined;
    const reservation = try core.reserveFreshCapability(null);
    const actor = try core.vat.spawn(driver_core.Hosting(SelfTeller), .{ .inner = .{ .remaining = &remaining, .own = &own } });
    own = core.adoptReservedLocalCapability(reservation, actor);
    defer core.releaseCapabilityTerminal(own, null);

    const call = try core.callLocalCapability(allocator, own, "again", &.{}, 512);
    defer call.deinit();

    // The first step leaves work behind and raises the wake for it. The close
    // then completes inside a later step. That step answers progress and
    // consumes the wake: no step after a completed close would.
    var fds = [_]std.posix.pollfd{.{ .fd = try runtime.readinessDescriptor(), .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expect((try runtime.stepAny(0)) != null);
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 0));
    runtime.beginClose(.cancel);
    var rounds: usize = 0;
    var completing: ?glowcap.net.Progress = null;
    while (runtime.closeOutcome() == .pending and rounds < 64) : (rounds += 1) completing = try runtime.stepAny(0);
    try std.testing.expect(runtime.closeOutcome() != .pending);
    try std.testing.expect(completing != null);
    try std.testing.expectEqual(@as(?glowcap.net.Progress, null), try runtime.stepAny(0));
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
}
