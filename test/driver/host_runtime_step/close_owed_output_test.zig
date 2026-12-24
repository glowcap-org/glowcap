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
const CapturedString = capture.CapturedString;
const Rig = pressure_rig.Rig;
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
        const reservation = try core.reserveFreshCapability(null);
        const later = core.adoptReservedLocalCapability(reservation, try core.vat.spawn(driver.core.Hosting(Later), .{ .inner = .{ .resolver = &self.resolver } }));
        defer core.releaseCapabilityTerminal(later);
        const vow = try core.sendValues(rig.session, later, "ask", &.{}, arena.allocator());
        self.promise = try core.vowCapability(vow);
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
