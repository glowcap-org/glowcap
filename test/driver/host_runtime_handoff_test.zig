//! The front-door handoff proof (ADR-0018): a three-party give settles as a
//! live, callable capability *inside* the recipient's blocking `call`, with no
//! redeem verb in sight, the contract every binding's `Session` carries,
//! proven here for the owning Zig tier.
//!
//! Three hosts on TCP loopback. The exporter publishes `treasure`. The gifter
//! holds one `driver.HostRuntime` with two sessions, a dialed session to the
//! exporter (where it fetched the treasure) and an accepted session from the
//! recipient, and its introducer actor replies with the fetched capability,
//! which the host core turns into a signed give because the capability's home
//! is the *other* session. The recipient's `call` hears the give, and its own
//! pump answers the redeem: dials the exporter, withdraws, and settles the
//! call with the live capability. One extra `call` on that capability
//! proves it really reaches the exporter's actor.
//!
//! The gifter's single serve loop is also the multiplex proof: it serves the
//! recipient's fetch and the exporter session's deposit traffic from one
//! blocking wait spanning both wires.
//!
//! If the pump's redeem answer is sabotaged (`answerDial` reporting
//! `dialFailed` unconditionally), the introduce call settles broken and this
//! test fails. A green run therefore proves the redeem path executed, not
//! merely that nothing crashed.

const std = @import("std");
const wait = @import("../support/wait.zig");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;
const net = glowcap.net;
const tcp = net.tcp;

const frame_cap = 8192;

const opts: driver.SessionOptions = .{
    .frame_cap = frame_cap,
    .handshake = .{ .ms = 10_000 },
    .settle = .{ .ms = 10_000 },
};

const fixtures = @import("host_runtime_multiplexed/residents.zig");
const Introducer = fixtures.Introducer;
const exporterServe = fixtures.exporterServe;

test "HostRuntime refuses zero frame, wire, pending-open, and redeem-dial bounds" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try std.testing.expectError(
        driver.Error.InvalidBufferConfiguration,
        driver.HostRuntime.init(allocator, io, .{}, .ephemeral, .{
            .frame_cap = 0,
            .handshake = .{ .ms = 1 },
            .settle = .{ .ms = 1 },
        }),
    );
    try std.testing.expectError(
        driver.Error.InvalidBufferConfiguration,
        driver.HostRuntime.init(allocator, io, .{}, .ephemeral, .{
            .wire_buffer_bytes = 0,
            .handshake = .{ .ms = 1 },
            .settle = .{ .ms = 1 },
        }),
    );
    try std.testing.expectError(
        driver.Error.InvalidBufferConfiguration,
        driver.HostRuntime.init(allocator, io, .{}, .ephemeral, .{
            .max_pending_opens = 0,
            .handshake = .{ .ms = 1 },
            .settle = .{ .ms = 1 },
        }),
    );
    try std.testing.expectError(
        driver.Error.InvalidBufferConfiguration,
        driver.HostRuntime.init(allocator, io, .{}, .ephemeral, .{
            .max_pending_redeem_dials = 0,
            .handshake = .{ .ms = 1 },
            .settle = .{ .ms = 1 },
        }),
    );
    try std.testing.expectError(
        driver.Error.InvalidBufferConfiguration,
        driver.HostRuntime.init(allocator, io, .{}, .ephemeral, .{
            .max_pending_opens = 4,
            .max_pending_redeem_dials = 5,
            .handshake = .{ .ms = 1 },
            .settle = .{ .ms = 1 },
        }),
    );
}

/// The gifter on its own thread, over a Server the test thread built: its
/// runtime dials the exporter and fetches the treasure, accepts the
/// recipient, publishes the introducer around the fetched capability, and
/// serves both wires until the latch drops.
fn gifterServe(
    gifter: *driver.Server,
    exporter_transport: []const u8,
    exporter_designator: []const u8,
    exporter_hint: []const u8,
    done: *std.atomic.Value(bool),
) anyerror!void {
    var hint_entry: [1]model.HintEntry = undefined;
    const treasure_session = try gifter.runtime.connectLocator(.{
        .transport = exporter_transport,
        .designator = exporter_designator,
        .hints = model.Hints.forDirectAddresses(exporter_hint, &hint_entry),
    }, .inherit);
    const treasure_view = try driver.Session.adopt(gifter.runtime, treasure_session);
    defer treasure_view.deinit();
    const treasure = try treasure_view.fetch("treasure");

    if (!try wait.acceptableUnlessStopped(gifter, done)) return;
    const view = try gifter.accept();
    defer view.deinit();
    _ = try view.publish("introducer", Introducer, .{ .treasure = treasure });
    while (!done.load(.acquire)) {
        _ = view.stepReadable(20) catch |err| switch (err) {
            error.ConnectionClosed, error.ProtocolAbort => break,
            else => |e| return e,
        };
    }
}

/// The listen half's redeem: a plain `driver.Server` accepts the recipient and
/// its accepted Session calls out to a capability living on a third peer, so the
/// *server's* host must dial and redeem. Before the server's host carried its
/// own dial table this settled broken, which is the asymmetry with every
/// binding that ADR-0018 exists to remove.
fn serverSideRedeem(
    allocator: std.mem.Allocator,
    server: *driver.Server,
    exporter_designator: []const u8,
    done: *std.atomic.Value(bool),
) anyerror!void {
    defer done.store(true, .release);
    if (!try wait.acceptableUnlessStopped(server, done)) return;
    const accepted = try server.accept();
    defer accepted.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    // The accepted Session fetches the introducer *from its partner* and calls
    // it; the reply is a give naming the exporter, and this host, built by
    // `driver.listen`, not by hand, dials and redeems inside the call.
    const introducer = try accepted.fetch("introducer");
    const introduced = try accepted.call(introducer, "introduce", &.{}, arena_state.allocator());
    if (introduced == .broken) std.debug.print("server-side redeem broke: {s}\n", .{introduced.broken.detail});
    try std.testing.expect(introduced == .fulfilled);
    try std.testing.expect(introduced.fulfilled == .capability);

    const greeted = try accepted.call(introduced.fulfilled.capability, "greet", &.{}, arena_state.allocator());
    try std.testing.expect(greeted == .fulfilled and greeted.fulfilled == .string);
    try std.testing.expectEqualStrings("hello from the exporter", greeted.fulfilled.string);
    _ = exporter_designator;
}

test "HostRuntime reads thread ids, so a claimed Host refuses another thread" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var runtime = try driver.HostRuntime.init(allocator, threaded.io(), .{}, .ephemeral, .{
        .handshake = .{ .ms = 1 },
        .settle = .{ .ms = 1 },
    });
    defer runtime.deinit();
    try runtime.core.claimOwner();

    // Without the runtime's reader every thread reads as unknown, so the
    // foreign mutation would pass and change the owner's configuration.
    const Foreign = struct {
        fn run(core: *driver.core.Host, refused: *bool) void {
            refused.* = if (core.setReleaseOnDrop(true)) |_| false else |err| err == error.WrongThread;
        }
    };
    var refused = false;
    const thread = try std.Thread.spawn(.{}, Foreign.run, .{ runtime.core, &refused });
    thread.join();
    try std.testing.expect(refused);
}

test "front door handoff: a give settles live inside call, and the redeemed capability answers (ADR-0018)" {
    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var done = std.atomic.Value(bool).init(false);

    // Exporter: a plain owning Server on its own thread.
    var exporter = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
    defer exporter.deinit();
    var exporter_addr_buf: [64]u8 = undefined;
    const exporter_designator = try allocator.dupe(u8, try exporter.localDesignator(&exporter_addr_buf));
    defer allocator.free(exporter_designator);

    // The gifter's Server is bound here so the recipient can learn its
    // address; its runtime is driven entirely on the gifter's thread.
    var gifter = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
    defer gifter.deinit();
    const gifter_locator = try model.clonePeerLocator(allocator, try gifter.advertisedLocator());
    defer model.freePeerLocator(allocator, gifter_locator);

    var exporter_joined = false;
    var exporter_future = try io.concurrent(exporterServe, .{ exporter, &done });
    errdefer if (!exporter_joined) {
        done.store(true, .release);
        wait.joinedUnwinding("exporter", exporter_future.await(io));
    };
    var gifter_joined = false;
    var gifter_future = try io.concurrent(gifterServe, .{ gifter, model.transport.tcp, exporter_designator, "", &done });
    errdefer if (!gifter_joined) {
        done.store(true, .release);
        wait.joinedUnwinding("gifter", gifter_future.await(io));
    };

    // The recipient: an ordinary one-call connect to the gifter. The call's
    // reply is a give; the settle wait answers the redeem dial to the
    // exporter and hands back the live capability.
    const recipient = try driver.connect(allocator, io, .{ .symbols = &.{.tcp} }, .{
        .transport = model.transport.tcp,
        .designator = gifter_locator.designator,
        .hints = model.Hints.emptyFalse(),
    }, .ephemeral, opts);
    defer recipient.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const introducer = try recipient.fetch("introducer");
    const introduced = try recipient.call(introducer, "introduce", &.{}, arena);
    if (introduced == .broken) std.debug.print("introduce broke: {s}\n", .{introduced.broken.detail});
    try std.testing.expect(introduced == .fulfilled);
    try std.testing.expect(introduced.fulfilled == .capability);
    const redeemed = introduced.fulfilled.capability;

    // The redeemed capability answers: this call routes over the exporter
    // session the recipient's own pump dialed during the wait above.
    const greeted = try recipient.call(redeemed, "greet", &.{}, arena);
    try std.testing.expect(greeted == .fulfilled and greeted.fulfilled == .string);
    try std.testing.expectEqualStrings("hello from the exporter", greeted.fulfilled.string);

    // A serving loop that failed fails the test, whatever the client saw.
    done.store(true, .release);
    gifter_joined = true;
    exporter_joined = true;
    const gifter_served = gifter_future.await(io);
    const exporter_served = exporter_future.await(io);
    try gifter_served;
    try exporter_served;
}

test "front door handoff over clear-keyed-tcp: the give's hint survives the redeem dial (ADR-0018)" {
    // The tcp test above cannot see the redeem dial's `direct-addresses`
    // hint, because address transports ignore it. Clear-keyed-tcp cannot dial
    // without it: the exporter's signed hello names its key as designator and
    // its bound `host:port` as the hint, the give carries both, and the
    // recipient's pump must hand both to the netlayer. This is the wire the
    // hint-dropping regression broke.
    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const crypto = glowcap.crypto;
    const exporter_secret = crypto.SecretKey.fromSeed(@as([crypto.seed_bytes]u8, @splat(0x5b)));
    var done = std.atomic.Value(bool).init(false);

    // Exporter: an owning Server on clear-keyed-tcp, signing with the key its
    // designator is. `Server.accept` advertises the bound address through the
    // listener's hint, and the give must carry that hint.
    var exporter = try driver.listen(allocator, io, .{ .symbols = &.{.clear_keyed_tcp} }, model.transport.clear_keyed_tcp, .{ .designator = "127.0.0.1:0" }, .{ .keyed = exporter_secret }, opts);
    defer exporter.deinit();
    var exporter_key_buf: [128]u8 = undefined;
    const exporter_designator = try allocator.dupe(u8, try exporter.localDesignator(&exporter_key_buf));
    defer allocator.free(exporter_designator);
    const exporter_hint = try allocator.dupe(u8, net.netlayer.directAddrHint((try exporter.advertisedLocator()).hints) orelse return error.MissingDirectAddresses);
    defer allocator.free(exporter_hint);
    try std.testing.expect(exporter_hint.len > 0);

    var gifter = try driver.listen(allocator, io, .{ .symbols = &.{ .tcp, .clear_keyed_tcp } }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
    defer gifter.deinit();
    const gifter_locator = try model.clonePeerLocator(allocator, try gifter.advertisedLocator());
    defer model.freePeerLocator(allocator, gifter_locator);

    var exporter_joined = false;
    var exporter_future = try io.concurrent(exporterServe, .{ exporter, &done });
    errdefer if (!exporter_joined) {
        done.store(true, .release);
        wait.joinedUnwinding("exporter", exporter_future.await(io));
    };
    var gifter_joined = false;
    var gifter_future = try io.concurrent(gifterServe, .{ gifter, model.transport.clear_keyed_tcp, exporter_designator, exporter_hint, &done });
    errdefer if (!gifter_joined) {
        done.store(true, .release);
        wait.joinedUnwinding("gifter", gifter_future.await(io));
    };

    const recipient = try driver.connect(allocator, io, .{ .symbols = &.{ .tcp, .clear_keyed_tcp } }, .{
        .transport = model.transport.tcp,
        .designator = gifter_locator.designator,
        .hints = model.Hints.emptyFalse(),
    }, .ephemeral, opts);
    defer recipient.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const introducer = try recipient.fetch("introducer");
    const introduced = try recipient.call(introducer, "introduce", &.{}, arena);
    if (introduced == .broken) std.debug.print("keyed introduce broke: {s}\n", .{introduced.broken.detail});
    try std.testing.expect(introduced == .fulfilled);
    try std.testing.expect(introduced.fulfilled == .capability);
    const redeemed = introduced.fulfilled.capability;

    const greeted = try recipient.call(redeemed, "greet", &.{}, arena);
    try std.testing.expect(greeted == .fulfilled and greeted.fulfilled == .string);
    try std.testing.expectEqualStrings("hello from the exporter", greeted.fulfilled.string);

    // A serving loop that failed fails the test, whatever the client saw.
    done.store(true, .release);
    gifter_joined = true;
    exporter_joined = true;
    const gifter_served = gifter_future.await(io);
    const exporter_served = exporter_future.await(io);
    try gifter_served;
    try exporter_served;
}

test "driver Server can replace listener-derived reachability with deployment routing" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const secret = glowcap.crypto.SecretKey.fromSeed(@as([glowcap.crypto.seed_bytes]u8, @splat(0x6b)));
    var server = try driver.listen(
        allocator,
        io,
        .{ .symbols = &.{.clear_keyed_tcp} },
        model.transport.clear_keyed_tcp,
        .{ .designator = "127.0.0.1:0" },
        .{ .keyed = secret },
        opts,
    );
    defer server.deinit();

    var designator_buf: [128]u8 = undefined;
    const designator = try server.localDesignator(&designator_buf);
    var hints: [1]model.HintEntry = undefined;
    try server.setAdvertisedLocator(.{
        .transport = net.tcp.clear_keyed.transport_name,
        .designator = designator,
        .hints = model.Hints.forDirectAddresses("192.0.2.18:443", &hints),
    });

    const advertised = try server.advertisedLocator();
    try std.testing.expectEqualStrings(designator, advertised.designator);
    try std.testing.expectEqualStrings("192.0.2.18:443", advertised.hints.entries[0].value.string);
    try std.testing.expectError(error.InvalidAddress, server.setAdvertisedLocator(.{
        .transport = net.tcp.clear_keyed.transport_name,
        .designator = designator,
        .hints = model.Hints.forDirectAddresses("proxy.example:443", &hints),
    }));
    try std.testing.expectEqualStrings("192.0.2.18:443", (try server.advertisedLocator()).hints.entries[0].value.string);
    try std.testing.expectError(error.InvalidAddress, server.setAdvertisedLocator(.{
        .transport = model.transport.tcp,
        .designator = "proxy.example:443",
        .hints = model.Hints.emptyFalse(),
    }));
}

test "front door handoff: a listening server redeems too, so both halves match every binding (ADR-0018)" {
    // The connect half's proof is above. This is the accept half: the party
    // that *listens* receives an introduction and redeems it, which requires
    // its host to hold a dial table of its own. `driver.listen` gives it one.
    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var done = std.atomic.Value(bool).init(false);

    var exporter = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
    defer exporter.deinit();
    var exporter_addr_buf: [64]u8 = undefined;
    const exporter_designator = try allocator.dupe(u8, try exporter.localDesignator(&exporter_addr_buf));
    defer allocator.free(exporter_designator);

    const transports: driver.Transports = .{ .symbols = &.{.tcp} };

    // The party under test: an ordinary `driver.listen` server.
    var redeemer = try driver.listen(allocator, io, .{ .symbols = &.{.tcp} }, model.transport.tcp, .{ .designator = "127.0.0.1:0" }, .ephemeral, opts);
    defer redeemer.deinit();
    var redeemer_addr_buf: [64]u8 = undefined;
    const redeemer_designator = try allocator.dupe(u8, try redeemer.localDesignator(&redeemer_addr_buf));
    defer allocator.free(redeemer_designator);

    var exporter_joined = false;
    var exporter_future = try io.concurrent(exporterServe, .{ exporter, &done });
    errdefer if (!exporter_joined) {
        done.store(true, .release);
        wait.joinedUnwinding("exporter", exporter_future.await(io));
    };
    var redeem_joined = false;
    var redeem_future = try io.concurrent(serverSideRedeem, .{ allocator, redeemer, exporter_designator, &done });
    errdefer if (!redeem_joined) {
        done.store(true, .release);
        wait.joinedUnwinding("redeem", redeem_future.await(io));
    };

    // The gifter dials both peers, so the party under test is the accepting
    // half, and publishes the introducer on the session it dialed to it.
    try dialingGifter(allocator, io, transports, exporter_designator, redeemer_designator, &done);
    redeem_joined = true;
    const redeem_served = redeem_future.await(io);
    done.store(true, .release);
    exporter_joined = true;
    const exporter_served = exporter_future.await(io);
    try redeem_served;
    try exporter_served;
}

/// A gifter that *dials* both parties: it fetches the treasure from the
/// exporter and publishes an introducer on the session it dialed to the
/// redeeming server, so the redeemer meets the give as the accepting half.
fn dialingGifter(
    allocator: std.mem.Allocator,
    io: std.Io,
    transports: driver.Transports,
    exporter_designator: []const u8,
    redeemer_designator: []const u8,
    done: *std.atomic.Value(bool),
) anyerror!void {
    var runtime = try driver.HostRuntime.init(allocator, io, transports, .ephemeral, opts);
    defer runtime.deinit();

    const treasure_session = try runtime.connectLocator(.{
        .transport = model.transport.tcp,
        .designator = exporter_designator,
        .hints = model.Hints.emptyFalse(),
    }, .inherit);
    const treasure_view = try driver.Session.adopt(&runtime, treasure_session);
    defer treasure_view.deinit();
    const treasure = try treasure_view.fetch("treasure");

    const to_redeemer = try runtime.connectLocator(.{
        .transport = model.transport.tcp,
        .designator = redeemer_designator,
        .hints = model.Hints.emptyFalse(),
    }, .inherit);
    const redeemer_view = try driver.Session.adopt(&runtime, to_redeemer);
    defer redeemer_view.deinit();
    _ = try redeemer_view.publish("introducer", Introducer, .{ .treasure = treasure });

    while (!done.load(.acquire)) {
        _ = redeemer_view.stepReadable(20) catch |err| switch (err) {
            error.ConnectionClosed, error.ProtocolAbort => break,
            else => |e| return e,
        };
    }
}
