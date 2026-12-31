//! Scheduling and executor retries across the Host's action drain.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const engine = glowcap.ocapn.engine;
const driver = glowcap.driver;
const Host = driver.core.Host;
const frame_cap = harness.frame_cap;
const model = glowcap.ocapn.model;
const Counter = @import("../../support/actors.zig").Counter;
const openPair = harness.host_pair.openPair;
const Action = driver.core.HostAction;

/// One drain attempt. A refused attempt returns to the caller before
/// trying again, so each test chooses exactly when the executor recovers.
const Attempt = union(enum) {
    accept,
    entropy: anyerror,
    refuse_dial,
    fetch_then_refuse: *driver.core.HostSession,
    refuse_cancel,
    refuse_publication,

    pub fn randomSecure(self: Attempt, _: []u8) !void {
        if (self == .entropy) return self.entropy;
        return error.UnexpectedEntropyRequest;
    }
};

const Executor = struct {
    host: *Host,
    attempt: Attempt,

    pub fn prepare(self: Executor, action: Action) !void {
        if (self.attempt == .refuse_publication and (action == .settled or action == .failed))
            return error.PublicationUnavailable;
    }

    pub fn flush(_: Executor, _: engine.PeerHandle) !void {}
    pub fn close(_: Executor, _: engine.PeerHandle) !void {}

    pub fn dial(self: Executor, _: @FieldType(Action, "dial")) !void {
        switch (self.attempt) {
            .fetch_then_refuse => |session| {
                // One session, one parked enliven, and the cancellations
                // for the dial in progress. Give every other seat a vow.
                const occupied = 2 + 1 + self.host.node.pendingDialCancellationCapacity();
                const available = self.host.actions.list.capacity - occupied;
                for (0..available) |_| _ = try self.host.queueFetch(session, "widget");
                return error.DialUnavailable;
            },
            .refuse_dial => return error.DialUnavailable,
            else => {},
        }
    }

    pub fn cancelDial(self: Executor, cancel: @FieldType(Action, "cancel_dial")) !void {
        if (self.attempt == .refuse_cancel) return error.CancelUnavailable;
        try self.host.dialCancelled(cancel.ticket, cancel.route_index);
    }

    pub fn complete(self: Executor, action: Action) !void {
        self.host.freeAction(action);
    }
};

fn drain(host: *Host, attempt: Attempt) !driver.core.DrainResult {
    return driver.core.drainActions(host, attempt, Executor{ .host = host, .attempt = attempt });
}

test "finite host quantum emits resume actions for host-global internal work" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x0d)), .{ .thread_policy = .unchecked, .host_work_quantum = 1 });
    defer host.deinit();

    // These no-op retirement actions model the Node's internal action chain:
    // none names a live session, so no FLUSH/CLOSE or other external action is
    // created. The action queue itself is the only remaining work.
    try host.node.actions.queue.reserve(allocator, 3);
    const absent = engine.PeerHandle.from(999);
    host.node.actions.queue.pushReserved(.{ .retire_exporter = absent });
    host.node.actions.queue.pushReserved(.{ .retire_exporter = absent });
    host.node.actions.queue.pushReserved(.{ .retire_exporter = absent });

    var resumes: usize = 0;
    while (try host.nextAction()) |action| {
        switch (action) {
            .resume_work => resumes += 1,
            else => return error.UnexpectedExternalAction,
        }
    }

    // The first quantum is entered by the initial nextAction call; only the
    // two subsequent slices require an explicit continuation notice.
    try std.testing.expectEqual(@as(usize, 2), resumes);
    try std.testing.expect(!host.node.hasAction());
}

test "finite host quantum does not starve Node work behind a hot session" {
    const allocator = std.testing.allocator;
    var client = test_host.init(allocator, @as([32]u8, @splat(0x2d)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var host = test_host.init(allocator, @as([32]u8, @splat(0x2e)), .{
        .thread_policy = .unchecked,
        .limits = .{ .max_frame_bytes = frame_cap },
        .host_work_quantum = 1,
    });
    defer host.deinit();
    const pair = try openPair(&client, &host, "127.0.0.1:7100");

    const counter = try host.vat.spawn(Counter, .{});
    for (0..4) |_| try host.vat.tellFromIngress(
        pair.b.served.port.ingress,
        counter,
        .{ .verb = "hit", .args = &.{} },
    );
    host.next_work_lane = .session;
    driver.core.testing.markDirty(&host, pair.b.peer_handle);

    try host.node.actions.queue.reserve(allocator, 1);
    host.node.actions.queue.pushReserved(.{ .retire_exporter = engine.PeerHandle.from(1234) });

    // The first slice serves one local turn. The persisted lane cursor makes
    // the next slice retire the Node action even though three turns remain.
    try std.testing.expectEqual(
        driver.core.DrainResult.yielded,
        try drain(&host, .accept),
    );
    try std.testing.expect(host.node.hasAction());
    try std.testing.expectEqual(
        driver.core.DrainResult.yielded,
        try drain(&host, .accept),
    );
    try std.testing.expect(!host.node.hasAction());
}

test "standard host action drain yields between finite-quantum slices" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x0e)), .{ .thread_policy = .unchecked, .host_work_quantum = 1 });
    defer host.deinit();

    try host.node.actions.queue.reserve(allocator, 3);
    const absent = engine.PeerHandle.from(1000);
    host.node.actions.queue.pushReserved(.{ .retire_exporter = absent });
    host.node.actions.queue.pushReserved(.{ .retire_exporter = absent });
    host.node.actions.queue.pushReserved(.{ .retire_exporter = absent });

    // One drain turn consumes exactly one continuation boundary. The
    // embedder can return to its reactor before asking for the next slice.
    try std.testing.expectEqual(
        driver.core.DrainResult.yielded,
        try drain(&host, .accept),
    );
    try std.testing.expect(host.node.hasAction());
    try std.testing.expectEqual(
        driver.core.DrainResult.yielded,
        try drain(&host, .accept),
    );
    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .accept),
    );
    try std.testing.expect(!host.node.hasAction());
}

test "standard host action drain retains a gift-id request on cancellation and retires it on denied entropy" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x1e)), .{
        .thread_policy = .unchecked,
    });
    defer host.deinit();

    const recipient = try host.node.registerPeer(.{});
    const exporter = try host.node.registerPeer(.{});
    try host.node.peer(exporter).?.session_state.registerImport(.from(4));
    const gift = try host.node.enrollForeign(exporter, model.FarRef.object(4));
    try host.node.peer(recipient).?.session_state.installInboundAnswer(.from(77));
    try std.testing.expect(try host.node.interceptFulfilledRoute(recipient, 77, gift.routed.id));

    try std.testing.expectError(
        error.Canceled,
        drain(&host, .{ .entropy = error.Canceled }),
    );
    const parked = (try host.peekAction()) orelse return error.MissingGiftIdAction;
    try std.testing.expect(host.node.hasPendingGift(parked.need_gift_id.ticket));

    const ticket = parked.need_gift_id.ticket;
    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .{ .entropy = error.EntropyUnavailable }),
    );
    try std.testing.expect(!host.node.hasPendingGift(ticket));
    try std.testing.expect((try host.peekAction()) == null);
}

test "standard host action drain retries a dial whose executor fails" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x1f)), .{
        .thread_policy = .unchecked,
    });
    defer host.deinit();

    _ = try host.enlivenSelectOrDial(harness.tcpSturdyref("127.0.0.1:7095", "retry-test"));
    const ticket = ((try host.peekAction()) orelse return error.MissingDialAction).dial.ticket;

    try std.testing.expectError(
        error.DialUnavailable,
        drain(&host, .refuse_dial),
    );
    const parked = (try host.peekAction()) orelse return error.MissingDialAction;
    try std.testing.expectEqual(ticket, parked.dial.ticket);

    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .accept),
    );
    try std.testing.expect((try host.peekAction()) == null);

    try host.dialFailed(ticket, 0, .peer_unreachable, "test dial retired");
    const failed = (try host.takeAction()) orelse return error.MissingDialFailure;
    defer host.freeAction(failed);
    try std.testing.expect(failed == .failed);
}

test "a refused dial keeps its retry seat while the executor starts other work" {
    var host = test_host.init(std.testing.allocator, @splat(0x1f), .{ .thread_policy = .unchecked });
    defer host.deinit();
    var peer = test_host.init(std.testing.allocator, @splat(0x20), .{ .thread_policy = .unchecked });
    defer peer.deinit();
    const pair = try openPair(&host, &peer, "127.0.0.1:7096");
    while (try host.nextAction()) |_| {}
    _ = try host.enlivenSelectOrDial(harness.tcpSturdyref("127.0.0.1:7095", "retry-test"));
    try std.testing.expectError(error.DialUnavailable, drain(&host, .{ .fetch_then_refuse = pair.a }));
    const capacity = host.actions.list.capacity;
    try host.reserveActions(0);
    try std.testing.expectEqual(capacity, host.actions.list.capacity);
}

test "standard host action drain retains a completion when publication preparation fails" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x3f)), .{
        .thread_policy = .unchecked,
    });
    defer host.deinit();

    _ = try host.enlivenSelectOrDial(harness.tcpSturdyref("127.0.0.1:7099", "retry-test"));
    const ticket = ((try host.peekAction()) orelse return error.MissingDialAction).dial.ticket;
    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .accept),
    );
    try host.dialFailed(ticket, 0, .peer_unreachable, "test completion");

    try std.testing.expectError(
        error.PublicationUnavailable,
        drain(&host, .refuse_publication),
    );
    try std.testing.expect((try host.peekAction()).? == .failed);
    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .accept),
    );
    try std.testing.expect((try host.peekAction()) == null);
}

test "standard host action drain retries cancellation until physical acknowledgement" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x21)), .{
        .thread_policy = .unchecked,
    });
    defer host.deinit();

    _ = try host.enlivenSelectOrDial(harness.tcpSturdyref("127.0.0.1:7098", "retry-test"));
    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .accept),
    );
    try std.testing.expectEqual(@as(usize, 1), host.node.pendingDialCount());

    host.beginClose(.cancel, 0);
    try std.testing.expectError(
        error.CancelUnavailable,
        drain(&host, .refuse_cancel),
    );
    const parked = (try host.peekAction()) orelse return error.MissingDialCancellation;
    try std.testing.expect(parked == .cancel_dial);
    try std.testing.expectEqual(@as(usize, 1), host.node.pendingDialCount());

    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .accept),
    );
    try std.testing.expectEqual(@as(usize, 0), host.node.pendingDialCount());
    try std.testing.expectEqual(Host.LifecyclePhase.closed, host.lifecyclePhase());
}

test "a dial cancelled while queued is dropped at peek, never taken" {
    var host = test_host.init(std.testing.allocator, @as([32]u8, @splat(0x22)), .{
        .thread_policy = .unchecked,
    });
    defer host.deinit();

    _ = try host.enlivenSelectOrDial(harness.tcpSturdyref("127.0.0.1:7097", "retry-test"));
    try std.testing.expect((try host.peekAction()).? == .dial);
    // Cancel before the drain begins the effect: the queued row can no
    // longer begin, so peek and take must agree that it is gone.
    host.beginClose(.cancel, 0);
    try std.testing.expectEqual(
        driver.core.DrainResult.drained,
        try drain(&host, .refuse_dial),
    );
    if (try host.peekAction()) |left| try std.testing.expect(left != .dial);
}

test "borrowed action refusal retries in place without reordering" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x20)), .{
        .thread_policy = .unchecked,
    });
    defer host.deinit();

    _ = try host.enlivenSelectOrDial(harness.tcpSturdyref("127.0.0.1:7096", "retry-test"));
    _ = try host.enlivenSelectOrDial(harness.tcpSturdyref("127.0.0.1:7097", "retry-test"));

    const first = ((try host.nextAction()) orelse return error.MissingFirstDial).dial.ticket;
    try std.testing.expect(host.retryBorrowedAction());
    try std.testing.expectEqual(first, (try host.peekAction()).?.dial.ticket);
    const retried = (try host.takeAction()) orelse return error.MissingRetriedAction;
    defer host.freeAction(retried);
    try std.testing.expectEqual(first, retried.dial.ticket);
    const second = ((try host.nextAction()) orelse return error.MissingSecondDial).dial.ticket;
    try std.testing.expect(first != second);
    try std.testing.expect((try host.nextAction()) == null);

    try host.dialFailed(first, 0, .peer_unreachable, "test dial retired");
    try host.dialFailed(second, 0, .peer_unreachable, "test dial retired");
    while (try host.takeAction()) |action| host.freeAction(action);
}
