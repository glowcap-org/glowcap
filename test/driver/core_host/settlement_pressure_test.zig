//! A promise one Host settles for several partners, while one session is at
//! its waterline (ADR-0017). A settlement waits on the session that refused
//! it, which can be the home of the value and not the partner that hears it.
//! A partner with room hears its own settlement meanwhile.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const pressure_support = @import("../../support/pressure.zig");

const harness = @import("harness.zig");
const CapturedRef = harness.CapturedRef;
const Pair = harness.Pair;
const actors = glowcap.actors;
const driver = glowcap.driver;
const engine = glowcap.ocapn.engine;
const Host = driver.core.Host;

/// Defers its answer and records the resolver.
const Later = struct {
    resolver: *u64,

    pub fn handle(self: *Later, turn: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        self.resolver.* = try turn.deferAnswer();
        return .{ .void = {} };
    }
};

/// Keeps the capability it is handed.
const Inbox = struct {
    kept: *?driver.Capability,

    pub fn handle(self: *Inbox, _: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        self.kept.* = try args.capability(0);
        return .{ .void = {} };
    }
};

/// What one partner heard of the promise it listens on, and how often.
const Heard = struct {
    fulfilled: usize = 0,
    broken: usize = 0,

    fn record(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const self: *Heard = @ptrCast(@alignCast(ctx.?));
        switch (resolution) {
            .fulfilled => self.fulfilled += 1,
            .broken, .give => self.broken += 1,
        }
    }

    fn expect(self: Heard, fulfilled: usize, broken: usize) !void {
        try std.testing.expectEqual(fulfilled, self.fulfilled);
        try std.testing.expectEqual(broken, self.broken);
    }
};

/// A partner's object, which listens on the promise it is handed.
const Listener = struct {
    heard: *Heard,

    pub fn handle(self: *Listener, turn: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        const promise = try args.capability(0);
        defer turn.releaseValues(&.{.{ .capability = promise }});
        switch (try turn.host.resolveCapability(turn.session.?, promise)) {
            .pending => |vow| try turn.host.vowOn(vow, .{ .ctx = self.heard, .func = Heard.record }),
            .resolved => return error.PromiseAlreadySettled,
        }
        return .{ .void = {} };
    }
};

/// Partners `a` and `b` listen on one promise the server owns, and `home`
/// has handed the server a promise of its own. The value the server settles
/// with names that promise, so telling either partner needs a listen sent to
/// `home`.
const Scene = struct {
    allocator: std.mem.Allocator,
    a: Host,
    b: Host,
    home: Host,
    server: Host,
    dials: std.ArrayList(harness.ParkedDial) = .empty,
    to_a: Pair,
    to_b: Pair,
    to_home: Pair,
    arena: std.heap.ArenaAllocator,
    resolver: u64 = 0,
    /// Held until the server goes.
    promise: driver.Capability,
    home_resolver: u64 = 0,
    homed: ?driver.Capability = null,
    heard_a: Heard = .{},
    heard_b: Heard = .{},
    held: ?pressure_support.Hold = null,

    /// `self` stays in place until `deinit`.
    fn init(self: *Scene) !void {
        const allocator = std.testing.allocator;
        const options = Host.Options.init(.unchecked, harness.frame_cap);
        self.* = .{
            .allocator = allocator,
            .a = test_host.init(allocator, @splat(0x61), options),
            .b = test_host.init(allocator, @splat(0x62), options),
            .home = test_host.init(allocator, @splat(0x63), options),
            .server = test_host.init(allocator, @splat(0x64), options),
            .to_a = undefined,
            .to_b = undefined,
            .to_home = undefined,
            .arena = .init(allocator),
            .promise = undefined,
        };
        errdefer self.deinit();
        self.to_a = try harness.openPair(allocator, &self.a, &self.server, "127.0.0.1:7111", &self.dials);
        self.to_b = try harness.openPair(allocator, &self.b, &self.server, "127.0.0.1:7112", &self.dials);
        self.to_home = try harness.openPair(allocator, &self.home, &self.server, "127.0.0.1:7113", &self.dials);

        _ = try self.to_home.b.served.publish(&self.server.vat, "inbox", driver.core.Hosting(Inbox), .{ .inner = .{ .kept = &self.homed } });
        const given = try owedPromise(&self.home, self.to_home.a, &self.home_resolver, self.arena.allocator());
        defer self.home.releaseCapabilityTerminal(given);
        try self.pass(&self.home, self.to_home.a, "inbox", given);
        try std.testing.expect(self.home_resolver != 0);
        try std.testing.expect(self.server.capabilities.resolve(self.homed.?).? == .remote);

        self.promise = try owedPromise(&self.server, self.to_a.b, &self.resolver, self.arena.allocator());
        for ([_]struct { *Host, Pair, *Heard }{
            .{ &self.a, self.to_a, &self.heard_a },
            .{ &self.b, self.to_b, &self.heard_b },
        }) |partner| {
            const host, const pair, const heard = partner;
            _ = try pair.a.served.publish(&host.vat, "listener", driver.core.Hosting(Listener), .{ .inner = .{ .heard = heard } });
            try self.pass(&self.server, pair.b, "listener", self.promise);
        }
        try std.testing.expect(self.resolver != 0);
    }

    fn deinit(self: *Scene) void {
        if (self.held != null) self.release();
        self.arena.deinit();
        harness.deinitParked(self.allocator, &self.dials);
        self.server.deinit();
        self.home.deinit();
        self.b.deinit();
        self.a.deinit();
    }

    /// Hold `session` at its waterline until `release`.
    fn hold(self: *Scene, session: *driver.core.HostSession) !void {
        self.held = try pressure_support.hold(session.served.port.peer);
    }

    fn release(self: *Scene) void {
        self.held.?.release();
        self.held = null;
    }

    /// A promise `host` owns until its resolver is used.
    fn owedPromise(host: *Host, session: *driver.core.HostSession, resolver: *u64, arena: std.mem.Allocator) !driver.Capability {
        const reservation = try host.reserveFreshCapability(null);
        const later = host.adoptReservedLocalCapability(reservation, try host.vat.spawn(driver.core.Hosting(Later), .{ .inner = .{ .resolver = resolver } }));
        defer host.releaseCapabilityTerminal(later);
        return host.vowCapability(try host.sendValues(session, later, "ask", &.{}, arena));
    }

    /// Hand `capability` to the object the partner published as `name`.
    fn pass(self: *Scene, host: *Host, session: *driver.core.HostSession, name: []const u8, capability: driver.Capability) !void {
        var fetched: CapturedRef = .{};
        try host.vowOn(try host.fetch(session, name), .{ .ctx = &fetched, .func = CapturedRef.record });
        try self.pump();
        const object = try host.liftCapability(session, try fetched.require());
        defer host.releaseCapabilityTerminal(object);
        _ = try host.sendValues(session, object, "take", &.{.{ .capability = capability }}, self.arena.allocator());
        try self.pump();
    }

    fn pump(self: *Scene) !void {
        try harness.pumpToQuiescence(
            self.allocator,
            &.{ &self.a, &self.b, &self.home, &self.server },
            &.{ self.to_a, self.to_b, self.to_home },
            &self.dials,
        );
    }

    /// Exchange frames until a round moves none, with sessions held full.
    fn pumpUnderPressure(self: *Scene) !void {
        for (0..64) |_| {
            const moved = try harness.shuttleAll(&.{ self.to_a, self.to_b, self.to_home });
            const acted = try harness.drainActions(self.allocator, &.{ &self.a, &self.b, &self.home, &self.server }, &self.dials);
            if (!moved and !acted) return;
        }
        return error.PumpDidNotQuiesce;
    }

    /// Settle the server's promise with data that names the home's promise.
    fn settleWithHomed(self: *Scene) !void {
        const items = [_]driver.Value{ .{ .string = "from home" }, .{ .capability = self.homed.? } };
        try self.server.resolverFulfillValue(self.resolver, .{ .list = &items }, self.arena.allocator());
    }
};

test "a settlement the value's home refuses reaches a finishing partner once when only the home drains" {
    for ([_]bool{ false, true }) |first| {
        var scene: Scene = undefined;
        try scene.init();
        defer scene.deinit();
        const server = &scene.server;
        const finishing = if (first) scene.to_a.b else scene.to_b.b;

        try scene.hold(scene.to_home.b);
        try scene.settleWithHomed();
        try scene.pumpUnderPressure();
        try server.beginSessionClose(finishing, .{ .finish = .unbounded }, 0);
        try scene.pumpUnderPressure();
        try std.testing.expectEqual(.finishing, finishing.lifecyclePhase());
        try std.testing.expect(finishing.owesOutput());
        try scene.heard_a.expect(0, 0);
        try scene.heard_b.expect(0, 0);

        scene.release();
        try scene.pump();
        try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
        try std.testing.expect(finishing.lifecyclePhase() != .finishing);
        try scene.heard_a.expect(1, 0);
        try scene.heard_b.expect(1, 0);
    }
}

test "a session told to finish right after its promise settled tells its partner first" {
    for ([_]bool{ false, true }) |first| {
        var scene: Scene = undefined;
        try scene.init();
        defer scene.deinit();
        const finishing = if (first) scene.to_a.b else scene.to_b.b;

        try scene.server.resolverFulfill(scene.resolver, .{ .string = "settled" });
        try scene.server.beginSessionClose(finishing, .{ .finish = .unbounded }, 0);
        try scene.pump();
        try std.testing.expect(finishing.lifecyclePhase() != .finishing);
        try scene.heard_a.expect(1, 0);
        try scene.heard_b.expect(1, 0);
    }
}

test "a promise settled to its home's promise is relayed once the home drains" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;

    try scene.hold(scene.to_home.b);
    try server.resolverFulfillValue(scene.resolver, .{ .capability = scene.homed.? }, scene.arena.allocator());
    try scene.pumpUnderPressure();
    scene.release();
    try scene.pump();
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
    try scene.heard_a.expect(0, 0);

    try scene.home.resolverFulfill(scene.home_resolver, .{ .string = "from home" });
    try scene.pump();
    try scene.heard_a.expect(1, 0);
    try scene.heard_b.expect(1, 0);
}

test "a settlement whose own frames fill an empty session breaks for its partners and blocks no other" {
    var broken: usize = 0;
    for ([_]usize{ 128, 256, 512, 1024, 4096 }) |budget| {
        var scene: Scene = undefined;
        try scene.init();
        defer scene.deinit();
        const server = &scene.server;
        const arena = scene.arena.allocator();
        // Telling either partner sends the home one listen for each promise.
        var named: [8]driver.Value = undefined;
        for (&named) |*value| {
            var resolver: u64 = 0;
            const given = try Scene.owedPromise(&scene.home, scene.to_home.a, &resolver, arena);
            defer scene.home.releaseCapabilityTerminal(given);
            try scene.pass(&scene.home, scene.to_home.a, "inbox", given);
            value.* = .{ .capability = scene.homed.? };
        }
        try std.testing.expect(!scene.to_home.b.served.hasOutbound());
        scene.to_home.b.served.port.peer.outbound_budget = budget;

        try server.resolverFulfillValue(scene.resolver, .{ .list = &named }, arena);
        try scene.pumpUnderPressure();
        try std.testing.expect(!server.node.hasAction());
        try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
        try std.testing.expectEqual(@as(usize, 1), scene.heard_a.fulfilled + scene.heard_a.broken);
        try std.testing.expectEqual(scene.heard_a, scene.heard_b);
        broken += scene.heard_a.broken;
    }
    try std.testing.expect(broken != 0 and broken != 5);
}

test "a transport close reports a relayed settlement the Host has not run yet" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;
    try server.resolverFulfillValue(scene.resolver, .{ .capability = scene.homed.? }, scene.arena.allocator());
    try scene.pump();

    // The home settles its promise in a slice with no room for the relay.
    const quantum = server.opts.host_work_quantum;
    server.opts.host_work_quantum = 0;
    try scene.home.resolverFulfill(scene.home_resolver, .{ .string = "from home" });
    _ = try harness.shuttleAll(&.{scene.to_home});
    const partner = scene.to_b.b;
    try std.testing.expect(!partner.served.hasOutbound() and !partner.control.flush_pending);
    try std.testing.expectEqual(driver.core.SessionEnd.session, try server.transportClosed(partner, "transport gone", .ended, 0));
    server.opts.host_work_quantum = quantum;
    try scene.pump();
    try scene.heard_a.expect(1, 0);
}

test "a settlement waiting on the value's home breaks when the home's session ends" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;

    try scene.hold(scene.to_home.b);
    try scene.settleWithHomed();
    try scene.pumpUnderPressure();
    try server.beginSessionClose(scene.to_a.b, .{ .finish = .unbounded }, 0);
    try scene.pumpUnderPressure();
    try server.beginSessionClose(scene.to_home.b, .cancel, 0);
    try scene.pumpUnderPressure();
    scene.release();
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
    try std.testing.expect(scene.to_a.b.lifecyclePhase() != .finishing);
    try scene.heard_a.expect(0, 1);
    try scene.heard_b.expect(0, 1);
}

test "a settlement two sessions refuse in turn is delivered once" {
    for ([_]bool{ false, true }) |home_first| {
        var scene: Scene = undefined;
        try scene.init();
        defer scene.deinit();

        try scene.hold(if (home_first) scene.to_home.b else scene.to_a.b);
        const later = try pressure_support.hold((if (home_first) scene.to_a.b else scene.to_home.b).served.port.peer);
        {
            defer later.release();
            try scene.settleWithHomed();
            try scene.pumpUnderPressure();
            scene.release();
            try scene.pumpUnderPressure();
            try scene.heard_a.expect(0, 0);
            try scene.heard_b.expect(@intFromBool(home_first), 0);
        }
        try scene.pump();
        try std.testing.expectEqual(@as(usize, 0), scene.server.parked_node_actions.count());
        try scene.heard_a.expect(1, 0);
        try scene.heard_b.expect(1, 0);
    }
}

test "a send to a promise still telling a full partner goes out" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;
    const arena = scene.arena.allocator();

    var hits: usize = 0;
    try scene.hold(scene.to_a.b);
    const object = server.adoptReservedLocalCapability(try server.reserveFreshCapability(null), try server.vat.spawn(harness.FairCounter, .{ .hits = &hits }));
    defer server.releaseCapabilityTerminal(object);
    try server.resolverFulfillValue(scene.resolver, .{ .capability = object }, arena);
    try scene.pumpUnderPressure();
    try scene.heard_a.expect(0, 0);

    _ = try server.sendValues(scene.to_b.b, scene.promise, "hit", &.{}, arena);
    try scene.pumpUnderPressure();
    try std.testing.expectEqual(@as(usize, 1), hits);
    try scene.heard_a.expect(0, 0);
}

test "a partner with room hears its settlement while another is full" {
    for ([_]enum { data, object, broken }{ .data, .object, .broken }) |outcome| {
        for ([_]bool{ false, true }) |first_full| {
            var scene: Scene = undefined;
            try scene.init();
            defer scene.deinit();
            const server = &scene.server;
            const full, const heard_full, const heard_roomy = if (first_full)
                .{ scene.to_a.b, &scene.heard_a, &scene.heard_b }
            else
                .{ scene.to_b.b, &scene.heard_b, &scene.heard_a };

            try scene.hold(full);
            switch (outcome) {
                .data => try server.resolverFulfill(scene.resolver, .{ .string = "settled" }),
                .object => {
                    const object = server.adoptReservedLocalCapability(try server.reserveFreshCapability(null), try server.vat.spawn(harness.Widget, .{}));
                    defer server.releaseCapabilityTerminal(object);
                    try server.resolverFulfillValue(scene.resolver, .{ .capability = object }, scene.arena.allocator());
                },
                .broken => try server.resolverBreak(scene.resolver, engine.Broken.unnamed("no answer")),
            }
            const fulfilled: usize = @intFromBool(outcome != .broken);
            try scene.pumpUnderPressure();
            try heard_roomy.expect(fulfilled, 1 - fulfilled);
            try heard_full.expect(0, 0);

            scene.release();
            try scene.pump();
            try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
            try heard_roomy.expect(fulfilled, 1 - fulfilled);
            try heard_full.expect(fulfilled, 1 - fulfilled);
        }
    }
}

test "a send waiting on a full home leaves the Host's other settlements running" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const server = &scene.server;
    const arena = scene.arena.allocator();

    // A send queued on a promise that settles to the home's own promise goes
    // out on the full home session.
    var resolver: u64 = 0;
    const waiting = try Scene.owedPromise(server, scene.to_a.b, &resolver, arena);
    defer server.releaseCapabilityTerminal(waiting);
    try scene.pump();
    const sent = try server.sendValues(scene.to_b.b, waiting, "poke", &.{}, arena);
    var answer: Heard = .{};
    try server.vowOn(sent, .{ .ctx = &answer, .func = Heard.record });
    try scene.hold(scene.to_home.b);
    try server.resolverFulfillValue(resolver, .{ .capability = scene.homed.? }, arena);
    try server.resolverFulfill(scene.resolver, .{ .string = "settled" });
    try scene.pumpUnderPressure();
    try scene.heard_a.expect(1, 0);
    try scene.heard_b.expect(1, 0);
    try answer.expect(0, 0);

    scene.release();
    try scene.pump();
    try scene.home.resolverBreak(scene.home_resolver, engine.Broken.unnamed("no answer"));
    try scene.pump();
    try answer.expect(0, 1);
    try std.testing.expectEqual(@as(usize, 0), server.parked_node_actions.count());
}
