//! An accepting resident's listener and the observer it reports arrivals
//! to, shared by the tests that drive accepted connections.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const driver_core = driver.core;
const model = glowcap.ocapn.model;
const net = glowcap.net;
const residents = @import("../host_runtime_multiplexed/residents.zig");
const Accepting = residents.AcceptOwnershipResident;

/// The accept observer: each reservation takes a slot from the runtime's own
/// allocator, as the C driver's event queue does, so the refusal can land on
/// the observer's reservation as well as on the runtime's.
pub const Arrivals = struct {
    allocator: std.mem.Allocator,
    slots: [2]?*u8 = @splat(null),
    held: usize = 0,
    reserve_refused: usize = 0,
    released: usize = 0,
    arrival_failures: usize = 0,
    arrival_cause: ?anyerror = null,
    listener_failures: usize = 0,
    /// When set, `opened` refuses the session, as a claim that cannot be made does.
    refuse_open: bool = false,
    /// When set, `reserve` refuses, as an observer whose queue cannot grow does.
    refuse_reserve: bool = false,
    opened_sessions: usize = 0,

    fn of(ctx: *anyopaque) *Arrivals {
        return @ptrCast(@alignCast(ctx));
    }

    fn reserve(ctx: *anyopaque, _: u64) anyerror!void {
        const self = of(ctx);
        if (self.refuse_reserve) return error.OutOfMemory;
        self.slots[self.held] = self.allocator.create(u8) catch |err| {
            self.reserve_refused += 1;
            return err;
        };
        self.held += 1;
    }

    fn release(ctx: *anyopaque, _: u64) void {
        const self = of(ctx);
        std.debug.assert(self.held != 0);
        self.held -= 1;
        self.allocator.destroy(self.slots[self.held].?);
        self.slots[self.held] = null;
        self.released += 1;
    }

    /// Free the slots still held when the runtime goes: a listener's seat is
    /// never released, because retiring the listener consumes it.
    pub fn dropSlots(self: *Arrivals) void {
        for (&self.slots) |*slot| {
            if (slot.*) |held| self.allocator.destroy(held);
            slot.* = null;
        }
        self.held = 0;
    }

    fn opened(ctx: *anyopaque, _: u64, _: *driver_core.HostSession) !void {
        const self = of(ctx);
        if (self.refuse_open) return error.OutOfMemory;
        // A session consumes its reservation, as the C driver's ACCEPTED does.
        self.held -= 1;
        self.allocator.destroy(self.slots[self.held].?);
        self.slots[self.held] = null;
        self.opened_sessions += 1;
    }

    fn arrivalFailed(ctx: *anyopaque, _: u64, failure: driver.OperationFailure) void {
        const self = of(ctx);
        self.arrival_failures += 1;
        self.arrival_cause = failure.chain.cause;
    }

    fn failed(ctx: *anyopaque, _: u64, _: driver.OperationFailure) void {
        of(ctx).listener_failures += 1;
    }

    pub fn observer(self: *Arrivals) driver.HostRuntime.SessionAcceptObserver {
        return .{
            .ctx = self,
            .reserve = reserve,
            .release = release,
            .abandoned = release,
            .retired = release,
            .arrival_failed = arrivalFailed,
            .opened = opened,
            .failed = failed,
        };
    }
};

/// A runtime over one accepting resident, whose listener reports to
/// `arrivals`, for the provider-contract cases.
pub const Provider = struct {
    threaded: std.Io.Threaded,
    resident: Accepting,
    arrivals: Arrivals,
    seat: usize = 0,
    runtime: driver.HostRuntime,
    vtable: net.MultiplexedResident.VTable,

    pub fn create(self: *Provider, dialer: bool) !void {
        const allocator = std.testing.allocator;
        self.threaded = std.Io.Threaded.init(allocator, .{});
        errdefer self.threaded.deinit();
        self.resident = try Accepting.init();
        errdefer self.resident.deinit();
        self.arrivals = .{ .allocator = allocator };
        self.vtable = Accepting.vtable;
        if (!dialer) self.vtable.dial = null;
        self.runtime = try driver.HostRuntime.init(allocator, self.threaded.io(), .{}, .ephemeral, residents.opts);
        errdefer self.runtime.deinit();
        _ = try self.runtime.addResident(
            .{ .symbol = Accepting.transport, .designator_scheme = .address },
            .{ .ctx = &self.resident, .vtable = &self.vtable },
        );
        var listener = try self.runtime.bindListener(Accepting.transport, "", .inherit);
        errdefer if (self.runtime.closeListener(&listener)) |failure| self.runtime.noteTerminalOperationFailure(failure);
        try self.runtime.core.setAdvertisedLocator(.{
            .transport = Accepting.transport,
            .designator = "resident.test:1",
            .hints = model.Hints.emptyFalse(),
        });
        try self.runtime.activateListener(&listener, 7, self.arrivals.observer());
        _ = try self.runtime.stepAny(0);
        self.seat = self.arrivals.held;
    }

    pub fn destroy(self: *Provider) void {
        _ = self.destroyOutcome();
    }

    pub fn destroyOutcome(self: *Provider) ?driver.OperationFailure {
        defer self.threaded.deinit();
        defer self.resident.deinit();
        defer self.arrivals.dropSlots();
        return self.runtime.deinitOutcome();
    }

    /// The latched chain, and every later step reports the same cause.
    pub fn expectLatched(self: *Provider, cause: anyerror) !void {
        const latched = self.runtime.terminal_failure orelse return error.NotLatched;
        try std.testing.expectEqual(cause, latched.chain.cause);
        try std.testing.expectEqual(@as(?anyerror, null), latched.chain.secondary_cause);
        try std.testing.expectEqual(@as(u16, 0), latched.chain.secondary_count);
        try std.testing.expectError(error.LoopTerminal, self.runtime.stepAny(0));
        try std.testing.expectError(error.LoopTerminal, self.runtime.stepAny(0));
    }
};
