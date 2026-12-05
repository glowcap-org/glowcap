//! A settle the mailbox applies under memory pressure. The resolver verb that
//! runs out of memory committed nothing, so an operational owner keeps the row
//! at the head as memory debt and applies it once memory returns, in order and
//! exactly once. A terminal owner arms no retry and consumes it with the other
//! refusals.
//!
//! The resolvers are local deferred answers on the runtime's own core, and the
//! shortage is a `FailingOnce` on the runtime's allocator, so the refusal lands
//! inside the resolver verb and nowhere else. Time is a `SteppedClock` the test
//! advances to the retry deadline.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const driver_core = driver.core;
const HostRuntime = driver.HostRuntime;
const harness = @import("host_runtime_step/harness.zig");
const FailingOnce = @import("../support/failing_once.zig").FailingOnce;
const SteppedClock = @import("../support/stepped_clock.zig").SteppedClock;

const a = std.testing.allocator;

/// Defers every call's answer and records the resolver id.
const Deferring = struct {
    calls: *usize,
    resolvers: *[2]u64,

    pub fn handle(self: *@This(), turn: *driver_core.HostTurn, _: ?[]const u8, args: driver_core.Args) !driver_core.Value {
        const arg_values = try args.values();
        defer turn.releaseValues(arg_values);
        self.resolvers[self.calls.*] = try turn.deferAnswer();
        self.calls.* += 1;
        return .{ .void = {} };
    }
};

const retry_ms = HostRuntime.testing.memory_retry_ms;

const Rig = struct {
    failing: FailingOnce,
    clock: SteppedClock,
    runtime: HostRuntime,
    mailbox: *driver.SettleMailbox,
    calls: usize = 0,
    resolvers: [2]u64 = .{ 0, 0 },
    target: driver_core.Capability = undefined,
    pending: [2]?*driver_core.Host.Call = .{ null, null },

    /// A runtime whose core holds `count` deferred local answers.
    fn init(self: *Rig, count: usize) !void {
        self.* = .{
            .failing = FailingOnce.init(a, std.math.maxInt(usize)),
            .clock = SteppedClock.init(std.testing.io, 0, std.time.ns_per_us),
            .runtime = undefined,
            .mailbox = undefined,
        };
        self.runtime = try HostRuntime.init(self.failing.allocator(), self.clock.io(), .{}, .ephemeral, harness.steppedQuiet());
        errdefer self.runtime.deinit();
        self.mailbox = try self.runtime.settleMailbox();
        const host = self.runtime.core;
        const reservation = try host.reserveFreshCapability(null);
        const actor = try host.vat.spawn(driver_core.Hosting(Deferring), .{ .inner = .{ .calls = &self.calls, .resolvers = &self.resolvers } });
        self.target = host.adoptReservedLocalCapability(reservation, actor);
        for (self.pending[0..count]) |*slot| {
            slot.* = try host.callLocalCapability(a, self.target, "work", &.{.{ .integer = 1 }}, 512);
        }
        while (self.calls < count) _ = try self.runtime.stepAny(0);
    }

    fn deinit(self: *Rig) void {
        for (self.pending) |call| if (call) |c| c.deinit();
        self.runtime.core.releaseCapabilityTerminal(self.target, null);
        self.runtime.deinit();
    }

    fn post(self: *Rig, index: usize) !void {
        try self.mailbox.post(std.testing.io, self.resolvers[index], .{ .fulfilled = .{ .string = "settled" } });
    }

    /// Refuse the next allocation, and every later one while `lasting`.
    fn starve(self: *Rig, lasting: bool) void {
        self.failing.lasting = lasting;
        self.failing.fail_index = self.failing.alloc_index;
    }

    fn feed(self: *Rig) void {
        self.failing.fail_index = std.math.maxInt(usize);
    }

    fn ready(self: *const Rig, index: usize) bool {
        return self.pending[index].?.result() == .ready;
    }
};

test "a settle out of memory stays in the mailbox as debt and applies once when memory returns" {
    var rig: Rig = undefined;
    try rig.init(1);
    defer rig.deinit();
    const runtime = &rig.runtime;
    try rig.post(0);

    rig.starve(true);
    try HostRuntime.testing.applySettleMailbox(runtime);
    rig.feed();
    try std.testing.expect(rig.failing.induced);
    try std.testing.expect(runtime.terminalFailure() == null);
    try std.testing.expectEqual(@as(usize, 1), rig.mailbox.count);
    try std.testing.expect(runtime.core.memory_retry_due_ms != null);
    try std.testing.expect(!rig.ready(0));

    rig.clock.advanceMs(retry_ms);
    var steps: usize = 0;
    while (!rig.ready(0)) : (steps += 1) {
        if (steps == 8) return error.SettleNeverApplied;
        _ = try runtime.stepAny(0);
    }
    try std.testing.expect(runtime.terminalFailure() == null);
    try std.testing.expectEqual(@as(usize, 0), rig.mailbox.count);
    try std.testing.expectEqual(@as(usize, 0), runtime.core.resolver_index.count());
    _ = try runtime.stepAny(0);
    try std.testing.expect(rig.ready(0));
}

test "a retained settle is not applied again before the retry deadline, and is applied at it" {
    var rig: Rig = undefined;
    try rig.init(1);
    defer rig.deinit();
    const runtime = &rig.runtime;
    try rig.post(0);

    rig.starve(false);
    try HostRuntime.testing.applySettleMailbox(runtime);
    try std.testing.expect(rig.failing.induced);
    try std.testing.expectEqual(@as(usize, 1), rig.mailbox.count);

    // Memory is back, so any verb call now would apply the row.
    for (0..4) |_| _ = try runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 1), rig.mailbox.count);
    try std.testing.expect(runtime.core.memory_retry_due_ms != null);

    rig.clock.advanceMs(retry_ms);
    _ = try runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 0), rig.mailbox.count);
    try std.testing.expectEqual(@as(usize, 0), runtime.core.resolver_index.count());
    try std.testing.expect(runtime.terminalFailure() == null);
}

test "a settle out of memory holds its place: no later row applies ahead of it, and a full ring refuses the poster" {
    var rig: Rig = undefined;
    try rig.init(2);
    defer rig.deinit();
    try rig.post(0);
    try rig.post(1);

    // One refusal: under the old rule the first row was consumed and the
    // second applied past it.
    rig.starve(false);
    try std.testing.expectError(error.OutOfMemory, rig.mailbox.apply(std.testing.io, rig.runtime.core, .retain));
    try std.testing.expect(rig.failing.induced);
    try std.testing.expectEqual(@as(usize, 2), rig.mailbox.count);
    try std.testing.expectEqual(@as(usize, 2), rig.runtime.core.resolver_index.count());
    try std.testing.expect(!rig.ready(0) and !rig.ready(1));

    // The retained row keeps its slot.
    const free_slots = rig.mailbox.slots.len - rig.mailbox.count;
    for (0..free_slots) |_| try rig.post(1);
    try std.testing.expectError(error.MailboxFull, rig.post(1));

    try rig.mailbox.apply(std.testing.io, rig.runtime.core, .retain);
    try std.testing.expectEqual(@as(usize, 0), rig.mailbox.count);
    try std.testing.expect(rig.ready(0) and rig.ready(1));
}

test "a refusal ahead of a settle out of memory still ends the runtime with its own cause" {
    var rig: Rig = undefined;
    try rig.init(1);
    defer rig.deinit();
    const runtime = &rig.runtime;
    const never_minted = std.math.maxInt(u64);
    try rig.mailbox.post(std.testing.io, never_minted, .{ .fulfilled = .{ .string = "settled" } });
    try rig.post(0);

    // A never-minted id refuses before allocating, so the one refusal lands
    // in the second row's verb.
    rig.starve(false);
    try std.testing.expectError(error.NoSuchResolver, HostRuntime.testing.applySettleMailbox(runtime));
    try std.testing.expect(rig.failing.induced);
    try std.testing.expectEqual(error.NoSuchResolver, runtime.terminalFailure().?.chain.cause);
    // The retained row waits for the cleanup pass.
    try std.testing.expectEqual(@as(usize, 1), rig.mailbox.count);
    try std.testing.expect(!rig.ready(0));
}

test "a terminal runtime consumes a settle out of memory and returns the cause" {
    var rig: Rig = undefined;
    try rig.init(1);
    defer rig.deinit();
    const runtime = &rig.runtime;
    runtime.noteTerminalFailure(error.ProviderInternal);
    try rig.post(0);

    rig.starve(true);
    const applied = HostRuntime.testing.applySettleMailboxWith(runtime, .cleanup_only);
    rig.feed();
    try std.testing.expectError(error.OutOfMemory, applied);
    try std.testing.expectEqual(@as(usize, 0), rig.mailbox.count);
    try std.testing.expectEqual(@as(?i64, null), runtime.core.memory_retry_due_ms);
    try std.testing.expectEqual(error.ProviderInternal, runtime.terminalFailure().?.chain.cause);
    // The resolver stays live for its session's release to break.
    try std.testing.expectEqual(@as(usize, 1), runtime.core.resolver_index.count());
    try std.testing.expect(!rig.ready(0));
}
