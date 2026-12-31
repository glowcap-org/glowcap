//! Blocking enlivenment joins an issued dial through to a callable capability.
//! The runtime waits for writes on the selected fetch peer and attributes a
//! malformed frame to that peer alone. The core's peer checks remain shared.

const std = @import("std");
const glowcap = @import("glowcap");
const wait = @import("../../support/wait.zig");
const harness = @import("harness.zig");
const pressure = @import("pressure_rig.zig");
const Sibling = @import("sibling.zig").Sibling;
const EchoServer = @import("../host_runtime_multiplexed/echo.zig").EchoServer("joined exporter");

const driver = glowcap.driver;
const model = glowcap.ocapn.model;
const net = glowcap.net;

test "blocking enliven joins an issued dial through a successful fetch and call" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |timeout_first| {
        var threaded = std.Io.Threaded.init(allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        var server = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, harness.opts);
        defer server.deinit();
        const peer = try server.advertisedLocator();
        var runtime = try driver.HostRuntime.init(allocator, io, .{ .symbols = &.{.tcp} }, .ephemeral, harness.opts);
        defer runtime.deinit();
        try runtime.core.ensureAdvertisedLocator(model.transport.tcp);
        const sturdy: model.SturdyRef = .{ .peer = peer, .swissnum = "echo" };
        const first = try runtime.core.enlivenCapability(allocator, sturdy);
        defer first.deinit();
        try std.testing.expect(first.result() == .pending);
        try std.testing.expectEqual(@as(usize, 1), runtime.core.node.pendingDialCount());
        try std.testing.expectEqual(@as(usize, 0), runtime.wires.count());

        // Issue the carrier dial before the server can send a hello, keeping
        // the original operation pending independently of thread scheduling.
        _ = try runtime.stepAny(0);
        try std.testing.expectEqual(@as(usize, 1), runtime.pending_opens.items.len);
        try std.testing.expect(first.result() == .pending);
        const settle = runtime.opts.settle;
        if (timeout_first) {
            runtime.opts.settle = .{ .ms = 0 };
            try std.testing.expectError(error.WaitTimedOut, runtime.enliven(sturdy));
            try std.testing.expect(first.result() == .pending);
            try std.testing.expectEqual(@as(usize, 1), runtime.core.pending_enliven_count);
            // The timed-out wait leaves the shared dial and its open in place.
            try std.testing.expectEqual(@as(usize, 1), runtime.pending_opens.items.len);
            try std.testing.expectEqual(@as(usize, 1), runtime.core.node.pendingDialCount());
            runtime.opts.settle = settle;
        }
        var done = std.atomic.Value(bool).init(false);
        var serving = try io.concurrent(EchoServer.serve, .{ server, &done });
        var joined = false;
        errdefer if (!joined) {
            done.store(true, .release);
            wait.joinedUnwinding("joined exporter", serving.await(io));
        };

        const capability = try runtime.enliven(sturdy);
        const selected = runtime.core.dialedSessionFor(peer.transport, peer.designator) orelse return error.MissingSelectedSession;
        var view = try driver.Session.adopt(&runtime, selected);
        defer view.deinit();
        defer view.release(capability) catch unreachable;
        try std.testing.expect(first.result() == .ready);
        try std.testing.expect(first.result().ready.capability.eql(capability));
        try std.testing.expectEqual(@as(usize, 1), runtime.wires.count());
        try std.testing.expectEqual(@as(usize, 0), runtime.core.node.pendingDialCount());
        try std.testing.expectEqual(@as(usize, 0), runtime.core.pending_enliven_count);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const reply = try view.call(capability, "ping", &.{}, arena.allocator());
        try std.testing.expect(reply == .fulfilled and reply.fulfilled == .string);
        try std.testing.expectEqualStrings("joined exporter", reply.fulfilled.string);

        done.store(true, .release);
        joined = true;
        try serving.await(io);
    }
}

test "blocking enliven attributes a malformed frame only to its selected peer" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |selected_fault| {
        const rig = try pressure.Rig.build(allocator, .{
            .fetches = 0,
            .blocking = true,
            .authenticate_partner = true,
            .clock_step_ns = std.time.ns_per_ms,
        });
        const sibling = try Sibling.attach(rig, true);
        defer sibling.destroy();
        defer rig.destroy();
        const key = rig.partner.host.node.publicKey().toDesignator();
        const sturdy: model.SturdyRef = .{
            .peer = .hintless(rig.session.transportName(), &key),
            .swissnum = "treasure",
        };
        var malformed: std.ArrayList(u8) = .empty;
        defer malformed.deinit(allocator);
        _ = try net.appendFrameBytes(&malformed, allocator, "<7'op:foo>");
        var packet = [_][]const u8{malformed.items};
        const resident = if (selected_fault) &rig.resident else &sibling.resident;
        resident.offer(&packet);
        _ = try resident.wake.nudge();
        // Only clock readings consume this budget, so scheduling cannot
        // expire it before the already-signaled resident is serviced.
        rig.runtime.opts.settle = .{ .ms = 100 };

        try std.testing.expectError(if (selected_fault) error.ProtocolAbort else error.WaitTimedOut, rig.runtime.enliven(sturdy));
        try std.testing.expectEqual(selected_fault, rig.runtime.wires.get(rig.session.peer_handle).?.closed);
        try std.testing.expectEqual(!selected_fault, rig.runtime.wires.get(sibling.session.peer_handle).?.closed);
        try std.testing.expect(rig.runtime.terminalFailure() == null);
    }
}

test "blocking enliven waits for pending writes on its fetch peer alone" {
    const allocator = std.testing.allocator;
    const rig = try pressure.Rig.build(allocator, .{
        .fetches = 0,
        .blocking = true,
        .authenticate_partner = true,
    });
    const sibling = try Sibling.attach(rig, true);
    defer sibling.destroy();
    defer rig.destroy();
    _ = try rig.partner.host.publish("treasure", driver.core.Hosting(harness.Treasure), .{ .inner = .{} });
    const key = rig.partner.host.node.publicKey().toDesignator();
    const sturdy: model.SturdyRef = .{
        .peer = .hintless(rig.session.transportName(), &key),
        .swissnum = "treasure",
    };
    const warm = try rig.runtime.core.enlivenCapability(allocator, sturdy);
    defer warm.deinit();
    _ = try rig.step();
    try rig.feedPartner(rig.resident.written.items, rig.resident.write_ends.items);
    rig.resident.written.clearRetainingCapacity();
    rig.resident.write_ends.clearRetainingCapacity();
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(allocator);
    try rig.takeFrames(&reply);
    var packet = [_][]const u8{reply.items};
    rig.resident.offer(&packet);
    _ = try rig.step();
    try std.testing.expect(warm.result() == .ready);

    try sibling.pressure();
    try std.testing.expect(rig.runtime.wires.get(sibling.session.peer_handle).?.link.output == .pending);
    rig.runtime.opts.settle = .{ .ms = 0 };
    const cached = try rig.runtime.enliven(sturdy);
    defer rig.runtime.core.releaseCapability(cached, 1) catch unreachable;
    try std.testing.expect(warm.result().ready.capability.eql(cached));
    try std.testing.expect(rig.runtime.wires.get(sibling.session.peer_handle).?.link.output == .pending);

    rig.resident.write_open = false;
    _ = try rig.runtime.core.fetch(rig.session, "another-publication");
    _ = try rig.step();
    try std.testing.expect(rig.runtime.wires.get(rig.session.peer_handle).?.link.output == .pending);
    try std.testing.expectError(error.WaitTimedOut, rig.runtime.enliven(sturdy));
}
