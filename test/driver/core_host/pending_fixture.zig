//! The fixture the pending-promise tests share: two Hosts joined by one
//! session, a target on the first that records what reaches it, and actors
//! that hold or forward an answer.

const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("harness.zig");
const test_host = @import("../../support/core_host.zig");

const core = glowcap.driver.core;
const a = std.testing.allocator;

/// Records each verb in arrival order and answers with its own name.
pub const Target = struct {
    log: *std.ArrayList([]const u8),

    pub fn handle(self: *Target, turn: *core.HostTurn, verb: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        try self.log.append(a, try a.dupe(u8, verb orelse ""));
        return .{ .string = "from the target" };
    }
};

/// Holds its answer until the test settles it through `resolver`.
pub const Holder = struct {
    resolver: *u64,

    pub fn handle(self: *Holder, turn: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        self.resolver.* = try turn.deferAnswer();
        return .{ .void = {} };
    }
};

/// Forwards every call to `target`, so its caller's answer is the target's.
pub const Forwarder = struct {
    target: core.Capability,
    refused: *?anyerror,

    pub fn handle(self: *Forwarder, turn: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        defer turn.releaseArguments(args);
        return turn.forward(self.target, "forwarded", &.{}) catch |err| {
            self.refused.* = err;
            return err;
        };
    }
};

pub fn spawn(host: *core.Host, comptime B: type, initial: B) !core.Capability {
    const reservation = try host.reserveFreshCapability(null);
    const actor = try host.vat.spawn(core.Hosting(B), .{ .inner = initial });
    return host.adoptReservedLocalCapability(reservation, actor);
}

/// Counts the tells the Host could not deliver, by whether the error is the
/// one the test expects. The test installs `observer` on the Host's Vat.
pub const Undelivered = struct {
    observer: glowcap.actors.ToldFailureObserver = .{ .func = hear },
    expected: anyerror,
    named: usize = 0,
    other: usize = 0,

    fn hear(observer: *const glowcap.actors.ToldFailureObserver, failure: glowcap.actors.ToldFailure) void {
        const self: *Undelivered = @alignCast(@constCast(@fieldParentPtr("observer", observer)));
        if (failure == .undelivered and failure.undelivered.err == self.expected) self.named += 1 else self.other += 1;
    }
};

/// Two Hosts, a target on the first, and promises there that stay pending
/// until the test settles them.
pub const Fixture = struct {
    host: core.Host,
    partner: core.Host,
    pair: h.Pair,
    dials: std.ArrayList(h.ParkedDial) = .empty,
    arena: std.heap.ArenaAllocator,
    log: std.ArrayList([]const u8) = .empty,
    target: core.Capability,

    pub fn init(self: *Fixture, seed: u8, address: []const u8) !void {
        return self.initLimits(seed, address, .{});
    }

    pub fn initLimits(self: *Fixture, seed: u8, address: []const u8, limits: glowcap.ocapn.engine.SessionLimits) !void {
        return self.initWith(seed, address, .{ .limits = limits });
    }

    pub const Setup = struct {
        limits: glowcap.ocapn.engine.SessionLimits = .{},
        /// The first Host's actor queue limits, when not the defaults.
        queue: ?glowcap.actors.QueueLimits = null,
        /// Backs the first Host, so a test can refuse its allocations.
        allocator: std.mem.Allocator = a,
    };

    pub fn initWith(self: *Fixture, seed: u8, address: []const u8, setup: Setup) !void {
        self.* = .{
            .host = test_host.init(setup.allocator, @splat(seed), .{ .thread_policy = .unchecked, .limits = setup.limits }),
            .partner = test_host.init(a, @splat(seed + 1), .{ .thread_policy = .unchecked }),
            .pair = undefined,
            .arena = std.heap.ArenaAllocator.init(a),
            .target = undefined,
        };
        errdefer {
            self.arena.deinit();
            self.partner.deinit();
            self.host.deinit();
        }
        if (setup.queue) |queue| try self.host.setIngressLimits(queue);
        self.pair = try h.host_pair.openPair(&self.host, &self.partner, address);
        self.target = try spawn(&self.host, Target, .{ .log = &self.log });
    }

    pub fn deinit(self: *Fixture) void {
        self.host.releaseCapabilityTerminal(self.target);
        for (self.log.items) |verb| a.free(verb);
        self.log.deinit(a);
        self.arena.deinit();
        h.deinitParked(a, &self.dials);
        self.partner.deinit();
        self.host.deinit();
    }

    pub fn pump(self: *Fixture) !void {
        try h.pumpToQuiescence(a, &.{ &self.host, &self.partner }, &.{self.pair}, &self.dials);
    }

    /// A promise for an answer nobody has given yet. `resolver` settles it.
    pub fn pendingPromise(self: *Fixture, resolver: *u64) !core.Capability {
        const holder = try spawn(&self.host, Holder, .{ .resolver = resolver });
        defer self.host.releaseCapabilityTerminal(holder);
        const vow = try self.host.sendValues(self.pair.a, holder, "hold", &.{}, self.arena.allocator());
        const promise = try self.host.vowCapability(vow);
        try self.pump();
        try std.testing.expect(resolver.* != 0);
        return promise;
    }

    /// The first Host's handle on `home`, an actor of the partner's.
    pub fn carry(self: *Fixture, home: core.Capability, seed: u8) !core.Capability {
        const swiss = try self.partner.publishDurableCapability(@splat(seed), home);
        var fetched: h.CapturedRef = .{};
        try self.host.vowOn(try self.host.fetch(self.pair.a, swiss.slice()), .{ .ctx = &fetched, .func = h.CapturedRef.record });
        try self.pump();
        return self.host.liftCapability(self.pair.a, try fetched.require());
    }

    pub fn settle(self: *Fixture, resolver: u64, to: core.Capability) !void {
        try self.host.resolverFulfillValue(resolver, .{ .capability = to }, self.arena.allocator());
        try self.pump();
    }

    pub fn expectLog(self: *Fixture, expected: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, self.log.items.len);
        for (expected, self.log.items) |want, got| try std.testing.expectEqualStrings(want, got);
    }
};

pub fn expectTargetReply(call: *core.Host.Call) !void {
    try std.testing.expect(call.result() == .ready);
    try std.testing.expectEqualStrings("from the target", call.result().ready.string);
}
