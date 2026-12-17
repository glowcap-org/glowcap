//! The `noise-tcp` netlayer end to end over real 127.0.0.1 sockets
//! (ADR-0041): a keyed `driver.listen` accepts
//! a sealed session, a client dials the listener's key designator, the
//! Noise_XK handshake completes inside the ordinary handshake pump, and both
//! legs report `authenticated_transport` with no embedder testimony anywhere.
//! The channel itself is the realizer. A fetch and a call round-trip
//! through the sealed records prove CapTP is untouched above the channel.

const std = @import("std");
const glowcap = @import("glowcap");
const support_actors = @import("../support/actors.zig");

const model = glowcap.ocapn.model;
const crypto = glowcap.crypto;
const driver = glowcap.driver;
const net = glowcap.net;

const frame_cap = 4096;

const dial_opts: driver.SessionOptions = .{
    .frame_cap = frame_cap,
    .handshake = .{ .ms = 10_000 },
    .settle = .{ .ms = 10_000 },
};

const Greeter = support_actors.StaticReplyValueActor("greet", "hello through the sealed channel");

/// Accept one partner, assert the sealed channel proved the client's durable
/// key, publish the greeter, and serve until the client leaves.
fn hostOnce(server: *driver.Server) anyerror!void {
    const session = try server.accept();
    defer session.deinit();
    const identity = try session.runtime.core.partnerIdentity(session.hs);
    try std.testing.expectEqual(driver.core.DurableProvenance.authenticated_transport, identity.provenance);
    _ = try session.publish("greeter", Greeter, .{});
    try session.serve();
}

test "noise-tcp: a sealed session opens over loopback and both legs hold the channel proof" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const server_secret = try driver.drawSessionSecret(io);
    var server = try driver.listen(
        allocator,
        io,
        .{ .symbols = &.{.noise_tcp} },
        model.transport.noise_tcp,
        .{ .designator = "127.0.0.1:0" },
        .{ .keyed = server_secret },
        dial_opts,
    );
    defer server.deinit();

    // The dial locator, copied off the advertised one before the accept task
    // starts: the key designator says who, the hint says where.
    const advertised = try server.advertisedLocator();
    var designator_buf: [crypto.HybridPeerKey.designator_len]u8 = undefined;
    @memcpy(designator_buf[0..advertised.designator.len], advertised.designator);
    const designator = designator_buf[0..advertised.designator.len];
    var hint_buf: [64]u8 = undefined;
    const advertised_hint = net.netlayer.directAddrHint(advertised.hints) orelse return error.MissingBoundAddress;
    @memcpy(hint_buf[0..advertised_hint.len], advertised_hint);
    const hint = hint_buf[0..advertised_hint.len];
    try std.testing.expectEqual(designator_buf.len, designator.len);
    try std.testing.expectStringStartsWith(designator, &server_secret.publicKey().toDesignator());

    var host_future = try io.concurrent(hostOnce, .{server});
    const client_result = clientAsserts(allocator, io, designator, hint);
    const host_result = host_future.await(io);
    try client_result;
    try host_result;
}

fn clientAsserts(allocator: std.mem.Allocator, io: std.Io, designator: []const u8, hint: []const u8) !void {
    var entries: [1]model.HintEntry = undefined;
    const locator: model.PeerLocator = .{
        .transport = model.transport.noise_tcp,
        .designator = designator,
        .hints = model.Hints.forDirectAddresses(hint, &entries),
    };
    const client = try driver.connect(allocator, io, .{ .symbols = &.{.noise_tcp} }, locator, .ephemeral, dial_opts);
    defer client.deinit();

    // The dialing leg's proof comes from its own completed handshake.
    const identity = try client.runtime.core.partnerIdentity(client.hs);
    try std.testing.expectEqual(driver.core.DurableProvenance.authenticated_transport, identity.provenance);
    try std.testing.expect(identity.durableIdentityAuthenticated());

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const greeter = try client.fetch("greeter");
    const settled = try client.call(greeter, "greet", &.{}, arena.allocator());
    try std.testing.expect(settled == .fulfilled and settled.fulfilled == .string);
    try std.testing.expectEqualStrings("hello through the sealed channel", settled.fulfilled.string);
}
