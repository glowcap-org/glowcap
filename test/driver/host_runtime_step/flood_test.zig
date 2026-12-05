//! Half-open handshakes in bulk, refused at the admission bound. A bounded
//! runtime whose open slots are all held by handshakes that never finish
//! refuses the next arrival without growing past the admitted shells.
//! Once the handshake deadline frees the slots, an honest session opens and calls.
//! Redeem dials a partner's handoffs induce hold at most their share of that
//! pool, so accepts and the application's own dials still admit beside them.

const std = @import("std");
const wait = @import("../../support/wait.zig");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const driver = glowcap.driver;
const net = glowcap.net;
const tcp = net.tcp;

const frame_cap = 8192;
const slots = 4;

const harness = @import("harness.zig");
const node_harness = @import("../../engine/node/harness.zig");
const Treasure = harness.Treasure;
const DialRecorder = harness.DialRecorder;
const opts = harness.opts;

/// Accept one honest partner, publish the greeter, and serve until it leaves.
/// Raising `stop` before a partner dials ends the task without an accept.
fn serveHonest(server: *driver.Server, stop: *const std.atomic.Value(bool)) anyerror!void {
    if (!try wait.acceptableUnlessStopped(server, stop)) return;
    const session = try server.accept();
    defer session.deinit();
    _ = try session.publish("treasure", Treasure, .{});
    try session.serve();
}

test "host runtime: a flood of half-open signed handshakes is refused at max_pending_opens while an honest session still opens and calls" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Never stepped, so a dial to one stays in its handshake and holds one
    // of the bounded runtime's open slots until the handshake deadline. The
    // host refuses a second dial to the same partner, so each slot gets its own.
    var silent: [slots + 1]*driver.Server = undefined;
    var silent_bufs: [slots + 1][64]u8 = undefined;
    var silent_designators: [slots + 1][tcp.designator_buf_len]u8 = undefined;
    var silent_locators: [slots + 1]model.PeerLocator = undefined;
    var opened: usize = 0;
    defer for (silent[0..opened]) |server| server.deinit();
    for (&silent, &silent_bufs, &silent_designators, &silent_locators) |*server, *buf, *designator, *locator| {
        server.* = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
        opened += 1;
        const address = try tcp.parseDesignator(try server.*.localDesignator(buf));
        locator.* = tcp.locatorFromAddress(designator, address);
    }

    var bounded = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, .{
        .frame_cap = frame_cap,
        .max_pending_opens = slots,
        .handshake = .{ .ms = 1_000 },
        .settle = .{ .ms = 10_000 },
    });
    defer bounded.deinit();
    var bounded_buf: [64]u8 = undefined;
    const bounded_address = try tcp.parseDesignator(try bounded.localDesignator(&bounded_buf));

    var recorder = DialRecorder{};
    for (silent_locators[0..slots], 0..) |locator, tag| try bounded.runtime.startDial(locator, .inherit, tag, .{
        .ctx = &recorder,
        .opened = DialRecorder.opened,
        .failed = DialRecorder.failed,
    });

    // The next arrival is refused, and the runtime holds exactly the
    // admitted shells.
    try std.testing.expectError(driver.Error.PendingOpenLimitReached, bounded.runtime.connectLocator(silent_locators[slots], .inherit));
    try std.testing.expectEqual(@as(usize, slots), bounded.runtime.open_admissions);

    // The handshake deadline frees the slots without any session opening.
    var rounds: usize = 0;
    while (bounded.runtime.open_admissions != 0 and rounds < 500) : (rounds += 1) {
        try std.testing.expect(!try bounded.waitAcceptable(10));
    }
    try std.testing.expectEqual(@as(usize, 0), bounded.runtime.open_admissions);
    try std.testing.expect(recorder.opened_session == null and recorder.failed_err != null);

    // An honest session now opens, fetches the published capability, and
    // makes one call that returns within its ten second budget.
    var stop = std.atomic.Value(bool).init(false);
    var serve_future = try io.concurrent(serveHonest, .{ bounded, &stop });
    var served = false;
    errdefer if (!served) {
        stop.store(true, .release);
        wait.joinedUnwinding("serve", serve_future.await(io));
    };
    {
        var client_buf: [tcp.designator_buf_len]u8 = undefined;
        var client = try driver.connect(
            allocator,
            io,
            .{ .symbols = &.{.tcp} },
            tcp.locatorFromAddress(&client_buf, bounded_address),
            .ephemeral,
            opts,
        );
        defer client.deinit();
        const treasure = try client.fetch("treasure");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const reply = try client.call(treasure, "greet", &.{}, arena.allocator());
        try std.testing.expect(reply == .fulfilled and reply.fulfilled == .string);
        try std.testing.expectEqualStrings("hello from the step server", reply.fulfilled.string);
    }
    served = true;
    try serve_future.await(io);
}

/// Step until every open admission has settled. The handshake deadline is the
/// only thing that frees a slot a silent partner holds.
fn stepUntilNoOpens(runtime: *driver.HostRuntime) !void {
    var rounds: usize = 0;
    while (runtime.open_admissions != 0 and rounds < 1_000) : (rounds += 1) _ = try runtime.stepAny(10);
    try std.testing.expectEqual(@as(usize, 0), runtime.open_admissions);
    try std.testing.expectEqual(@as(usize, 0), runtime.redeem_dial_admissions);
}

/// Redeem `locator` as a partner's give does: a signed give on its own held
/// answer of `recipient`, which stages a redeem dial no application owns.
fn giveRedeem(runtime: *driver.HostRuntime, recipient: glowcap.ocapn.engine.PeerHandle, position: u64, locator: model.PeerLocator) !void {
    const node = &runtime.core.node;
    const uri = try model.uri.writePeer(std.testing.allocator, locator);
    defer std.testing.allocator.free(uri);
    var give: [24]u8 = undefined;
    const bytes = try std.mem.print(&give, "give-{d}", .{position});
    try node.acceptGive(recipient, try node_harness.holdAnswer(node, recipient, position), bytes, uri);
}

test "host runtime: redeem dials hold at most their share of the open pool while accepts and application dials still admit" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Never stepped, as above: a dial to one holds its open slot until the
    // handshake deadline, and each dial needs its own partner.
    var silent: [slots]*driver.Server = undefined;
    var silent_bufs: [slots][64]u8 = undefined;
    var silent_designators: [slots][tcp.designator_buf_len]u8 = undefined;
    var silent_locators: [slots]model.PeerLocator = undefined;
    var opened: usize = 0;
    defer for (silent[0..opened]) |server| server.deinit();
    for (&silent, &silent_bufs, &silent_designators, &silent_locators) |*server, *buf, *designator, *locator| {
        server.* = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
        opened += 1;
        const address = try tcp.parseDesignator(try server.*.localDesignator(buf));
        locator.* = tcp.locatorFromAddress(designator, address);
    }

    var bounded = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, .{
        .frame_cap = frame_cap,
        .max_pending_opens = slots,
        .max_pending_redeem_dials = 1,
        .handshake = .{ .ms = 2_000 },
        .settle = .{ .ms = 2_000 },
    });
    defer bounded.deinit();
    var bounded_buf: [64]u8 = undefined;
    const bounded_address = try tcp.parseDesignator(try bounded.localDesignator(&bounded_buf));
    const runtime = bounded.runtime;

    // A partner's gives naming two exporters this host has never dialed stage
    // two redeem dials, each under its own ticket.
    const recipient = try runtime.core.node.registerPeer(.{});
    try giveRedeem(runtime, recipient, 1, silent_locators[0]);
    try giveRedeem(runtime, recipient, 2, silent_locators[1]);
    try std.testing.expectEqual(@as(usize, 2), runtime.core.node.pendingDialCount());
    _ = try runtime.stepAny(0);

    // One redeem dial holds the share. The other is refused at admission with
    // three pool slots free, so the share refused it and not the pool, and
    // its single-route ticket retires.
    try std.testing.expectEqual(@as(usize, 1), runtime.redeem_dial_admissions);
    try std.testing.expectEqual(@as(usize, 1), runtime.open_admissions);
    try std.testing.expectEqual(@as(usize, 1), runtime.core.node.pendingDialCount());

    // The application's own dial is not held to the share.
    var recorder = DialRecorder{};
    try runtime.startDial(silent_locators[2], .inherit, 2, .{
        .ctx = &recorder,
        .opened = DialRecorder.opened,
        .failed = DialRecorder.failed,
    });
    try std.testing.expectEqual(@as(usize, 2), runtime.open_admissions);
    try std.testing.expectEqual(@as(usize, 1), runtime.redeem_dial_admissions);

    // Nor is an accept: an honest partner opens while the share is held.
    var stop = std.atomic.Value(bool).init(false);
    var client = try io.concurrent(harness.connectAndHold, .{ allocator, io, bounded_address, &stop });
    var client_joined = false;
    errdefer if (!client_joined) {
        stop.store(true, .release);
        wait.joinedUnwinding("client", client.await(io));
    };
    var acceptable = false;
    var rounds: usize = 0;
    while (!acceptable and rounds < 500) : (rounds += 1) acceptable = try bounded.waitAcceptable(10);
    try std.testing.expect(acceptable);
    const accepted = try bounded.accept();
    defer accepted.deinit();
    try std.testing.expectEqual(@as(usize, 1), runtime.redeem_dial_admissions);

    // The handshake deadline settles the held dials, and the share comes back.
    try stepUntilNoOpens(runtime);
    try std.testing.expectEqual(@as(usize, 0), runtime.core.node.pendingDialCount());
    try std.testing.expect(recorder.opened_session == null and recorder.failed_err != null);

    try giveRedeem(runtime, recipient, 3, silent_locators[3]);
    _ = try runtime.stepAny(0);
    try std.testing.expectEqual(@as(usize, 1), runtime.redeem_dial_admissions);
    try std.testing.expectEqual(@as(usize, 1), runtime.core.node.pendingDialCount());
    try stepUntilNoOpens(runtime);

    stop.store(true, .release);
    client_joined = true;
    try client.await(io);
}
