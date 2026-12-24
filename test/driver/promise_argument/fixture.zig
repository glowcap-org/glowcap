//! The pair `promise_argument_test.zig` and `promise_owner_test.zig` run on:
//! the acceptor serves a reader that lifts its first argument and a greeter
//! that defers every answer, both imported by the dialer.
const std = @import("std");
const glowcap = @import("glowcap");
const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;
const driver = glowcap.driver;
const Host = driver.core.Host;
const test_host = @import("../../support/core_host.zig");
const host_pair = @import("../../support/host_pair.zig");
const capture = @import("../../support/capture.zig");
const pressure = @import("../../support/pressure.zig");

/// Reads its first argument as a capability, sends to it, listens on it, and
/// releases it unless the test asked it to keep the capability. The promise
/// identity each run saw lets a test compare two lifts.
pub const Reader = struct {
    pub var ran: usize = 0;
    pub var send_vow: u64 = 0;
    pub var send_refusal: ?anyerror = null;
    pub var listen_vow: u64 = 0;
    pub var listen_refusal: ?anyerror = null;
    pub var promise_id: ?u64 = null;
    pub var keep: bool = false;
    pub var kept: ?driver.Capability = null;

    pub fn reset() void {
        ran = 0;
        send_vow = 0;
        send_refusal = null;
        listen_vow = 0;
        listen_refusal = null;
        promise_id = null;
        keep = false;
        kept = null;
    }

    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        ran += 1;
        const cap = try args.capability(0);
        promise_id = switch (ht.host.capabilities.resolve(cap).?) {
            .deferred => |id| @backingInt(id),
            .local, .remote => null,
        };
        // A promise already settled to data refuses a send as any non-object
        // target does. One still pending queues it, and the vow breaks later.
        send_vow = ht.send(cap, "greet", &.{}) catch |err| blk: {
            send_refusal = err;
            break :blk 0;
        };
        // Observation preserves the outcome whether it settled already or later.
        listen_vow = if (ht.host.resolveCapability(ht.session.?, cap)) |resolution| switch (resolution) {
            .pending => |vow| vow,
            .resolved => 0,
        } else |err| blk: {
            listen_refusal = err;
            break :blk 0;
        };
        // The queued send and listen outlive the capability: the actor owns
        // its argument and gives it back before the turn ends.
        if (keep) kept = cap else ht.releaseValues(&.{.{ .capability = cap }});
        return .{ .void = {} };
    }
};

/// Defers every answer and parks the resolver for the test to settle.
pub const Greeter = struct {
    pub var ran: usize = 0;
    pub var resolver: u64 = 0;

    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        ran += 1;
        resolver = try ht.deferAnswer();
        return .{ .void = {} };
    }
};

/// The object a reference settlement names.
pub const Target = struct {
    pub var ran: usize = 0;
    pub fn handle(_: *@This(), _: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        ran += 1;
        return .{ .string = "from the target" };
    }
};

/// Fetch `name` and return the import the fetch added to the client session.
/// A fetch settles to a routed reference, so the import position is read from
/// the session table: the one position held after the fetch and not before.
pub fn importOf(host: *Host, hs: *driver.core.HostSession, name: []const u8, pair: host_pair.Pair) !u64 {
    const before = heldImports(hs.served.port.peer);
    const vow = try host.fetch(hs, name);
    var captured: capture.CapturedRef = .{};
    try host.vowOn(vow, .{ .ctx = &captured, .func = capture.CapturedRef.record });
    try host_pair.pumpToQuiescence(&.{pair});
    if (captured.ref == null) return error.FetchUnsettled;
    const after = heldImports(hs.served.port.peer);
    for (after.items[0..after.len]) |position| {
        if (std.mem.findScalar(u64, before.items[0..before.len], position) == null) return position;
    }
    return error.NoNewImport;
}

pub const Held = struct {
    items: [8]u64 = undefined,
    len: usize = 0,
    fn take(self: *@This(), view: session.ImportView) void {
        if (view.refcount == 0 or self.len == self.items.len) return;
        self.items[self.len] = view.position.int();
        self.len += 1;
    }
};

pub fn heldImports(peer: *const glowcap.ocapn.engine.Peer) Held {
    var held: Held = .{};
    session.inspect.forEachImport(&peer.session_state, &held, Held.take);
    return held;
}

/// Two Hosts over one pair, the acceptor serving a reader and a deferring
/// greeter the dialer has imported.
pub const Fixture = struct {
    dialer: Host,
    acceptor: Host,
    pair: host_pair.Pair,
    reader: u64,
    greeter: u64,

    pub fn init(self: *Fixture, acceptor_options: Host.Options) !void {
        Reader.reset();
        Greeter.ran = 0;
        Greeter.resolver = 0;
        Target.ran = 0;
        const gpa = std.testing.allocator;
        self.dialer = test_host.init(gpa, @as([32]u8, @splat(0x22)), .{ .thread_policy = .unchecked, .verify_partner = false });
        self.acceptor = test_host.init(gpa, @as([32]u8, @splat(0x33)), acceptor_options);
        self.pair = try host_pair.openPair(&self.dialer, &self.acceptor, "127.0.0.1:9001");
        _ = try self.pair.b.served.publish(&self.acceptor.vat, "reader", driver.core.Hosting(Reader), .{ .inner = .{} });
        _ = try self.pair.b.served.publish(&self.acceptor.vat, "greeter", driver.core.Hosting(Greeter), .{ .inner = .{} });
        self.reader = try importOf(&self.dialer, self.pair.a, "reader", self.pair);
        self.greeter = try importOf(&self.dialer, self.pair.a, "greeter", self.pair);
    }

    pub fn deinit(self: *Fixture) void {
        self.dialer.deinit();
        self.acceptor.deinit();
    }

    pub fn client(self: *Fixture) *glowcap.ocapn.engine.Peer {
        return self.pair.a.served.port.peer;
    }

    /// Ask the greeter a question the client holds open at `answer`.
    pub fn ask(self: *Fixture, answer: u64) !void {
        try self.client().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.greeter) },
            .args = &.{.{ .symbol = "greet" }},
            .answer = .from(answer),
        } });
        try self.pump();
    }

    /// Pass the open question at `answer` to the reader as an argument.
    pub fn passPromise(self: *Fixture, answer: u64) !void {
        try self.passPromises(&.{answer});
    }

    /// Pass several open questions to the reader in one call.
    pub fn passPromises(self: *Fixture, answers: []const u64) !void {
        var args: [4]model.Argument = undefined;
        args[0] = .{ .symbol = "read" };
        for (answers, args[1..][0..answers.len]) |answer, *arg| arg.* = .{ .reference = .{ .promise = .{ .answer_position = .from(answer) } } };
        try self.client().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.reader) },
            .args = args[0 .. answers.len + 1],
        } });
        try self.pump();
    }

    pub fn liftedAnswers(self: *Fixture) u32 {
        return self.pair.b.served.port.peer.session_state.inbound_answers.host_promises;
    }

    pub fn liftedAnswerBytes(self: *Fixture) u32 {
        return self.pair.b.served.port.peer.session_state.inbound_answers.host_data_bytes;
    }

    pub fn pump(self: *Fixture) !void {
        try self.client().stepToIdle();
        try host_pair.pumpToQuiescence(&.{self.pair});
    }

    /// Hold the next settlement bound for the partner: the session's queue
    /// takes a frame larger than any settlement here, answering the open
    /// question at `answer`, and its line sits one byte above the queue. The
    /// next producer is admitted and the one after it parks.
    pub fn holdNextSettlement(self: *Fixture, answer: u64) !void {
        try self.ask(answer);
        const filler: [512]u8 = @splat('x');
        try self.acceptor.resolverFulfill(Greeter.resolver, .{ .string = &filler });
        const served = &self.pair.b.served;
        served.port.peer.outbound_budget = served.queuedOutboundBytes() + 1;
    }

    /// Let producers through again. A settlement already parked stays parked
    /// until the partner's bytes are taken.
    pub fn openLine(self: *Fixture) void {
        self.pair.b.served.port.peer.outbound_budget = std.math.maxInt(usize);
    }

    /// Open the line and run what parked on it to the end: the take returns
    /// a parked settlement to the queue, and the acceptor's next action runs it.
    pub fn releaseLine(self: *Fixture) !void {
        self.openLine();
        try self.pump();
        while (try self.acceptor.nextAction()) |_| {}
        try self.pump();
    }

    /// Carry the acceptor's frames to the client while a reservation holds
    /// the line closed, so a parked settlement the take returns to the queue
    /// parks again. The line is open afterward, and the session takes the
    /// client's input.
    pub fn deliverToClient(self: *Fixture) !void {
        const held = try pressure.hold(self.pair.b.served.port.peer);
        while (try self.pair.b.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try self.dialer.feed(self.pair.a, frame.view());
        }
        while (try self.acceptor.nextAction()) |_| {}
        held.release();
    }

    /// The client passes the acceptor's projection at `position` back to the
    /// reader. Only the client's frames move.
    pub fn passBack(self: *Fixture, position: u64) !void {
        try self.client().sendBorrowed(.{ .deliver = .{
            .target = .{ .far = model.FarRef.object(self.reader) },
            .args = &.{ .{ .symbol = "read" }, .{ .reference = .{ .far = model.FarRef.promise(position) } } },
        } });
        try self.client().stepToIdle();
        while (try self.pair.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try self.acceptor.feed(self.pair.b, frame.view());
        }
    }

    /// The Host promise a capability names.
    pub fn promiseOf(self: *Fixture, cap: driver.Capability) !u64 {
        return switch (self.acceptor.capabilities.resolve(cap) orelse return error.NoPromise) {
            .deferred => |id| @backingInt(id),
            .local, .remote => error.NoPromise,
        };
    }

    /// The export position of the projection `promise` owes the client.
    pub fn projectionOf(self: *Fixture, promise: u64) !u64 {
        const row = self.acceptor.capability_promises.getPtr(@fromBackingInt(promise)) orelse return error.NoPromise;
        if (row.projections.items.len != 1) return error.NoProjection;
        return row.projections.items[0].export_position.int();
    }

    /// The promise `promise` settled to, when it settled to another promise.
    pub fn settledTo(self: *Fixture, promise: u64) !u64 {
        const row = self.acceptor.capability_promises.getPtr(@fromBackingInt(promise)) orelse return error.NoPromise;
        if (row.state != .fulfilled) return error.NotFulfilled;
        return switch (self.acceptor.capabilities.resolve(row.state.fulfilled) orelse return error.NoPromise) {
            .deferred => |id| @backingInt(id),
            .local, .remote => error.NoPromise,
        };
    }

    pub fn expectServing(self: *Fixture) !void {
        try std.testing.expectEqual(.active, self.pair.b.lifecyclePhase());
        try std.testing.expectEqual(.active, self.pair.a.lifecyclePhase());
        try std.testing.expect(self.pair.b.lastAbort() == null);
    }
};
