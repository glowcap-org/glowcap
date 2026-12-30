//! The in-process transport, with no sockets and no file descriptors: dial
//! and accept rendezvous by designator on an in-process switchboard, and the
//! bytes flow over in-process pipes.
//!
//! The first two scenarios ride the runtime: `driver.listen` and
//! `driver.connect` over the transports value's `inproc` symbol and one
//! shared exchange, with the same verified keyed handshake it runs for
//! tcp. A full OCapN conversation, keyed `op:start-session`, bootstrap fetch,
//! deliver, and the fulfilled reply, round-trips entirely in process, and a
//! dial to an unbound designator fails closed. The rest drive the blocking
//! `inproc.Network` listener through the netlayer contract directly: a close
//! wakes a parked accept and a finite wait, an unbounded wait parks until a
//! dial arrives, and a close races in-flight dials without touching freed
//! state.

const std = @import("std");
const glowcap = @import("glowcap");
const netlayer_test = @import("../support/netlayer.zig");
const support_actors = @import("../support/actors.zig");
const wait = @import("../support/wait.zig");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const actors = glowcap.actors;
const driver = glowcap.driver;
const driver_serve = @import("../support/driver_serve.zig");
const net = glowcap.net;
const inproc = net.inproc;

const frame_cap = 4096;
const node_designator = "greeter-node";

/// Finite budgets: a partner that goes quiet fails the suite instead of
/// parking it.
const dial_opts: driver.SessionOptions = .{
    .frame_cap = frame_cap,
    .handshake = .{ .ms = 10_000 },
    .settle = .{ .ms = 10_000 },
};

const Greeter = support_actors.StaticReplyValueActor("greet", "hello over inproc");

const ReplyState = struct {
    done: bool = false,
    ok: bool = false,
};

fn onGreeting(ctx: ?*anyopaque, resolution: actors.Resolution) void {
    const state: *ReplyState = @ptrCast(@alignCast(ctx.?));
    state.done = true;
    state.ok = switch (resolution) {
        .fulfilled => |arg| switch (arg) {
            .string => |text| std.mem.eql(u8, text, "hello over inproc"),
            else => false,
        },
        .broken, .give => false,
    };
}

const hostOnce = driver_serve.serveOnceWith(Greeter);

/// Dial the in-process node by designator through `driver.connect`, fetch
/// the greeter, call it through the callback-and-step pump, and assert the
/// reply.
fn callOnce(io: std.Io, exchange: *net.inproc_completion.Exchange, allocator: std.mem.Allocator) !void {
    var session = try driver.connect(allocator, io, .{ .symbols = &.{.inproc}, .inproc = exchange }, .{
        .transport = model.transport.inproc,
        .designator = node_designator,
        .hints = model.Hints.emptyFalse(),
    }, .ephemeral, dial_opts);
    defer session.deinit();

    const greeter = try session.fetch("greeter");
    const promise = try session.send(greeter, "greet", &.{.{ .string = "glowcap" }});
    var state = ReplyState{};
    try promise.on(.{ .ctx = &state, .func = onGreeting });
    while (!state.done) {
        const progress = try session.step();
        if (progress == .closed) break;
    }
    try std.testing.expect(state.done and state.ok);
}

test "inproc netlayer: full keyed handshake + fetch + call round-trips with no socket" {
    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var exchange = net.inproc_completion.Exchange.init(allocator);
    defer exchange.deinit();

    // Bind the server before the client dials, so the switchboard has the node.
    var server = try driver.listen(allocator, io, .{ .symbols = &.{.inproc}, .inproc = &exchange }, model.transport.inproc, .{ .designator = node_designator }, .ephemeral, dial_opts);
    defer server.deinit();

    var host_future = try io.concurrent(hostOnce, .{server});
    const client_result = callOnce(io, &exchange, allocator);
    const host_result = host_future.await(io);
    try client_result;
    try host_result;
}

test "inproc netlayer: dialing an unbound designator fails closed" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var exchange = net.inproc_completion.Exchange.init(allocator);
    defer exchange.deinit();

    // No listener bound at that designator is the in-memory refused-partner
    // case (ADR-0030): the dial fails closed with ConnectionRefused, the typed
    // reason a reconnecting caller acts on.
    try std.testing.expectError(error.ConnectionRefused, driver.connect(allocator, io, .{ .symbols = &.{.inproc}, .inproc = &exchange }, .{
        .transport = model.transport.inproc,
        .designator = "no-such-node",
        .hints = model.Hints.emptyFalse(),
    }, .ephemeral, dial_opts));
}

/// Park an accept on the listener and expect the clean closed verdict: the
/// listener was closed with nothing pending, so accept reports the partner-less
/// close as `error.ConnectionLost`.
fn acceptUntilClosed(listener: net.netlayer.Listener, allocator: std.mem.Allocator) anyerror!void {
    var peer = engine.Peer.initNegotiating(allocator);
    defer peer.deinit();
    var read_buf: [256]u8 = undefined;
    var write_buf: [256]u8 = undefined;
    try std.testing.expectError(
        error.ConnectionLost,
        listener.accept(&peer, .{ .read = &read_buf, .write = &write_buf }),
    );
}

test "inproc netlayer: closing the listener wakes a parked accept cleanly" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var network = inproc.Network.init(allocator, io);
    defer network.deinit();

    const listener = try netlayer_test.listenBlocking(network.netlayer(), allocator, .{ .designator = "close-me" });

    // Park an accept on its own fiber, wait until it has released the lock to
    // wait, then close the listener out from under it. The woken accepter must
    // observe the close and return before the listener frees its mutex and
    // pending list, the waiter accounting in the close path is what makes
    // that safe.
    var accept_future = try io.concurrent(acceptUntilClosed, .{ listener, allocator });
    try untilOperationParked(io, listener);
    netlayer_test.close(listener);
    try accept_future.await(io);
}

/// Wait until one accept or readiness operation is in flight on `listener`
/// and has released the listener lock to wait. Each operation counts itself
/// under the lock and holds it until its wait releases it, so a count seen
/// under the lock is a parked operation. A close from here on wakes it rather
/// than racing its entry.
fn untilOperationParked(io: std.Io, listener: net.netlayer.Listener) !void {
    const state: *inproc.InprocListener = @ptrCast(@alignCast(listener.ctx));
    const deadline = wait.deadlineAfter(io, wait.default_deadline_ms);
    while (true) {
        state.mutex.lockUncancelable(io);
        const operations = state.operations;
        state.mutex.unlock(io);
        if (operations != 0) return;
        if (wait.expired(io, deadline)) return error.WaitTimedOut;
        std.Thread.yield() catch {};
    }
}

test "inproc netlayer: a refused readiness poll names the listener refused, not closed" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var network = inproc.Network.init(allocator, io);
    defer network.deinit();

    const listener = try netlayer_test.listenBlocking(network.netlayer(), allocator, .{ .designator = "refused-poll" });
    defer netlayer_test.close(listener);
    {
        var script: net.poll.testing.Script = .{ .errnos = &.{.NOMEM} };
        const guard = net.poll.testing.inject(&script);
        defer guard.deinit();
        try std.testing.expectError(error.AcceptRefused, listener.waitAcceptable(0));
        try std.testing.expectEqual(@as(usize, 1), script.calls);
    }
    // The listener is still open, so the next wait reports no arrival.
    try std.testing.expect(!try listener.waitAcceptable(0));
}

fn waitFiniteUntilClosed(listener: net.netlayer.Listener) anyerror!void {
    try std.testing.expectError(error.ConnectionLost, listener.waitAcceptable(10_000));
}

test "inproc netlayer: close joins a finite readiness wait before freeing storage" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var network = inproc.Network.init(allocator, io);
    defer network.deinit();

    const listener = try netlayer_test.listenBlocking(network.netlayer(), allocator, .{ .designator = "finite-close" });
    var waiter = try io.concurrent(waitFiniteUntilClosed, .{listener});
    try untilOperationParked(io, listener);
    netlayer_test.close(listener);
    try waiter.await(io);
}

fn waitAcceptableForever(listener: net.netlayer.Listener, outcome: *std.atomic.Value(u8)) anyerror!void {
    const ready = try listener.waitAcceptable(-1);
    outcome.store(if (ready) 1 else 2, .release);
    try std.testing.expect(ready);
}

test "inproc netlayer: unbounded waitAcceptable parks until a dial arrives" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var network = inproc.Network.init(allocator, io);
    defer network.deinit();

    const listener = try netlayer_test.listenBlocking(network.netlayer(), allocator, .{ .designator = "wait-forever" });
    defer netlayer_test.close(listener);

    var outcome = std.atomic.Value(u8).init(0);
    var waiter = try io.concurrent(waitAcceptableForever, .{ listener, &outcome });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .real);
    try std.testing.expectEqual(@as(u8, 0), outcome.load(.acquire));

    var peer = engine.Peer.initNegotiating(allocator);
    defer peer.deinit();
    var read_buf: [256]u8 = undefined;
    var write_buf: [256]u8 = undefined;
    var conn = try network.netlayer().dial(&peer, .{
        .transport = inproc.transport_name,
        .designator = "wait-forever",
        .hints = model.Hints.emptyFalse(),
    }, .{ .read = &read_buf, .write = &write_buf }, .inherit);
    defer conn.deinit();

    try waiter.await(io);
    try std.testing.expectEqual(@as(u8, 1), outcome.load(.acquire));
}

/// One racing dial: either it wins (a connection comes back, whose pipes the
/// close has already EOF'd, so it is torn down immediately) or the close wins
/// and the dial fails closed with `ConnectionLost`. Anything else, in
/// particular touching the listener after `close` freed it, is the race this
/// test exists to catch.
fn dialAgainstClose(network: *inproc.Network, allocator: std.mem.Allocator) anyerror!void {
    var peer = engine.Peer.initNegotiating(allocator);
    defer peer.deinit();
    var read_buf: [256]u8 = undefined;
    var write_buf: [256]u8 = undefined;

    var conn = network.netlayer().dial(&peer, .{
        .transport = inproc.transport_name,
        .designator = "race-me",
        .hints = model.Hints.emptyFalse(),
    }, .{ .read = &read_buf, .write = &write_buf }, .inherit) catch |err| switch (err) {
        // The close won, two ways (ADR-0030): the listener was flagged closed
        // after this dial pinned it but before enqueue (ConnectionLost), or it
        // was already unregistered when the dial looked it up, so the dial never
        // found a listener at all (ConnectionRefused). Both are the race
        // resolving cleanly; anything else is a real fault.
        error.ConnectionLost, error.ConnectionRefused => return,
        else => return err,
    };
    conn.deinit();
}

test "inproc netlayer: closing the listener races concurrent dials without touching freed state" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var network = inproc.Network.init(allocator, io);
    defer network.deinit();

    const listener = try netlayer_test.listenBlocking(network.netlayer(), allocator, .{ .designator = "race-me" });

    // Fire a burst of dials and close the listener while they are in flight.
    // The dial path pins the listener between the registry lookup and the
    // enqueue, and `listenerClose` waits the pins out between unregister and
    // its frees, so every dial lands on live state: it is accepted into the
    // pending sweep, refused by the closed flag, or never finds the listener
    // at all.
    const dials = 8;
    var futures: [dials]std.Io.Future(anyerror!void) = undefined;
    for (&futures) |*f| f.* = try io.concurrent(dialAgainstClose, .{ &network, allocator });
    netlayer_test.close(listener);
    var first_err: ?anyerror = null;
    for (&futures) |*f| f.await(io) catch |err| {
        if (first_err == null) first_err = err;
    };
    if (first_err) |err| return err;

    // The listener is gone from the switchboard: a late dial finds no listener
    // and fails closed with the refused-partner reason (ADR-0030).
    try std.testing.expectError(error.ConnectionRefused, dialAgainstCloseDirect(&network, allocator));
}

test "inproc listener close leaves a replacement registered under the same name" {
    var network = inproc.Network.init(std.testing.allocator, std.testing.io);
    defer network.deinit();
    const old = try network.bindFrame(std.testing.allocator, "notify-close");
    old.shutdown();
    const replacement = try network.bindFrame(std.testing.allocator, "notify-close");
    defer std.testing.expect(replacement.close() == null) catch unreachable;
    try std.testing.expect(old.close() == null);
    try queueAndHangUp(&network);
}

test "inproc listener wake failure releases arrivals and preserves the failure on close" {
    var network = inproc.Network.init(std.testing.allocator, std.testing.io);
    defer network.deinit();
    const listener = try network.bindFrame(std.testing.allocator, "notify-close");
    try queueAndHangUp(&network);
    var read: [256]u8 = undefined;
    var write: [256]u8 = undefined;
    const fd = listener.wake.read;
    listener.wake.read = -1;
    const result = listener.acceptFrameStream(std.testing.allocator, .syrup, frame_cap, &read, &write);
    listener.wake.read = fd;
    try std.testing.expectError(error.WakeDrainFailed, result);
    try std.testing.expectEqual(error.WakeDrainFailed, listener.close().?.cause);
}

test "inproc listener claims an arrival before notifying outside the lock" {
    const Probe = struct {
        listener: *inproc.InprocListener,
        remaining: ?usize = null,

        fn notify(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // This test drives every operation on one thread.
            self.remaining = self.listener.pending.len;
        }
    };
    var network = inproc.Network.init(std.testing.allocator, std.testing.io);
    defer network.deinit();
    const listener = try network.bindFrame(std.testing.allocator, "notify-close");
    var probe = Probe{ .listener = listener };
    defer std.testing.expect(listener.close() == null) catch unreachable;
    try queueAndHangUp(&network);
    try queueAndHangUp(&network);
    listener.setArrivalNotifier(.{ .ctx = &probe, .notify_fn = Probe.notify });
    try std.testing.expectEqual(2, probe.remaining.?);
    var read: [256]u8 = undefined;
    var write: [256]u8 = undefined;
    var accepted = try listener.acceptFrameStream(std.testing.allocator, .syrup, frame_cap, &read, &write);
    defer accepted.deinit();
    try std.testing.expectEqual(1, probe.remaining.?);
}

const SlowArrival = struct {
    entered: *std.atomic.Value(bool),
    release: *std.atomic.Value(bool),

    fn notify(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
};

fn queueAndHangUp(network: *inproc.Network) anyerror!void {
    var read_buf: [256]u8 = undefined;
    var write_buf: [256]u8 = undefined;
    var stream = try network.connectFrameStream("notify-close", .syrup, frame_cap, &read_buf, &write_buf);
    stream.deinit();
}

fn closeRawListener(listener: *inproc.InprocListener, returned: *std.atomic.Value(bool)) void {
    std.testing.expect(listener.close() == null) catch unreachable;
    returned.store(true, .release);
}

test "inproc listener close drains an in-flight arrival notification" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var network = inproc.Network.init(allocator, io);
    defer network.deinit();

    const listener = try network.bindFrame(allocator, "notify-close");
    var entered = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);
    var slow = SlowArrival{ .entered = &entered, .release = &release };
    listener.setArrivalNotifier(.{ .ctx = &slow, .notify_fn = SlowArrival.notify });

    var dial = try io.concurrent(queueAndHangUp, .{&network});
    while (!entered.load(.acquire)) std.Thread.yield() catch {};

    var close_returned = std.atomic.Value(bool).init(false);
    var close = try io.concurrent(closeRawListener, .{ listener, &close_returned });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .real);
    try std.testing.expect(!close_returned.load(.acquire));

    release.store(true, .release);
    try dial.await(io);
    close.await(io);
    try std.testing.expect(close_returned.load(.acquire));
}

/// As `dialAgainstClose`, but surfacing the dial error to the caller so the
/// post-close assertion can demand the refused-partner reason.
fn dialAgainstCloseDirect(network: *inproc.Network, allocator: std.mem.Allocator) anyerror!void {
    var peer = engine.Peer.initNegotiating(allocator);
    defer peer.deinit();
    var read_buf: [256]u8 = undefined;
    var write_buf: [256]u8 = undefined;
    var conn = try network.netlayer().dial(&peer, .{
        .transport = inproc.transport_name,
        .designator = "race-me",
        .hints = model.Hints.emptyFalse(),
    }, .{ .read = &read_buf, .write = &write_buf }, .inherit);
    conn.deinit();
}

const flood_frames = 1024;
const flood_frame_bytes = 1024;

fn floodFrames(stream: *inproc.InprocFrameStream, sent: *std.atomic.Value(usize)) anyerror!void {
    const frame: [flood_frame_bytes]u8 = @splat('x');
    for (0..flood_frames) |_| {
        try stream.writeFrame(&frame);
        _ = sent.fetchAdd(1, .release);
    }
}

fn sentFor(sent: *const std.atomic.Value(usize)) usize {
    return sent.load(.acquire);
}

test "inproc netlayer: a reader that stops reading stops its sender, and reading again lets it finish" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var network = inproc.Network.init(allocator, io);
    defer network.deinit();
    const listener = try network.bindFrame(allocator, "stalled");
    defer std.testing.expect(listener.close() == null) catch unreachable;

    var dial_read: [256]u8 = undefined;
    var dial_write: [256]u8 = undefined;
    var sender = try network.connectFrameStream("stalled", .syrup, frame_cap, &dial_read, &dial_write);
    defer sender.deinit();
    var accept_read: [256]u8 = undefined;
    var accept_write: [256]u8 = undefined;
    var reader = try listener.acceptFrameStream(allocator, .syrup, frame_cap, &accept_read, &accept_write);
    defer reader.deinit();

    // The sender has a megabyte to send and the reader takes none of it.
    var sent: std.atomic.Value(usize) = .init(0);
    var flood = try io.concurrent(floodFrames, .{ &sender, &sent });
    // The sender stalls with a small part sent: what the pipe holds, and
    // never the whole flood however long the reader stays away.
    var last: usize = 0;
    var quiet: usize = 0;
    while (quiet < 25) {
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(2), .real);
        const now = sentFor(&sent);
        quiet = if (now == last) quiet + 1 else 0;
        last = now;
    }
    try std.testing.expect(last != 0 and last < flood_frames / 4);

    // Reading lets the sender finish, with every frame arriving in order.
    for (0..flood_frames) |_| {
        var frame = try reader.readFrame();
        defer frame.deinit();
    }
    try flood.await(io);
    try std.testing.expectEqual(@as(usize, flood_frames), sentFor(&sent));
}
