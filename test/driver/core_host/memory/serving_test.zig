//! Serving a call under the Host's memory limit. A call the Host began
//! gathering with room is served with its session left open, however large
//! the call and its reply are, and a call that cannot be served yet waits
//! with nothing recorded. The room a limit keeps for that is held to the
//! pools its blocks need.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");
const harness = @import("../harness.zig");
const fixture = @import("fixture.zig");

const actors = glowcap.actors;
const Host = glowcap.driver.core.Host;
const pressure = glowcap.foundation.pressure;
const stream_framing = glowcap.foundation.stream_framing;
const model = glowcap.ocapn.model;
const frame_cap = harness.frame_cap;

/// Answers every call with a reply close to the frame cap.
const Loud = struct {
    const reply: [frame_cap - 512]u8 = @splat('r');

    pub fn handle(self: *Loud, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        _ = self;
        _ = turn;
        if (!msg.is("shout")) return error.NoSuchMethod;
        return .{ .string = &reply };
    }
};

const Rig = struct {
    client: Host,
    server: Host,
    dials: std.ArrayList(harness.ParkedDial) = .empty,
    pair: harness.Pair = undefined,
    target: model.Reference = undefined,
    /// The call's frame as the stream carries it, behind its length.
    stream: std.ArrayList(u8) = .empty,
    answer: harness.CapturedString = .{},

    /// Open a pair and queue one call that carries `call_bytes` of argument.
    fn open(self: *Rig, limit: *pressure.Allocator, seed: u8, comptime call_bytes: usize) !void {
        const allocator = std.testing.allocator;
        const options = harness.nextRouteOptions();
        self.* = .{
            .client = test_host.init(allocator, @as([32]u8, @splat(seed)), options),
            .server = try Host.initLimited(limit, @splat(seed + 1), @splat(seed + 2), options),
        };
        self.pair = try harness.openPair(allocator, &self.client, &self.server, "127.0.0.1:7001", &self.dials);
        _ = try self.pair.b.served.publish(&self.server.vat, "loud", Loud, .{});
        var fetched = harness.CapturedRef{};
        try self.client.vowOn(try self.client.fetch(self.pair.a, "loud"), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
        try harness.pumpToQuiescence(allocator, &.{ &self.client, &self.server }, &.{self.pair}, &self.dials);

        const large: [call_bytes]u8 = @splat('c');
        self.target = try fetched.require();
        const vow = try self.client.send(self.pair.a, self.target, .{ .verb = "shout", .args = &.{.{ .bytes = &large }} });
        try self.client.vowOn(vow, .{ .ctx = &self.answer, .func = harness.CapturedString.record });
        var call = (try self.pair.a.takeOutbound()) orelse return error.MissingFrame;
        defer call.deinit();
        try std.testing.expect(call.bytes().len > call_bytes);
        try self.append(call.bytes());
    }

    fn append(self: *Rig, bytes: []const u8) !void {
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try self.stream.appendSlice(std.testing.allocator, stream_framing.renderPrefix(&prefix_buffer, bytes.len));
        try self.stream.appendSlice(std.testing.allocator, bytes);
    }

    fn queueLargeCall(self: *Rig) !void {
        const large: [frame_cap - 512]u8 = @splat('c');
        _ = try self.client.send(self.pair.a, self.target, .{ .verb = "shout", .args = &.{.{ .bytes = &large }} });
    }

    fn appendNext(self: *Rig) !void {
        var next = (try self.pair.a.takeOutbound()) orelse return error.MissingFrame;
        defer next.deinit();
        try self.append(next.bytes());
    }

    fn settle(self: *Rig) !void {
        var rounds: usize = 0;
        while (self.answer.len == 0 and !self.answer.broken) : (rounds += 1) {
            if (rounds == 16) return error.CallDidNotSettle;
            _ = try harness.shuttleAll(&.{self.pair});
            while (try self.client.nextAction()) |_| {}
            while (try self.server.nextAction()) |_| {}
        }
    }

    fn close(self: *Rig) void {
        self.stream.deinit(std.testing.allocator);
        harness.deinitParked(std.testing.allocator, &self.dials);
        self.client.deinit();
        self.server.deinit();
    }
};

test "memory pressure gives back only a drained stream buffer before starting a wait" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    {
        var rig: Rig = undefined;
        try rig.open(&limit, 0xad, 256);
        defer rig.close();
        const session = rig.pair.b;
        const cut = rig.stream.items.len - 1;
        try rig.server.feedBytes(session, rig.stream.items[0..cut]);
        try rig.server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        session.bufferRefused(.read_buffer);
        try std.testing.expect(rig.server.progressMemory(0) > 0);
        try std.testing.expectEqualSlices(u8, rig.stream.items[0..cut], session.feed_tail.bytes());

        // Complete the frame while there is room, leaving a warm buffer.
        session.bufferMade(.read_buffer);
        try rig.server.setMemoryLimits(fixture.roomy);
        try rig.server.feedBytes(session, rig.stream.items[cut..]);
        try rig.settle();
        try std.testing.expect(!rig.answer.broken and rig.answer.len != 0);
        // This session no longer waits, but the next clock reading
        // still owes its newly idle tail a visit.
        const slot = glowcap.foundation.handle_table.index(session.peer_handle);
        try std.testing.expect(session.room.wait.isIdle());
        try std.testing.expect(rig.server.memory_state.observed().isSet(slot));
        try std.testing.expectEqual(0, rig.server.memoryStanding().sessions_held);
        const idle = session.feed_tail.buf.len;
        try std.testing.expect(idle > 0 and !session.feed_tail.isActive());

        // No other memory returns after a previous close. Reclaiming
        // this buffer must itself start the quiet interval.
        rig.server.memory_state.recovery = .unrelieved;
        const before = limit.allocated();
        try rig.server.setMemoryLimits(fixture.refusingFrom(before));
        session.bufferRefused(.read_buffer);
        const now = glowcap.driver.core.transport_close_ms;
        try std.testing.expectEqual(-1, rig.server.progressMemory(now));
        try std.testing.expect(rig.server.memory_state.recovery == .clear_since);
        try std.testing.expectEqual(now, rig.server.memory_state.recovery.clear_since);
        try std.testing.expectEqual(before - idle, limit.allocated());
        try std.testing.expect(!limit.refusesNew() and session.room.wait.isIdle());
        try std.testing.expect(!rig.server.memory_state.observed().isSet(slot));
        try std.testing.expect(session.sessionOpen());
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a borrowed suffix that crowds out a reply starts one memory wait even below soft" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var rig: Rig = undefined;
        try rig.open(&limit, 0xb1, frame_cap - 512);
        defer rig.close();
        const session = rig.pair.b;
        const answers = &session.served.port.peer.session_state.inbound_answers;
        const before = answers.len();
        // The next frame has arrived except for its last byte.
        try rig.queueLargeCall();
        try rig.appendNext();
        _ = rig.stream.pop();
        const held = limit.allocated();
        try rig.server.setMemoryLimits(fixture.refusingFrom(held + 1));
        for (0..2) |attempt| {
            try std.testing.expectError(error.OutOfMemory, rig.server.feedBytes(session, rig.stream.items));
            try std.testing.expectEqual(held, limit.allocated());
            try std.testing.expectEqual(before, answers.len());
            const elapsed: i64 = @intCast(attempt);
            try std.testing.expectEqual(@as(i64, rig.server.opts.memory_patience_ms) - elapsed, rig.server.progressMemory(elapsed));
        }
        try rig.server.setMemoryLimits(fixture.roomy);
        try rig.server.feedBytes(session, rig.stream.items);
        try rig.settle();
        try std.testing.expect(!rig.answer.broken and rig.answer.len != 0);
        try std.testing.expectEqual(-1, rig.server.progressMemory(2));
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a borrowed suffix crossing hard does not strand a release offered below soft" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    {
        var rig: Rig = undefined;
        try rig.open(&limit, 0xb4, 256);
        defer rig.close();
        try rig.server.feedBytes(rig.pair.b, rig.stream.items);
        try rig.settle();
        const answers = &rig.pair.b.served.port.peer.session_state.inbound_answers;
        const rows = answers.len();
        // The first new send flushes the release of the previous answer.
        rig.stream.clearRetainingCapacity();
        try rig.queueLargeCall();
        try rig.appendNext();
        const start = rig.stream.items.len;
        try rig.appendNext();
        while (rig.stream.items.len - start <= fixture.band + 1) {
            try rig.queueLargeCall();
            try rig.appendNext();
        }
        const end = rig.stream.items.len;
        while (rig.stream.items.len - start <= 2 * fixture.band + 1) {
            try rig.queueLargeCall();
            try rig.appendNext();
        }
        // Even the removal band cannot hold this entire read. Nothing
        // was consumed, and the Host must still measure the refusal.
        const limits = fixture.refusingFrom(limit.allocated() + 1);
        try rig.server.setMemoryLimits(limits);
        try std.testing.expectError(error.OutOfMemory, rig.server.feedBytes(rig.pair.b, rig.stream.items));
        try std.testing.expectEqual(rows, answers.len());
        try std.testing.expect(rig.server.progressMemory(0) > 0);

        // Start below soft again and lend only as much as the removal band holds.
        try rig.server.setMemoryLimits(limits);
        try std.testing.expectEqual(-1, rig.server.progressMemory(1));
        try rig.server.feedBytes(rig.pair.b, rig.stream.items[0..end]);
        try std.testing.expectEqual(rows - 1, answers.len());
        try std.testing.expectEqualSlices(u8, rig.stream.items[start..end], rig.pair.b.feed_tail.bytes());
        try rig.server.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a call of the frame cap gathered just under the soft limit is served and answered as largely" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    {
        var rig: Rig = undefined;
        try rig.open(&limit, 0xa1, frame_cap - 512);
        defer rig.close();

        // One byte under the soft limit, with the least room allowed above
        // it. The call arrives in two pieces, so the Host gathers it.
        try rig.server.setMemoryLimits(fixture.refusingFrom(limit.allocated() + 1));
        const cut = rig.stream.items.len - 1;
        try rig.server.feedBytes(rig.pair.b, rig.stream.items[0..cut]);
        try std.testing.expect(limit.refusesNew());
        try rig.server.feedBytes(rig.pair.b, rig.stream.items[cut..]);

        try rig.settle();
        try std.testing.expect(!rig.answer.broken and rig.answer.len != 0);
        try std.testing.expect(rig.pair.b.sessionOpen());
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a small gathered call whose reply could not fit under the hard limit waits with nothing recorded" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    {
        var rig: Rig = undefined;
        try rig.open(&limit, 0xa5, 256);
        defer rig.close();
        const answers = &rig.pair.b.served.port.peer.session_state.inbound_answers;
        const rows = answers.len();

        // The Host begins the call with room, and then holds enough that
        // the call's copy fits under the hard limit and a reply as large as
        // a frame would not.
        const cut = rig.stream.items.len - 1;
        try rig.server.feedBytes(rig.pair.b, rig.stream.items[0..cut]);
        const held = limit.allocated();
        const hard = held + rig.stream.items.len + (fixture.band - 2 * frame_cap) + 64;
        try limit.setLimits(.{ .soft = held - 1, .hard = hard, .limit = hard + fixture.band });

        try std.testing.expectError(error.OutOfMemory, rig.server.feedBytes(rig.pair.b, rig.stream.items[cut..]));
        try std.testing.expectEqual(rows, answers.len());
        // The tail keeps room for the piece it gave back and nothing else.
        try std.testing.expect(limit.allocated() <= held + rig.stream.items.len - cut);
        try std.testing.expect(rig.pair.b.sessionOpen());

        // With room the same bytes finish the call.
        try rig.server.setMemoryLimits(fixture.roomy);
        try rig.server.feedBytes(rig.pair.b, rig.stream.items[cut..]);
        try rig.settle();
        try std.testing.expect(!rig.answer.broken and rig.answer.len != 0);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "the room a limit keeps holds two frames and a head in pools of their own, at every frame cap" {
    const pool = pressure.heap_pool_unit;
    const cost = pressure.heap_cost;
    var last: u64 = 0;
    var cap: usize = 64;
    while (cap <= 1 << 22) : (cap += 1 + cap / 7) {
        const room = Host.memoryBandFor(cap);
        const frame = cost(cap, .of(usize));
        try std.testing.expect(room >= last and room >= 2 * frame + pool / 64);
        if (frame > pool) {
            try std.testing.expect(room >= 2 * frame + pool);
        } else {
            try std.testing.expect(room == pool or room == 3 * pool);
            if (room == pool) try std.testing.expect(2 * frame < pressure.heap_pool_room);
        }
        last = room;
        // The blocks themselves, placed in a heap that holds nothing, take
        // no more than the room wherever the head comes among the frames.
        const events = glowcap.ocapn.engine.events;
        const headed = try glowcap.foundation.Frame.headedBlockLen(events.Head, model.view.Argument, events.headViewsFor(cap), cap, .word);
        try std.testing.expect(room >= cost(headed, .of(usize)) + frame);
        const head = events.inbound_head_budget_bytes + events.head_views_cap * model.view.argument_view_budget_bytes;
        for ([_][3]usize{ .{ head, cap, cap }, .{ cap, head, cap }, .{ cap, cap, head } }) |order| {
            const heap: *pressure.Heap = try .create(std.testing.allocator, .one_thread);
            defer heap.destroy();
            const allocator = heap.allocator();
            var blocks: [3][]align(@alignOf(usize)) u8 = undefined;
            for (&blocks, order) |*block, len| block.* = try allocator.alignedAlloc(u8, .of(usize), len);
            defer for (blocks) |block| allocator.free(block);
            try std.testing.expect(pressure.Heap.holding(allocator).? <= room);
        }
    }
    try std.testing.expectEqual(pool, Host.memoryBandFor(4096));
    try std.testing.expectEqual(3 * pool, Host.memoryBandFor(40_000));
}

test "a memory limit keeps room for the largest frame an open session may send" {
    var limit = try pressure.Allocator.init(std.testing.allocator, try Host.memoryLimitsUnder(1 << 30, fixture.wide_cap));
    {
        var host = try Host.initLimited(&limit, @splat(0x97), @splat(0x68), Host.Options.init(.unchecked, fixture.wide_cap));
        defer host.deinit();
        const first = try harness.publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7351", &.{});
        // The session keeps the cap it was made with.
        try host.setSessionLimits(frame_cap, null, null, null, null);
        const m = limit.allocated() + 1;
        const wide = Host.memoryBandFor(fixture.wide_cap);
        try std.testing.expect(fixture.band < wide);
        try std.testing.expectError(error.InvalidMemoryLimit, host.setMemoryLimits(fixture.refusingFrom(m)));
        const kept: pressure.Allocator.Limits = .{ .soft = m, .hard = m + wide, .limit = m + 2 * wide };
        try host.setMemoryLimits(kept);
        // Limits made from one number keep that same room.
        try host.setMemoryLimit(m + 2 * wide);
        try std.testing.expectEqual(kept, limit.limitsNow().?);
        try std.testing.expectError(error.InvalidMemoryLimit, host.setMemoryLimit(2 * wide));
        try std.testing.expectEqual(kept, limit.limitsNow().?);
        // Removing the limit keeps the old cap in force. A later, smaller
        // session must neither hide it nor retain it after release.
        try host.setMemoryLimit(null);
        try std.testing.expectEqual(null, limit.limitsNow());
        const second = try harness.publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7352", &.{});
        try std.testing.expectEqual(@max(limit.inUse(), 2 * wide + 1), host.leastMemoryLimit().?);
        try host.releaseSession(first);
        try std.testing.expectEqual(@max(limit.inUse(), 2 * fixture.band + 1), host.leastMemoryLimit().?);
        try host.setMemoryLimit(host.leastMemoryLimit().?);
        try std.testing.expectError(error.InvalidMemoryLimit, host.setSessionLimits(fixture.wide_cap, null, null, null, null));
        try std.testing.expectEqual(frame_cap, host.opts.limits.max_frame_bytes);
        try host.releaseSession(second);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a held frame is read once the Host has room, though an allocation nobody repeats was refused" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    {
        var host = try Host.initLimited(&limit, @splat(0xa7), @splat(0x58), Host.Options.init(.unchecked, frame_cap));
        defer host.deinit();
        var peer = test_host.init(std.testing.allocator, @as([32]u8, @splat(0xa8)), Host.Options.init(.unchecked, frame_cap));
        defer peer.deinit();
        const accepted = try harness.publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7361", &.{});
        try peer.ensureAdvertisedLocator("tcp");
        const dialed = try peer.openDialedLocator(harness.tcpLocator("127.0.0.1:7361"));
        defer peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        const prefix = stream_framing.renderPrefix(&prefix_buffer, hello.bytes().len);

        // The application's own block brings the Host to its soft limit,
        // so the frame that would open a session is held.
        const held = limit.allocated();
        const limits = fixture.refusingFrom(held + 4096);
        try host.setMemoryLimits(limits);
        const own = try limit.allocator().alloc(u8, 4096);
        try host.feedBytes(accepted, prefix);
        try std.testing.expectError(error.OutOfMemory, host.feedBytes(accepted, hello.bytes()));
        // One allocation past the hard limit is refused and never asked
        // for again, and the block is freed.
        try std.testing.expectError(error.OutOfMemory, limit.allocator().alloc(u8, limits.limit));
        limit.allocator().free(own);
        try std.testing.expect(limit.refusesNew());
        try host.feedBytes(accepted, hello.bytes());
        try std.testing.expect(accepted.sessionOpen());
        try host.releaseSession(accepted);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "accepting a refused partial packet ends the wait without dispatching the frame" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    var rig: Rig = undefined;
    try rig.open(&limit, 0xb1, 256);
    defer rig.close();
    const host = &rig.server;
    const session = rig.pair.b;
    const cut = rig.stream.items.len - 1;
    const packet = rig.stream.items[0..cut];
    try host.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
    {
        const fill = try limit.allocator().alloc(u8, fixture.band);
        defer limit.allocator().free(fill);
        try std.testing.expectError(error.OutOfMemory, host.feedTransportPacket(session, packet));
        try std.testing.expect(host.progressMemory(0) > 0);
        try host.feedBytes(session, "");
        try std.testing.expect(session.room.wait.isDue());
    }
    try host.feedTransportPacket(session, packet);
    try std.testing.expect(limit.refusesNew());
    try std.testing.expectEqualSlices(u8, packet, session.feed_tail.bytes());
    try std.testing.expectEqual(-1, host.progressMemory(glowcap.driver.core.transport_close_ms));
    try std.testing.expectEqual(0, host.memoryStanding().sessions_held);
    try host.setMemoryLimits(fixture.roomy);
    try host.feedBytes(session, rig.stream.items[cut..]);
    try rig.settle();
    try std.testing.expect(!rig.answer.broken and rig.answer.len != 0);
}

test "the clock reopens admission on its last tick when a refused allocation is no longer needed" {
    var limit = try pressure.Allocator.init(std.testing.allocator, fixture.roomy);
    var rig: Rig = undefined;
    try rig.open(&limit, 0xb2, 256);
    defer rig.close();
    const host = &rig.server;
    const session = rig.pair.b;
    try host.setMemoryLimits(fixture.refusingFrom(limit.allocated() + 1));
    for ([_]bool{ false, true }) |measured| {
        try std.testing.expectError(error.OutOfMemory, limit.allocator().alloc(u8, fixture.band + 2));
        session.bufferRefused(.read_buffer);
        if (measured) try std.testing.expect(host.progressMemory(0) > 0);
        session.bufferMade(.read_buffer);
        try std.testing.expectEqual(-1, host.progressMemory(glowcap.driver.core.transport_close_ms));
        try std.testing.expect(!host.memoryStanding().refusing);
    }
}
