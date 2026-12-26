//! What a session still owes its partner when the partner's stream ends
//! cleanly. A promise the application settled behind a closed window, and the
//! work a call left for the Host's next slice, are finished and offered to the
//! wire before the clean end closes it. What cannot leave is named by the
//! close as discarded output.

const std = @import("std");
const glowcap = @import("glowcap");

const pressure_rig = @import("pressure_rig.zig");
const capture = @import("../../support/capture.zig");
const CapturedRef = capture.CapturedRef;
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;
const CapturedString = capture.CapturedString;
const Rig = pressure_rig.Rig;
const Sibling = @import("sibling.zig").Sibling;
const max_rounds = pressure_rig.max_rounds;
const driver = glowcap.driver;

/// Defers its answer and records the resolver.
const Later = struct {
    resolver: *u64,

    pub fn handle(self: *Later, turn: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        self.resolver.* = try turn.deferAnswer();
        return .{ .void = {} };
    }
};

/// The partner's own object, which listens on the promise it is handed.
const Listener = struct {
    heard: *CapturedString,

    pub fn handle(self: *Listener, turn: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        const promise = try args.capability(0);
        defer turn.releaseValues(&.{.{ .capability = promise }});
        switch (try turn.host.resolveCapability(turn.session.?, promise)) {
            .pending => |vow| try turn.host.vowOn(vow, .{ .ctx = self.heard, .func = CapturedString.record }),
            .resolved => return error.PromiseAlreadySettled,
        }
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

/// A promise `core` owns until the call it made to a `Later` of its own
/// settles.
fn owePromise(core: *driver.core.Host, session: *driver.core.HostSession, resolver: *u64, arena: std.mem.Allocator) !driver.Capability {
    const reservation = try core.reserveFreshCapability(null);
    const later = core.adoptReservedLocalCapability(reservation, try core.vat.spawn(driver.core.Hosting(Later), .{ .inner = .{ .resolver = resolver } }));
    defer core.releaseCapabilityTerminal(later);
    return core.vowCapability(try core.sendValues(session, later, "ask", &.{}, arena));
}

/// A promise the runtime handed its partner, which listens on it. The runtime
/// owes the partner the settlement.
const OwedPromise = struct {
    resolver: u64 = 0,
    promise: driver.Capability,
    heard: CapturedString = .{},

    /// `self` stays in place until the rig is gone.
    fn hold(self: *OwedPromise, rig: *Rig) !void {
        self.* = .{ .promise = undefined };
        const core = rig.runtime.core;
        var arena = std.heap.ArenaAllocator.init(rig.allocator);
        defer arena.deinit();
        self.promise = try owePromise(core, rig.session, &self.resolver, arena.allocator());
        errdefer core.releaseCapabilityTerminal(self.promise);

        const partner = rig.partner;
        _ = try partner.session.served.publish(&partner.host.vat, "listener", driver.core.Hosting(Listener), .{ .inner = .{ .heard = &self.heard } });
        var fetched: CapturedRef = .{};
        try core.vowOn(try core.fetch(rig.session, "listener"), .{ .ctx = &fetched, .func = CapturedRef.record });
        try deliver(rig);
        const listener = try core.liftCapability(rig.session, try fetched.require());
        defer core.releaseCapabilityTerminal(listener);
        _ = try core.sendValues(rig.session, listener, "hear", &.{.{ .capability = self.promise }}, arena.allocator());
        try deliver(rig);
        try std.testing.expect(self.resolver != 0 and !self.heard.fired);
    }

    fn deinit(self: *OwedPromise, rig: *Rig) void {
        rig.runtime.core.releaseCapabilityTerminal(self.promise);
    }
};

/// Exchange what each side queued until the partner has heard it.
fn deliver(rig: *Rig) !void {
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(rig.allocator);
    for (0..4) |_| {
        request.clearRetainingCapacity();
        try rig.takeFrames(&request);
        if (request.items.len != 0) rig.resident.offer(&.{request.items});
        for (0..4) |_| _ = try rig.step();
        try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
        rig.resident.written.clearRetainingCapacity();
        rig.resident.write_ends.clearRetainingCapacity();
    }
}

/// Works through `turns` local turns of its own after a call, then tells the
/// partner's object the call named.
const Countdown = struct {
    left: *usize,
    me: *driver.Capability,
    notes: *?driver.Capability,

    pub fn handle(self: *Countdown, turn: *driver.HostTurn, verb: ?[]const u8, args: driver.Args) !driver.Value {
        if (std.mem.eql(u8, verb orelse return error.NoSuchMethod, "start")) {
            self.notes.* = try args.capability(0);
        } else {
            self.left.* -= 1;
        }
        if (self.left.* == 0)
            try turn.tell(self.notes.*.?, "note", &.{})
        else
            try turn.tell(self.me.*, "tick", &.{});
        return .{ .void = {} };
    }
};

/// The partner's own object, which counts the notes it is told.
const Notes = struct {
    count: *usize,

    pub fn handle(self: *Notes, _: *glowcap.actors.Turn, msg: glowcap.actors.Delivery) !glowcap.ocapn.model.Argument {
        if (!msg.is("note")) return error.NoSuchMethod;
        self.count.* += 1;
        return .{ .void = {} };
    }
};

fn endStream(rig: *Rig) void {
    rig.resident.read_result = 0;
    rig.resident.signal_closed = true;
    rig.resident.read_armed = true;
}

fn stepUntilClosed(rig: *Rig) !void {
    for (0..max_rounds) |_| {
        _ = try rig.step();
        if (rig.observed.close_events != 0) return;
    }
    return error.NeverClosed;
}

/// Refuse the partner's window until the session is at its waterline, with
/// nothing read and nothing accepted.
fn pressure(rig: *Rig) !void {
    rig.resident.write_open = false;
    for (0..1000) |_| {
        if (rig.session.outboundPressured()) return;
        _ = try rig.runtime.core.fetch(rig.session, "treasure");
        _ = try rig.step();
    }
    return error.NeverPressured;
}

test "a promise settled behind a closed window settles for the partner before the clean end that reopens it" {
    for ([_]bool{ false, true }) |broken| {
        const rig = try Rig.create(std.testing.allocator, 0);
        defer rig.destroy();
        var owed: OwedPromise = undefined;
        try owed.hold(rig);
        defer owed.deinit(rig);
        try pressure(rig);
        const core = rig.runtime.core;
        if (broken)
            try core.resolverBreak(owed.resolver, glowcap.ocapn.engine.Broken.unnamed("no answer"))
        else
            try core.resolverFulfill(owed.resolver, .{ .string = "settled" });
        for (0..4) |_| _ = try rig.step();
        try std.testing.expectEqual(@as(usize, 1), core.parked_node_actions.count());
        try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);

        rig.resident.write_open = true;
        endStream(rig);
        try stepUntilClosed(rig);
        try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
        try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
        try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
        try std.testing.expect(owed.heard.fired);
        try std.testing.expectEqual(broken, owed.heard.broken);
    }
}

test "a clean end before a deferred answer is produced breaks the call and closes clean" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    const core = rig.runtime.core;
    var resolver: u64 = 0;
    try rig.runtime.publish("later", Later, .{ .resolver = &resolver });
    const target = try rig.fetchPublished("later");
    _ = try rig.partner.host.send(rig.partner.session, target, .{ .verb = "ask", .args = &.{} });
    try deliver(rig);
    try std.testing.expect(resolver != 0);
    try std.testing.expectEqual(@as(usize, 1), core.resolver_index.count());

    endStream(rig);
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try rig.runtime.releaseWire(rig.session);
    try std.testing.expectEqual(@as(usize, 0), core.resolver_index.count());
    try std.testing.expectError(error.AlreadySettled, core.resolverFulfill(resolver, .{ .string = "late" }));
    try core.resolverAbandon(resolver, "late");
}

test "a call whose turns outlast one slice of the Host tells the partner before the clean end behind it" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    const core = rig.runtime.core;
    var left: usize = 8 * core.opts.host_work_quantum;
    var notes: ?driver.Capability = null;
    defer if (notes) |held| core.releaseCapabilityTerminal(held);
    var me: driver.Capability = undefined;
    const countdown: driver.core.Hosting(Countdown) = .{ .inner = .{ .left = &left, .me = &me, .notes = &notes } };
    me = core.adoptReservedLocalCapability(try core.reserveFreshCapability(null), try core.vat.spawn(driver.core.Hosting(Countdown), countdown));
    defer core.releaseCapabilityTerminal(me);
    try rig.runtime.publish("countdown", Countdown, countdown.inner);

    const target = try rig.fetchPublished("countdown");
    var count: usize = 0;
    const host = rig.partner.host;
    const object = try rig.partner.session.served.publish(&host.vat, "notes", Notes, .{ .count = &count });
    _ = try host.send(rig.partner.session, target, .{ .verb = "start", .args = &.{.{ .reference = object.nearRef() }} });
    // The call is accepted behind the waterline, so the Host's pump runs it
    // slice by slice once the window reopens.
    try pressure(rig);
    const peer = rig.session.served.port.peer;
    while (try rig.partner.session.takeOutbound()) |frame| try peer.feedOwned(frame);
    try peer.stepToIdle();
    try core.flushSession(rig.session);
    for (0..4) |_| _ = try rig.step();
    try std.testing.expect(rig.session.outboundPressured() and peer.hasEvent());

    rig.resident.write_open = true;
    endStream(rig);
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try std.testing.expectEqual(@as(usize, 0), left);
    try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "a settlement relayed from another partner in the Host's last slice is delivered before the clean end" {
    const rig = try Rig.create(std.testing.allocator, 0);
    const sibling = try Sibling.attach(rig, true);
    defer {
        rig.destroy();
        sibling.destroy();
    }
    const core = rig.runtime.core;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The rig's partner hands the runtime a promise of its own.
    var kept: ?driver.Capability = null;
    try rig.runtime.publish("inbox", Inbox, .{ .kept = &kept });
    const partner = rig.partner;
    var resolver: u64 = 0;
    const promise = try owePromise(partner.host, partner.session, &resolver, arena.allocator());
    defer partner.host.releaseCapabilityTerminal(promise);
    const inbox = try partner.host.liftCapability(partner.session, try rig.fetchPublished("inbox"));
    defer partner.host.releaseCapabilityTerminal(inbox);
    _ = try partner.host.sendValues(partner.session, inbox, "take", &.{.{ .capability = promise }}, arena.allocator());
    try deliver(rig);
    defer core.releaseCapabilityTerminal(kept.?);

    // The runtime passes it to the sibling, which listens on it.
    var heard: CapturedString = .{};
    _ = try sibling.partner.session.served.publish(&sibling.partner.host.vat, "listener", driver.core.Hosting(Listener), .{ .inner = .{ .heard = &heard } });
    var fetched: CapturedRef = .{};
    try core.vowOn(try core.fetch(sibling.session, "listener"), .{ .ctx = &fetched, .func = CapturedRef.record });
    try sibling.deliver();
    const listener = try core.liftCapability(sibling.session, try fetched.require());
    defer core.releaseCapabilityTerminal(listener);
    _ = try core.sendValues(sibling.session, listener, "hear", &.{.{ .capability = kept.? }}, arena.allocator());
    try sibling.deliver();
    try deliver(rig);
    try sibling.deliver();
    try std.testing.expect(!heard.fired);

    // It settles in a slice that ends before the relay's flush runs.
    const quantum = core.opts.host_work_quantum;
    core.opts.host_work_quantum = 0;
    try partner.host.resolverFulfill(resolver, .{ .string = "relayed" });
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(std.testing.allocator);
    try rig.takeFrames(&request);
    rig.resident.offer(&.{request.items});
    _ = try rig.step();
    try std.testing.expect(!sibling.session.served.hasOutbound() and !sibling.session.control.flush_pending);
    sibling.resident.read_result = 0;
    sibling.resident.signal_closed = true;
    sibling.resident.read_armed = true;
    _ = try sibling.step();
    core.opts.host_work_quantum = quantum;
    for (0..max_rounds) |_| {
        if (rig.observed.close_events != 0) break;
        _ = try sibling.step();
    }
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try sibling.feedPartnerWritten();
    try std.testing.expect(heard.fired and !heard.broken);
}

test "a tell queued on the partner's own answer reaches the object it settled to before the clean end" {
    const rig = try Rig.create(std.testing.allocator, 0);
    defer rig.destroy();
    const core = rig.runtime.core;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const partner = rig.partner;

    // The partner asks a call the runtime answers later, and passes the
    // pending answer itself as an argument.
    var resolver: u64 = 0;
    var kept: ?driver.Capability = null;
    try rig.runtime.publish("later", Later, .{ .resolver = &resolver });
    try rig.runtime.publish("inbox", Inbox, .{ .kept = &kept });
    const later = try rig.fetchPublished("later");
    const inbox = try rig.fetchPublished("inbox");
    const answer: glowcap.ocapn.model.AnswerPosition = .from(64);
    const asker = partner.session.served.port.peer;
    try asker.sendBorrowed(.{ .deliver = .{ .target = later, .args = &.{.{ .symbol = "ask" }}, .answer = answer } });
    try asker.sendBorrowed(.{ .deliver = .{ .target = inbox, .args = &.{
        .{ .symbol = "take" },
        .{ .reference = .{ .promise = .{ .answer_position = answer } } },
    } } });
    try asker.stepToIdle();
    try deliver(rig);
    const promise = kept orelse return error.NothingKept;
    defer core.releaseCapabilityTerminal(promise);

    var count: usize = 0;
    _ = try partner.session.served.publish(&partner.host.vat, "notes", Notes, .{ .count = &count });
    var fetched: CapturedRef = .{};
    try core.vowOn(try core.fetch(rig.session, "notes"), .{ .ctx = &fetched, .func = CapturedRef.record });
    try deliver(rig);
    const notes = try core.liftCapability(rig.session, try fetched.require());
    defer core.releaseCapabilityTerminal(notes);
    try core.tellValues(rig.session, promise, "note", &.{}, arena.allocator());

    // The answer leaves one unit of Host work at a time, until it is written
    // and the promise's own settlement is queued and has not run.
    const quantum = core.opts.host_work_quantum;
    core.opts.host_work_quantum = 0;
    try core.resolverFulfillValue(resolver, .{ .capability = notes }, arena.allocator());
    core.opts.host_work_quantum = 1;
    try core.flushSession(rig.session);
    core.opts.host_work_quantum = 0;
    for (0..4) |_| _ = try rig.step();
    const id = core.capabilities.resolve(promise).?.deferred;
    try std.testing.expect(core.capability_promises.get(id).?.state == .pending);
    try std.testing.expectEqual(@as(usize, 1), core.node.queuedActions().len);
    try std.testing.expect(core.node.queuedActions()[0] == .promise_settled);
    try std.testing.expect(!rig.session.served.hasOutbound());

    endStream(rig);
    _ = try rig.step();
    core.opts.host_work_quantum = quantum;
    try stepUntilClosed(rig);
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "a stream end after a pressure episode does not wait for another session's work" {
    const rig = try Rig.create(std.testing.allocator, 0);
    const sibling = try Sibling.attach(rig, true);
    defer {
        rig.destroy();
        sibling.destroy();
    }
    const core = rig.runtime.core;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var owed: OwedPromise = undefined;
    try owed.hold(rig);
    defer owed.deinit(rig);
    var resolver: u64 = 0;
    const unrelated = try owePromise(core, sibling.session, &resolver, arena.allocator());
    defer core.releaseCapabilityTerminal(unrelated);
    try deliver(rig);

    // One settlement parks on the full session and is told once it drains.
    try pressure(rig);
    try core.resolverFulfill(owed.resolver, .{ .string = "settled" });
    for (0..4) |_| _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), core.parked_node_actions.count());
    rig.resident.write_open = true;
    rig.resident.want_write = true;
    try deliver(rig);
    try std.testing.expect(owed.heard.fired and !core.node.hasAction());

    // A promise the sibling's call made settles, and nothing runs its action.
    core.opts.host_work_quantum = 0;
    try core.resolverFulfill(resolver, .{ .string = "elsewhere" });
    try std.testing.expect(core.node.hasAction() and !rig.session.control.flush_pending);
    endStream(rig);
    for (0..4) |_| _ = try rig.step();
    try std.testing.expect(core.node.hasAction());
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
}

test "a stream end that waits for memory parks until the retry is due" {
    const testing = driver.HostRuntime.testing;
    var failing: FailingOnce = .init(std.testing.allocator, std.math.maxInt(usize));
    failing.lasting = true;
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .runtime_allocator = failing.allocator(), .clock_step_ns = 0 });
    defer rig.destroy();
    const core = rig.runtime.core;
    var owed: OwedPromise = undefined;
    try owed.hold(rig);
    defer owed.deinit(rig);

    // A promise settles, and telling the partner meets a lasting shortage.
    const quantum = core.opts.host_work_quantum;
    core.opts.host_work_quantum = 0;
    try core.resolverFulfill(owed.resolver, .{ .string = "settled" });
    core.opts.host_work_quantum = quantum;
    try std.testing.expect(rig.session.owesSettlement());
    failing.fail_index = failing.alloc_index;
    endStream(rig);
    for (0..4) |_| _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);

    for (0..3) |_| {
        // Between retries no turn acts and the park lasts as long as asked.
        for (0..16) |_| try std.testing.expect(try rig.stepQuiet() == null);
        try std.testing.expect(core.memory_retry_due_ms != null and try rig.quiet());
        try std.testing.expectEqual(@as(i32, 60_000), testing.parkBoundMs(&rig.runtime, 60_000, null));
        try std.testing.expect(rig.runtime.stepWaitMs() > 0 and rig.runtime.stepWaitMs() <= testing.memory_retry_ms);
        rig.clock.advanceMs(testing.memory_retry_ms);
        _ = try rig.stepQuiet();
    }
    try std.testing.expect(!owed.heard.fired);

    failing.fail_index = std.math.maxInt(usize);
    rig.clock.advanceMs(testing.memory_retry_ms);
    for (0..4) |_| _ = try rig.stepQuiet();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(@as(?anyerror, null), rig.observed.close_failure);
    try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
    try std.testing.expect(owed.heard.fired and !owed.heard.broken);
}

/// The wait at the stream's end holds until its deadline, then the wire closes
/// with `CloseTimedOut` and `consequence`.
fn expectClosedAtDeadline(rig: *Rig, elapsed_ms: i64, consequence: ?[]const u8) !void {
    rig.clock.advanceMs(driver.transport_close_ms - elapsed_ms - 1);
    for (0..4) |_| _ = try rig.stepQuiet();
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
    rig.clock.advanceMs(1);
    for (0..4) |_| _ = try rig.stepQuiet();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    const failure = rig.wire().close_failure orelse return error.ClosedClean;
    try std.testing.expectEqual(error.CloseTimedOut, failure.chain.cause);
    try std.testing.expectEqualDeep(consequence, failure.chain.secondaryName());
}

test "a stream end whose memory never returns closes at the transport close deadline" {
    for ([_]bool{ false, true }) |pends| {
        const testing = driver.HostRuntime.testing;
        var failing: FailingOnce = .init(std.testing.allocator, std.math.maxInt(usize));
        failing.lasting = true;
        const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .runtime_allocator = failing.allocator(), .clock_step_ns = 0, .close_pends = pends, .abortable = pends });
        defer rig.destroy();
        const core = rig.runtime.core;
        var owed: OwedPromise = undefined;
        try owed.hold(rig);
        defer owed.deinit(rig);
        const quantum = core.opts.host_work_quantum;
        core.opts.host_work_quantum = 0;
        try core.resolverFulfill(owed.resolver, .{ .string = "settled" });
        core.opts.host_work_quantum = quantum;
        failing.fail_index = failing.alloc_index;
        endStream(rig);
        for (0..4) |_| _ = try rig.step();

        // Every retry that fails renews its own deadline and not this one.
        const turn_ms = testing.memory_retry_ms + 50;
        const turns = @divFloor(driver.transport_close_ms, turn_ms);
        for (0..turns) |_| {
            rig.clock.advanceMs(turn_ms);
            for (0..4) |_| _ = try rig.stepQuiet();
        }
        const waited = turns * turn_ms;
        try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);
        try std.testing.expect(driver.transport_close_ms - waited < testing.memory_retry_ms);
        try std.testing.expectEqual(driver.transport_close_ms - waited, rig.runtime.stepWaitMs());
        try std.testing.expectEqual(@as(i32, 60_000), testing.parkBoundMs(&rig.runtime, 60_000, null));
        try expectClosedAtDeadline(rig, waited, "QueuedOutputDiscarded");
        // The carrier is asked to close, and dropped when that does not end it.
        try std.testing.expectEqual(@as(usize, 1), rig.resident.close_calls);
        try std.testing.expectEqual(@as(usize, @intFromBool(pends)), rig.resident.abort_calls);
    }
}

test "a stream end whose work finishes in one late turn closes clean past the deadline" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .clock_step_ns = 0 });
    defer rig.destroy();
    const core = rig.runtime.core;
    var owed: OwedPromise = undefined;
    try owed.hold(rig);
    defer owed.deinit(rig);
    const quantum = core.opts.host_work_quantum;
    core.opts.host_work_quantum = 0;
    try core.resolverFulfill(owed.resolver, .{ .string = "settled" });
    endStream(rig);
    for (0..4) |_| _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 0), rig.observed.close_events);

    // The turn that runs the work starts past the deadline, and the wire's
    // read is reached before the deadline is looked at.
    core.opts.host_work_quantum = quantum;
    try core.flushSession(rig.session);
    rig.clock.advanceMs(driver.transport_close_ms + 1);
    _ = try driver.HostRuntime.testing.feedReadable(&rig.runtime, rig.wire(), null);
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expect(rig.wire().close_failure == null);
    try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
    try std.testing.expect(owed.heard.fired and !owed.heard.broken);
}

test "a stream end whose call never stops working closes at the transport close deadline" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .clock_step_ns = 0 });
    defer rig.destroy();
    const core = rig.runtime.core;
    var left: usize = std.math.maxInt(usize);
    var notes: ?driver.Capability = null;
    defer if (notes) |held| core.releaseCapabilityTerminal(held);
    var me: driver.Capability = undefined;
    const countdown: driver.core.Hosting(Countdown) = .{ .inner = .{ .left = &left, .me = &me, .notes = &notes } };
    me = core.adoptReservedLocalCapability(try core.reserveFreshCapability(null), try core.vat.spawn(driver.core.Hosting(Countdown), countdown));
    defer core.releaseCapabilityTerminal(me);
    try rig.runtime.publish("countdown", Countdown, countdown.inner);
    // The embedder raised the bound that ends a session for one long call.
    rig.session.served.local_turn_budget = std.math.maxInt(usize);
    const target = try rig.fetchPublished("countdown");
    var count: usize = 0;
    const host = rig.partner.host;
    const object = try rig.partner.session.served.publish(&host.vat, "notes", Notes, .{ .count = &count });
    _ = try host.send(rig.partner.session, target, .{ .verb = "start", .args = &.{.{ .reference = object.nearRef() }} });
    // Held behind the waterline, the call runs in the Host's slices.
    try pressure(rig);
    const peer = rig.session.served.port.peer;
    while (try rig.partner.session.takeOutbound()) |frame| try peer.feedOwned(frame);
    try peer.stepToIdle();
    rig.resident.write_open = true;
    endStream(rig);
    for (0..4) |_| _ = try rig.step();
    const worked = left;
    try expectClosedAtDeadline(rig, 0, null);
    try std.testing.expect(left < worked);
}

test "a settlement another session's full window holds back ends with its partner's stream" {
    const rig = try Rig.build(std.testing.allocator, .{ .fetches = 0, .clock_step_ns = 0 });
    const sibling = try Sibling.attach(rig, true);
    defer {
        rig.destroy();
        sibling.destroy();
    }
    const core = rig.runtime.core;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The sibling's partner hands the runtime a promise of its own.
    var kept: ?driver.Capability = null;
    try rig.runtime.publish("inbox", Inbox, .{ .kept = &kept });
    const partner = &sibling.partner;
    var resolver: u64 = 0;
    const promise = try owePromise(partner.host, partner.session, &resolver, arena.allocator());
    defer partner.host.releaseCapabilityTerminal(promise);
    var fetched: CapturedRef = .{};
    try partner.host.vowOn(try partner.host.fetch(partner.session, "inbox"), .{ .ctx = &fetched, .func = CapturedRef.record });
    try sibling.deliver();
    const inbox = try partner.host.liftCapability(partner.session, try fetched.require());
    defer partner.host.releaseCapabilityTerminal(inbox);
    _ = try partner.host.sendValues(partner.session, inbox, "take", &.{.{ .capability = promise }}, arena.allocator());
    try sibling.deliver();
    defer core.releaseCapabilityTerminal(kept.?);
    var owed: OwedPromise = undefined;
    try owed.hold(rig);
    defer owed.deinit(rig);

    // Telling the rig's partner about it sends the full sibling a listen.
    try sibling.pressure();
    try core.resolverFulfillValue(owed.resolver, .{ .capability = kept.? }, arena.allocator());
    for (0..4) |_| _ = try rig.step();
    try std.testing.expect(core.parked_node_actions.contains(sibling.session.peer_handle));
    try std.testing.expect(rig.session.owesOutput() and !rig.session.owesDrive());

    // No drain can move it, so the end does not wait for a room that this
    // partner cannot open.
    endStream(rig);
    for (0..4) |_| _ = try rig.step();
    try std.testing.expectEqual(@as(usize, 1), rig.observed.close_events);
    try std.testing.expectEqual(error.QueuedOutputDiscarded, rig.wire().close_failure.?.chain.cause);
}
