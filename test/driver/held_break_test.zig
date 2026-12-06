//! A settle the chain check refuses breaks its promise, and the break parks
//! on a projection recipient under outbound pressure. The row holds the break
//! until the pump runs the action again, which finishes it for every origin:
//! the projection's holder hears the break, and the Node queue moves on.
//!
//! Only a vow's settle can lift a promise, so for an answer and an inline give
//! the refusal is the bound itself: at `max_resolution_chain` zero, a settle
//! to any capability would carry the chain one hop past it.
const std = @import("std");
const glowcap = @import("glowcap");
const model = glowcap.ocapn.model;
const resolution_chain = glowcap.ocapn.engine.resolution_chain;
const driver = glowcap.driver;
const Host = driver.core.Host;
const capture = @import("../support/capture.zig");
const support = @import("../support/core_host.zig");
const h = @import("core_host/harness.zig");
const fixture = @import("promise_argument/fixture.zig");
const a = std.testing.allocator;

/// Listens on the promise its call carries and keeps it, so the test reads
/// what the holder of a projection heard.
const Listener = struct {
    pub var heard: capture.CapturedRef = .{};
    pub var kept: ?driver.Capability = null;

    pub fn handle(_: *@This(), ht: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        const cap = try args.capability(0);
        kept = cap;
        switch (try ht.host.resolveCapability(ht.session.?, cap)) {
            .pending => |vow| try ht.host.vowOn(vow, .{ .ctx = &heard, .func = capture.CapturedRef.record }),
            .resolved => return error.AlreadyResolved,
        }
        return .{ .void = {} };
    }
};

fn expectHeardChainBreak() !void {
    try std.testing.expect(Listener.heard.broken);
    try std.testing.expectEqualStrings(resolution_chain.chain_limit_message, Listener.heard.brokenReason());
}

fn expectState(host: *Host, id: anytype, expected: anytype) !void {
    const row = host.capability_promises.get(id) orelse return error.NoPromiseRow;
    try std.testing.expectEqual(expected, std.meta.activeTag(row.state));
}

test "an answer's settle refused at the chain bound finishes its parked break" {
    Listener.heard = .{};
    Listener.kept = null;
    var f: fixture.Fixture = undefined;
    try f.init(.{ .thread_policy = .unchecked, .verify_partner = false });
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    // The client serves the listener the acceptor passes its promise to.
    _ = try f.pair.a.served.publish(&f.dialer.vat, "listener", driver.core.Hosting(Listener), .{ .inner = .{} });
    const position = try fixture.importOf(&f.acceptor, f.pair.b, "listener", f.pair);
    const listener = try f.acceptor.liftCapability(f.pair.b, .{ .far = model.FarRef.object(position) });

    // The reader keeps the promise lifted from the client's question at 8,
    // and the acceptor projects it to the client's listener.
    try f.ask(8);
    const owner_answer = fixture.Greeter.resolver;
    fixture.Reader.keep = true;
    try f.passPromise(8);
    const promise = fixture.Reader.kept orelse return error.NoPromise;
    const id = f.acceptor.capabilities.resolve(promise).?.deferred;
    const listen = try f.acceptor.sendValues(f.pair.b, listener, "listen", &.{.{ .capability = promise }}, arena.allocator());
    try f.pump();
    _ = try f.projectionOf(@backingInt(id));
    try std.testing.expect(!Listener.heard.broken);

    // The answer settles to a capability past the bound while the client's
    // line is held, so the break parks on the projection.
    const target = try f.acceptor.spawn(f.pair.b, driver.core.Hosting(fixture.Target), .{ .inner = .{} });
    const chain_bound = f.acceptor.opts.limits.max_resolution_chain;
    f.acceptor.opts.limits.max_resolution_chain = 0;
    try f.holdNextSettlement(10);
    try f.acceptor.resolverFulfillValue(owner_answer, .{ .capability = target }, arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), f.acceptor.parked_node_actions.count());
    try expectState(&f.acceptor, id, .breaking);
    f.acceptor.opts.limits.max_resolution_chain = chain_bound;

    try f.releaseLine();
    try expectHeardChainBreak();
    try expectState(&f.acceptor, id, .broken);
    try std.testing.expectEqual(@as(usize, 0), f.acceptor.parked_node_actions.count());
    try std.testing.expect(!f.acceptor.node.hasAction());
    try f.expectServing();

    try f.acceptor.vowRelease(listen);
    try f.acceptor.releaseCapability(target, 1);
    try f.acceptor.releaseCapability(promise, 1);
    try f.acceptor.releaseCapability(listener, 1);
    try f.dialer.releaseCapability(Listener.kept orelse return error.NothingKept, 1);
    try f.pump();
}

/// Keeps the capability its call carries, which arrives as an inline give.
const Keeper = struct {
    pub var kept: ?driver.Capability = null;
    pub fn handle(_: *@This(), _: *driver.HostTurn, _: ?[]const u8, args: driver.Args) !driver.Value {
        kept = try args.capability(0);
        return .{ .void = {} };
    }
};

fn fetchHeld(host: *Host, hosts: []const *Host, pairs: []const h.Pair, dials: *std.ArrayList(h.ParkedDial), session: *driver.core.HostSession, name: []const u8) !driver.Capability {
    var captured: h.CapturedRef = .{};
    try host.vowOn(try host.fetch(session, name), .{ .ctx = &captured, .func = h.CapturedRef.record });
    try h.pumpToQuiescence(a, hosts, pairs, dials);
    return host.liftCapability(session, try captured.require());
}

test "an inline give's settle refused at the chain bound finishes its parked break" {
    Listener.heard = .{};
    Listener.kept = null;
    Keeper.kept = null;
    const options = Host.Options.init(.unchecked, h.frame_cap);
    var exporter = support.init(a, @splat(0xe1), options);
    defer exporter.deinit();
    var gifter = support.init(a, @splat(0xe2), options);
    defer gifter.deinit();
    var recipient = support.init(a, @splat(0xe3), options);
    defer recipient.deinit();
    const hosts = [_]*Host{ &exporter, &gifter, &recipient };
    var dials: std.ArrayList(h.ParkedDial) = .empty;
    defer h.deinitParked(a, &dials);

    const g_to_e = try h.openPair(a, &gifter, &exporter, "127.0.0.1:7981", &dials);
    _ = try g_to_e.b.served.publish(&exporter.vat, "widget", h.Widget, .{});
    const r_to_g = try h.openPair(a, &recipient, &gifter, "127.0.0.1:7982", &dials);
    _ = try r_to_g.a.served.publish(&recipient.vat, "keeper", driver.core.Hosting(Keeper), .{ .inner = .{} });
    _ = try r_to_g.b.served.publish(&gifter.vat, "listener", driver.core.Hosting(Listener), .{ .inner = .{} });
    const widget = try fetchHeld(&gifter, &hosts, &.{g_to_e}, &dials, g_to_e.a, "widget");
    const keeper = try fetchHeld(&gifter, &hosts, &.{r_to_g}, &dials, r_to_g.b, "keeper");
    const listener = try fetchHeld(&recipient, &hosts, &.{r_to_g}, &dials, r_to_g.a, "listener");

    // The gifter passes the exporter's widget, so the recipient holds an
    // inline give, and the recipient projects that promise to the gifter's
    // listener.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const kept_vow = try gifter.sendValues(r_to_g.b, keeper, "keep", &.{.{ .capability = widget }}, arena.allocator());
    try h.pumpToQuiescence(a, &hosts, &.{ g_to_e, r_to_g }, &dials);
    const promise = Keeper.kept orelse return error.NothingKept;
    const id = recipient.capabilities.resolve(promise).?.deferred;
    const listen = try recipient.sendValues(r_to_g.a, listener, "listen", &.{.{ .capability = promise }}, arena.allocator());
    try h.pumpToQuiescence(a, &hosts, &.{ g_to_e, r_to_g }, &dials);
    try std.testing.expectEqual(@as(usize, 1), recipient.capability_promises.get(id).?.projections.items.len);
    try std.testing.expectEqual(@as(usize, 1), dials.items.len);

    // The recipient dials the exporter to withdraw the give. The settle the
    // withdraw answer queues lifts the widget past the bound while the
    // recipient cannot write to the gifter, so the break parks there.
    const parked = dials.items[0];
    const accepted = try h.publishAndOpenAccepted(&exporter, "tcp", "127.0.0.1:7981", &.{});
    const pending = recipient.pendingDial(parked.ticket, 0) orelse return error.MissingPendingDial;
    const dialed = try recipient.openDialedLocator(.{
        .transport = pending.locator.transport,
        .designator = pending.locator.designator,
        .hints = model.Hints.emptyFalse(),
    });
    const r_to_e = h.Pair{ .ah = &recipient, .a = dialed, .bh = &exporter, .b = accepted };
    const pairs = [_]h.Pair{ g_to_e, r_to_g, r_to_e };
    try h.pumpToQuiescence(a, &hosts, &pairs, &dials);
    const peer = r_to_g.a.served.port.peer;
    const budget = peer.outbound_budget;
    peer.outbound_budget = 0;
    recipient.opts.limits.max_resolution_chain = 0;
    _ = try recipient.exporterDialed(parked.ticket, 0, dialed);
    for (dials.items) |dial| a.free(dial.designator);
    dials.clearRetainingCapacity();
    try h.pumpToQuiescence(a, &hosts, &pairs, &dials);
    try std.testing.expectEqual(@as(usize, 1), recipient.parked_node_actions.count());
    try expectState(&recipient, id, .breaking);
    recipient.opts.limits.max_resolution_chain = options.limits.max_resolution_chain;

    peer.outbound_budget = budget;
    try h.pumpToQuiescence(a, &hosts, &pairs, &dials);
    try expectHeardChainBreak();
    try expectState(&recipient, id, .broken);
    try std.testing.expectEqual(@as(usize, 0), recipient.parked_node_actions.count());
    try std.testing.expect(!recipient.node.hasAction());

    try recipient.vowRelease(listen);
    try recipient.releaseCapability(promise, 1);
    try recipient.releaseCapability(listener, 1);
    try gifter.releaseCapability(Listener.kept orelse return error.NothingKept, 1);
    try gifter.vowRelease(kept_vow);
    try gifter.releaseCapability(keeper, 1);
    try gifter.releaseCapability(widget, 1);
}
