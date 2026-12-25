//! What `Host.transportClosed` reports when an adapter says the transport is
//! gone. A session that still owes received input to the application did not
//! close cleanly, so the call names `ReceivedInputDiscarded`. One that still
//! holds output for its partner names `QueuedOutputDiscarded`, a finishing one
//! included. Every other close is clean. The session is retired either way.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const FailingOnce = @import("../../support/failing_once.zig").FailingOnce;

const driver = glowcap.driver;
const stream_framing = glowcap.foundation.stream_framing;
const Host = driver.core.Host;
const SessionEnd = driver.core.SessionEnd;

const frame_cap = harness.frame_cap;

/// Defers its answer and records the resolver.
const Later = struct {
    resolver: *u64,

    pub fn handle(self: *Later, turn: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        self.resolver.* = try turn.deferAnswer();
        return .{ .void = {} };
    }
};

/// An open pair whose server publishes `widget`. Nothing is held yet.
const Rig = struct {
    client: Host,
    server: Host,
    dials: std.ArrayList(harness.ParkedDial),
    pair: harness.Pair,

    fn open(rig: *Rig) !void {
        return rig.openWith(std.testing.allocator);
    }

    /// An open pair whose server draws from `server_allocator`.
    fn openWith(rig: *Rig, server_allocator: std.mem.Allocator) !void {
        const allocator = std.testing.allocator;
        rig.dials = .empty;
        rig.client = test_host.init(allocator, @as([32]u8, @splat(0x61)), Host.Options.init(.unchecked, frame_cap));
        errdefer rig.client.deinit();
        rig.server = test_host.init(server_allocator, @as([32]u8, @splat(0x62)), Host.Options.init(.unchecked, frame_cap));
        errdefer rig.server.deinit();
        errdefer rig.dials.deinit(allocator);
        rig.pair = try harness.openPair(allocator, &rig.client, &rig.server, "127.0.0.1:7181", &rig.dials);
        _ = try rig.pair.b.served.publish(&rig.server.vat, "widget", harness.Widget, .{});
    }

    fn deinit(rig: *Rig) void {
        rig.dials.deinit(std.testing.allocator);
        rig.server.deinit();
        rig.client.deinit();
    }

    /// Leave one whole fetch in the server session's undispatched bytes.
    fn holdBytes(rig: *Rig) !void {
        _ = try rig.client.fetch(rig.pair.a, "widget");
        var frame = (try rig.pair.a.takeOutbound()) orelse return error.MissingFetch;
        defer frame.deinit();
        var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        const tail = &rig.pair.b.feed_tail;
        try tail.absorbBytes(std.testing.allocator, stream_framing.renderPrefix(&prefix, frame.bytes().len));
        try tail.absorbBytes(std.testing.allocator, frame.bytes());
        try std.testing.expect(rig.pair.b.inboundResumable());
    }

    /// Leave the server session one accepted fetch behind its waterline.
    fn holdEvent(rig: *Rig) !void {
        const peer = rig.pair.b.served.port.peer;
        _ = try rig.client.fetch(rig.pair.a, "widget");
        while (try rig.pair.a.takeOutbound()) |frame| try peer.feedOwned(frame);
        try peer.stepToIdle();
        peer.outbound_budget = 0;
        try std.testing.expect(rig.pair.b.owesInput() and !rig.pair.b.inboundResumable());
    }

    /// Leave a send in the server session's outbound queue.
    fn holdOutput(rig: *Rig) !void {
        _ = try rig.server.fetch(rig.pair.b, "nothing");
        try std.testing.expect(rig.pair.b.owesOutput());
    }

    /// Take what the server session queued, as a writer does.
    fn takeOutput(rig: *Rig) !void {
        while (try rig.pair.b.takeOutbound()) |frame_value| {
            var frame = frame_value;
            frame.deinit();
        }
    }

    fn expectDiscarded(rig: *Rig, verdict: anyerror, consequence: ?[]const u8) !void {
        const session = rig.pair.b;
        const answered = rig.server.vat.local_ingress.pending_turns;
        try std.testing.expectEqual(SessionEnd.session, try rig.server.transportClosed(session, "transport gone", .ended, 0));
        const cause = session.lastAbort() orelse return error.NoCauseRecorded;
        try std.testing.expectEqualStrings(@errorName(verdict), cause.error_name);
        try std.testing.expectEqualDeep(consequence, cause.secondary_error_name.name());
        // Retired, with nothing owed and nothing dispatched on the way out.
        try std.testing.expect(session.isTerminating());
        try std.testing.expect(!session.owesInput());
        try std.testing.expectEqual(answered, rig.server.vat.local_ingress.pending_turns);
        // A repeated report gives the same verdict.
        try std.testing.expectEqual(SessionEnd.session, try rig.server.transportClosed(session, "transport gone again", .ended, 0));
        const repeated = session.lastAbort() orelse return error.NoCauseRecorded;
        try std.testing.expectEqual(cause.secondary_error_count, repeated.secondary_error_count);
    }

    fn expectClean(rig: *Rig) !void {
        try std.testing.expectEqual(SessionEnd.clean, try rig.server.transportClosed(rig.pair.b, "transport gone", .ended, 0));
        try std.testing.expect(rig.pair.b.isTerminating());
        try std.testing.expect(rig.pair.b.lastAbort() == null);
    }
};

test "a transport close reports the whole frames it discards and retires the session" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdBytes();
    try rig.expectDiscarded(error.ReceivedInputDiscarded, null);
}

test "a transport close reports the accepted events held behind the waterline and retires the session" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdEvent();
    try rig.takeOutput();
    try rig.expectDiscarded(error.ReceivedInputDiscarded, null);
}

test "a transport close reports the queued output it discards and retires the session" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdOutput();
    try rig.expectDiscarded(error.QueuedOutputDiscarded, null);
}

/// Whether the `k`th allocation of one tell behind `prior` others was refused.
/// Count the tells that succeeded with their message still waiting to be
/// encoded once the writer took every frame.
fn unencodedTellTrial(prior: usize, k: usize, waiting: *usize) !bool {
    var failing: FailingOnce = .init(std.testing.allocator, std.math.maxInt(usize));
    {
        var rig: Rig = undefined;
        try rig.openWith(failing.allocator());
        defer rig.deinit();
        _ = try rig.pair.a.served.publish(&rig.client.vat, "told", harness.Widget, .{});
        var told: harness.CapturedRef = .{};
        try rig.server.vowOn(try rig.server.fetch(rig.pair.b, "told"), .{ .ctx = &told, .func = harness.CapturedRef.record });
        try harness.pumpToQuiescence(std.testing.allocator, &.{ &rig.client, &rig.server }, &.{rig.pair}, &rig.dials);

        for (0..prior) |_| try rig.server.tell(rig.pair.b, try told.require(), .{ .verb = "note", .args = &.{} });
        failing.fail_index = failing.alloc_index + k;
        var accepted = true;
        rig.server.tell(rig.pair.b, try told.require(), .{ .verb = "note", .args = &.{} }) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            accepted = false;
        };
        failing.fail_index = std.math.maxInt(usize);
        try rig.takeOutput();
        if (accepted and failing.induced) {
            waiting.* += 1;
            try rig.expectDiscarded(error.QueuedOutputDiscarded, null);
        }
    }
    try std.testing.expect(failing.balanced());
    return failing.induced;
}

test "a transport close reports a tell that memory pressure kept from being encoded" {
    var waiting: usize = 0;
    for (0..16) |prior| {
        var k: usize = 0;
        while (try unencodedTellTrial(prior, k, &waiting)) : (k += 1) {
            if (k == 10_000) return error.SweepNeverEnded;
        }
    }
    try std.testing.expect(waiting != 0);
}

test "a transport close that discards input and output names the input and keeps the output as its consequence" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdOutput();
    try rig.holdBytes();
    try rig.expectDiscarded(error.ReceivedInputDiscarded, "QueuedOutputDiscarded");
}

test "a transport close after the writer took all the output is clean" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdOutput();
    try rig.takeOutput();
    try rig.expectClean();
}

test "a transport close reports the output a finish queued, and none after a cancel" {
    for ([_]bool{ false, true }) |whole_host| {
        for ([_]driver.core.PendingWork{ .{ .finish = .unbounded }, .cancel }) |pending| {
            var rig: Rig = undefined;
            try rig.open();
            defer rig.deinit();
            // The fetch waits for an answer, so the finish has not ended yet.
            try rig.holdOutput();
            if (whole_host) rig.server.beginClose(pending, 0) else try rig.server.beginSessionClose(rig.pair.b, pending, 0);
            if (whole_host) try rig.server.progressClose(0) else try rig.server.progressSessionCloses(0);
            try std.testing.expect(rig.pair.b.served.port.peer.hasOutbound());
            if (pending == .finish) {
                try std.testing.expectEqual(.finishing, if (whole_host) rig.server.lifecyclePhase() else @as(Host.LifecyclePhase, .finishing));
                try rig.expectDiscarded(error.QueuedOutputDiscarded, null);
            } else try rig.expectClean();
        }
    }
}

test "a finish that ended the session reports the frames ahead of its abort until they are taken" {
    for ([_]enum { nothing, all_but_abort, everything }{ .nothing, .all_but_abort, .everything }) |taken| {
        var rig: Rig = undefined;
        try rig.open();
        defer rig.deinit();
        const session = rig.pair.b;
        var widget: harness.CapturedRef = .{};
        _ = try rig.pair.a.served.publish(&rig.client.vat, "widget", harness.Widget, .{});
        try rig.server.vowOn(try rig.server.fetch(session, "widget"), .{ .ctx = &widget, .func = harness.CapturedRef.record });
        try harness.pumpToQuiescence(std.testing.allocator, &.{ &rig.client, &rig.server }, &.{rig.pair}, &rig.dials);
        try rig.server.tell(session, try widget.require(), .{ .verb = "note", .args = &.{} });
        try rig.server.beginSessionClose(session, .{ .finish = .unbounded }, 0);
        try rig.server.progressSessionCloses(0);
        try std.testing.expect(session.isTerminating());
        const frames = session.served.port.peer.outbound.pending().len;
        try std.testing.expect(frames >= 2);
        for (0..switch (taken) {
            .nothing => 0,
            .all_but_abort => frames - 1,
            .everything => frames,
        }) |_| {
            var frame = (try session.takeOutbound()).?;
            frame.deinit();
        }
        if (taken == .nothing)
            try rig.expectDiscarded(error.QueuedOutputDiscarded, null)
        else
            try rig.expectClean();
    }
}

/// Finish a session that queued a tell, refusing the finish's `k`th
/// allocation. Count the finishes whose `op:abort` was the refused one.
fn refusedFinishTrial(k: usize, taken: bool, unsaid: *usize) !bool {
    var failing: FailingOnce = .init(std.testing.allocator, std.math.maxInt(usize));
    {
        var rig: Rig = undefined;
        try rig.openWith(failing.allocator());
        defer rig.deinit();
        const session = rig.pair.b;
        _ = try rig.pair.a.served.publish(&rig.client.vat, "told", harness.Widget, .{});
        var told: harness.CapturedRef = .{};
        try rig.server.vowOn(try rig.server.fetch(session, "told"), .{ .ctx = &told, .func = harness.CapturedRef.record });
        try harness.pumpToQuiescence(std.testing.allocator, &.{ &rig.client, &rig.server }, &.{rig.pair}, &rig.dials);
        try rig.server.tell(session, try told.require(), .{ .verb = "note", .args = &.{} });

        failing.fail_index = failing.alloc_index + k;
        rig.server.beginSessionClose(session, .{ .finish = .unbounded }, 0) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try rig.server.beginSessionClose(session, .{ .finish = .unbounded }, 0);
        };
        for (0..4) |_| try rig.server.progressSessionCloses(0);
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(session.isTerminating());
        if (session.lastAbort()) |refused| {
            try std.testing.expectEqualStrings("OutOfMemory", refused.error_name);
            unsaid.* += 1;
        }
        if (taken) {
            try rig.takeOutput();
            try std.testing.expectEqual(SessionEnd.clean, try rig.server.transportClosed(session, "transport gone", .ended, 0));
        } else {
            // The abort that could not be encoded stays beside the discard.
            const refused = session.lastAbort();
            try std.testing.expectEqual(SessionEnd.session, try rig.server.transportClosed(session, "transport gone", .ended, 0));
            const recorded = session.lastAbort().?;
            try std.testing.expectEqualStrings("QueuedOutputDiscarded", recorded.error_name);
            const expected: ?[]const u8 = if (refused) |info| info.error_name else null;
            try std.testing.expectEqualDeep(expected, @as(?[]const u8, recorded.secondary_error_name.name()));
        }
    }
    try std.testing.expect(failing.balanced());
    return failing.induced;
}

test "a finish owes what it queued when its abort could not be encoded" {
    for ([_]bool{ false, true }) |taken| {
        var unsaid: usize = 0;
        var k: usize = 0;
        while (try refusedFinishTrial(k, taken, &unsaid)) : (k += 1) {
            if (k == 1_000) return error.SweepNeverEnded;
        }
        try std.testing.expect(unsaid != 0);
    }
}

/// Where the frames stand when the transport ends: all queued, all taken and
/// unwritten, or all taken with only the first of them written.
const Lost = enum { queued, unwritten, behind_first };

test "a transport close counts a lost tell and no lost release" {
    for ([_]bool{ false, true }) |finishes| for ([_]bool{ false, true }) |tells| for (std.enums.values(Lost)) |lost| {
        errdefer std.debug.print("finishes={} tells={} lost={t}\n", .{ finishes, tells, lost });
        var rig: Rig = undefined;
        try rig.open();
        defer rig.deinit();
        const session = rig.pair.b;
        var widget: harness.CapturedRef = .{};
        _ = try rig.pair.a.served.publish(&rig.client.vat, "widget", harness.Widget, .{});
        try rig.server.vowOn(try rig.server.fetch(session, "widget"), .{ .ctx = &widget, .func = harness.CapturedRef.record });
        try harness.pumpToQuiescence(std.testing.allocator, &.{ &rig.client, &rig.server }, &.{rig.pair}, &rig.dials);
        const held = try rig.server.liftCapability(session, try widget.require());
        _ = try rig.server.flushHeldReleases();
        try rig.takeOutput();

        if (tells) try rig.server.tell(session, try widget.require(), .{ .verb = "note", .args = &.{} });
        rig.server.releaseCapabilityTerminal(held);
        if (finishes) {
            try rig.server.beginSessionClose(session, .{ .finish = .unbounded }, 0);
            try rig.server.progressSessionCloses(0);
            try std.testing.expect(session.isTerminating());
        }
        // The tell is ahead of its release, and the `op:abort` is last.
        const frames: u32 = @intCast(session.served.port.peer.outbound.pending().len);
        try std.testing.expectEqual(@as(u32, 1) + @intFromBool(tells) + @intFromBool(finishes), frames);
        if (lost != .queued) try rig.takeOutput();
        const unwritten: u32 = switch (lost) {
            .queued => 0,
            .unwritten => frames,
            .behind_first => frames - 1,
        };
        const expected: SessionEnd = if (tells and lost != .behind_first) .session else .clean;
        try std.testing.expectEqual(expected, try rig.server.transportClosed(session, "transport gone", .ended, unwritten));
    };
}

test "a transport close during the handshake is clean while the hello is queued" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x63)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    const session = try harness.publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7182", &.{});
    try std.testing.expect(session.owesOutput() and !session.sessionOpen());
    try std.testing.expectEqual(SessionEnd.clean, try host.transportClosed(session, "transport gone", .ended, 0));
    try std.testing.expect(session.isTerminating());
    try std.testing.expect(session.lastAbort() == null);
}

test "a transport close with nothing owed is clean" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.expectClean();
}

test "a transport close on a session the application is closing is clean while input is held" {
    for ([_]driver.core.PendingWork{ .{ .finish = .unbounded }, .cancel }) |pending| {
        var rig: Rig = undefined;
        try rig.open();
        defer rig.deinit();
        // A sent request with no answer keeps a finishing session from closing first.
        _ = try rig.server.fetch(rig.pair.b, "nothing");
        try rig.takeOutput();
        try rig.holdBytes();
        try rig.server.beginSessionClose(rig.pair.b, pending, 0);
        try std.testing.expectEqual(pending == .finish, rig.pair.b.owesInput());
        try rig.expectClean();
    }
}

test "a transport close on a Host the application is closing is clean while input is held" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    _ = try rig.server.fetch(rig.pair.b, "nothing");
    try rig.takeOutput();
    try rig.holdBytes();
    rig.server.beginClose(.{ .finish = .unbounded }, 0);
    try std.testing.expect(rig.pair.b.owesInput());
    try rig.expectClean();
}

test "the driver's retirement gives no verdict on held input or output" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.deinit();
    try rig.holdBytes();
    try rig.holdOutput();
    try rig.server.retireTransport(rig.pair.b, "connection closed");
    try std.testing.expect(rig.pair.b.isTerminating());
    try std.testing.expect(rig.pair.b.lastAbort() == null);
}

test "a transport close before a deferred answer is produced is clean and leaves nothing pending" {
    const Settle = enum { none, fulfill, fulfill_value, @"break", abandon };
    for (std.enums.values(Settle)) |settle| {
        var rig: Rig = undefined;
        try rig.open();
        defer rig.deinit();
        const server = &rig.server;
        const session = rig.pair.b;
        var resolver: u64 = 0;
        _ = try session.served.publish(&server.vat, "later", driver.core.Hosting(Later), .{ .inner = .{ .resolver = &resolver } });
        const pairs = [_]harness.Pair{rig.pair};
        const hosts = [_]*Host{ &rig.client, server };
        var later: harness.CapturedRef = .{};
        try rig.client.vowOn(try rig.client.fetch(rig.pair.a, "later"), .{ .ctx = &later, .func = harness.CapturedRef.record });
        try harness.pumpToQuiescence(std.testing.allocator, &hosts, &pairs, &rig.dials);
        _ = try rig.client.send(rig.pair.a, try later.require(), .{ .verb = "ask", .args = &.{} });
        try harness.pumpToQuiescence(std.testing.allocator, &hosts, &pairs, &rig.dials);
        try std.testing.expect(resolver != 0);

        try std.testing.expect(!session.owesOutput());
        try rig.expectClean();
        // The deferred call lives until the session is released. A settle
        // before that succeeds and reaches no one.
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        switch (settle) {
            .none => {},
            .fulfill => try server.resolverFulfill(resolver, .{ .string = "late" }),
            .fulfill_value => try server.resolverFulfillValue(resolver, .{ .string = "late" }, arena.allocator()),
            .@"break" => try server.resolverBreak(resolver, glowcap.ocapn.engine.Broken.unnamed("late")),
            .abandon => try server.resolverAbandon(resolver, "late"),
        }
        try std.testing.expect(!session.owesOutput());
        try server.releaseSession(session);
        try std.testing.expectEqual(@as(usize, 0), server.resolver_index.count());
        try std.testing.expectEqual(@as(usize, 0), server.vows.count());
        try std.testing.expectEqual(@as(usize, 0), server.pending_operations);
        try std.testing.expectError(error.AlreadySettled, server.resolverFulfill(resolver, .{ .string = "later still" }));
        try server.resolverAbandon(resolver, "later still");
    }
}
