//! Serving a call under the Host's memory limit. A call the Host began
//! gathering with room is served with its session left open, however large
//! the call and its reply are, and a call that cannot be served yet waits
//! with nothing recorded.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const fixture = @import("memory_limit_fixture.zig");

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
        const vow = try self.client.send(self.pair.a, try fetched.require(), .{ .verb = "shout", .args = &.{.{ .bytes = &large }} });
        try self.client.vowOn(vow, .{ .ctx = &self.answer, .func = harness.CapturedString.record });
        var call = (try self.pair.a.takeOutbound()) orelse return error.MissingFrame;
        defer call.deinit();
        try std.testing.expect(call.bytes().len > call_bytes);
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try self.stream.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, call.bytes().len));
        try self.stream.appendSlice(allocator, call.bytes());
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
