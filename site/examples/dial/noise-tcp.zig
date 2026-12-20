const std = @import("std");
const glowcap = @import("glowcap");

pub fn example(io: std.Io, allocator: std.mem.Allocator) !void {
    // Same TCP sockets as cleartext keyed dialing; Noise_XK seals the CapTP stream.
    // The designator is the peer's sealed name; the hint is where to dial.
    var hint_storage: [1]glowcap.ocapn.model.HintEntry = undefined;
    const peer_key = "<128 lowercase hex characters from the server>";
    const partner = glowcap.net.tcp.noise.locator(
        peer_key,
        "127.0.0.1:9099",
        &hint_storage,
    );

    const session = try glowcap.driver.connect(
        allocator,
        io,
        .{ .symbols = &.{.noise_tcp} },
        partner,
        .ephemeral,
        .{ .handshake = .{ .ms = 10_000 }, .settle = .{ .ms = 10_000 } },
    );
    // From here, the CapTP workflow is transport-independent.
    defer session.deinit();

    const greeter = try session.fetch("greeter"); // a capability this peer published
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
