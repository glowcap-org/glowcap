//! 01: Connect, listen, fetch, call, and serve over encrypted TCP.
//!
//! One thread hosts a greeter. Another dials it, fetches that greeter by the
//! name the host published, and calls `greet`. Both sides use `driver.Session`
//! over Noise-sealed TCP. The client dials the listener's key, so the channel
//! proves which peer answered. Any client that connects can fetch "greeter"
//! because the example publishes it under that predictable name.
//!
//! This is the application surface. Chapter 02 adds a third peer and a
//! three-party introduction. Later chapters open the layers underneath.
//!
//! Run: `zig build quick-start` (it also runs under `zig build check`).

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;
const model = glowcap.ocapn.model;

/// The published actor: answers `greet(name)` with a greeting built in the
/// turn's arena, which outlives the reply encode and nothing more.
const Greeter = struct {
    pub fn handle(_: *Greeter, ht: *driver.HostTurn, selector: ?[]const u8, args: driver.Args) !driver.Value {
        defer ht.releaseArguments(args);
        const verb = selector orelse return error.NoSuchMethod;
        if (!std.mem.eql(u8, verb, "greet")) return error.NoSuchMethod;
        if ((try args.len()) != 1) return error.BadInvocation;
        return .{ .string = try ht.turn.arena.print("Hello, {s}", .{try args.string(0)}) };
    }
};

/// The hosting half: publish the greeter on the server before accept, so a
/// partner that fetches as soon as the session opens cannot miss it. Then
/// accept (the Noise and CapTP handshakes complete inside) and serve until they leave.
fn host(server: *driver.Server) !void {
    try server.publish("greeter", Greeter, .{});
    // If the client fails before connecting, the host still has to finish.
    if (!try server.waitAcceptable(driver.default_handshake_timeout_ms))
        return error.AcceptTimedOut;
    var session = try server.accept();
    defer session.deinit();
    try session.serve();
}

fn client(io: std.Io, allocator: std.mem.Allocator, partner: glowcap.ocapn.model.PeerLocator) !void {
    const session = try glowcap.driver.connect(
        allocator,
        io,
        .{ .symbols = &.{.noise_tcp} },
        partner,
        .ephemeral,
        .{
            .handshake = glowcap.driver.default_handshake_budget,
            .settle = glowcap.driver.default_settle_budget,
        },
    );
    defer session.deinit();

    const greeter = try session.fetch("greeter");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const settled = try session.call(greeter, "greet", &.{.{ .string = "world" }}, arena.allocator());
    const reply = switch (settled) {
        .fulfilled => |value| value,
        .broken => return error.GreeterRefused,
    };
    if (reply != .string or !std.mem.eql(u8, reply.string, "Hello, world"))
        return error.UnexpectedReply;
    std.debug.print("{s}\n", .{reply.string});
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // The listener's name is its key. Its direct-address hint carries the
    // bound socket, with port 0 letting the OS choose an available port.
    const secret = try driver.drawSessionSecret(io);
    var server = try driver.listen(allocator, io, .{ .symbols = &.{.noise_tcp} }, model.transport.noise_tcp, .{ .designator = "127.0.0.1:0" }, .{ .keyed = secret }, .{
        .handshake = driver.default_handshake_budget,
        .settle = driver.default_settle_budget,
    });
    defer server.deinit();

    // Own the advertised route before the server starts on another thread.
    const partner = try model.clonePeerLocator(allocator, try server.advertisedLocator());
    defer model.freePeerLocator(allocator, partner);

    var hosting = try io.concurrent(host, .{server});

    // Join the host before releasing the listener, even if the call fails.
    const result = client(io, allocator, partner);
    const served = hosting.await(io);
    try result;
    try served;
    std.debug.print("01: greeter fetched by name and called over an authenticated, encrypted OCapN session\n", .{});
}
