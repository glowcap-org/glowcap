const std = @import("std");
const glowcap = @import("glowcap");

pub fn example(io: std.Io, allocator: std.mem.Allocator) !void {
    // glowcap starts no Tor. Name an already-running daemon's SOCKS and control ports.
    const server = try glowcap.driver.listen(
        allocator,
        io,
        .{ .symbols = &.{.onion}, .onion = .{
            .socks = try glowcap.net.tcp.parseDesignator("127.0.0.1:9050"),
            .control = try glowcap.net.tcp.parseDesignator("127.0.0.1:9051"),
        } },
        glowcap.ocapn.model.transport.onion,
        .{ .designator = "" },
        .ephemeral,
        .{ .handshake = .{ .ms = 10_000 }, .settle = .{ .ms = 10_000 } },
    );
    defer server.deinit();

    const uri = try glowcap.ocapn.model.uri.writePeer(allocator, (try server.advertisedLocator()));
    defer allocator.free(uri);
    std.debug.print("{s}\n", .{uri}); // hand this locator to partners

    var service_key_storage: [256]u8 = undefined;
    const key_len = (try server.restorationState(&service_key_storage)) orelse
        return error.RestorationStateUnavailable;
    const service_key = service_key_storage[0..key_len];
    _ = service_key; // persist securely to restore this service

    try serve(server);
}

// From here, the CapTP workflow is transport-independent.
const Greeter = struct {
    pub fn handle(_: *Greeter, ht: *glowcap.driver.HostTurn, selector: ?[]const u8, args: glowcap.driver.Args) !glowcap.driver.Value {
        defer ht.releaseArguments(args);
        const verb = selector orelse return error.NoSuchMethod;
        if (!std.mem.eql(u8, verb, "greet")) return error.NoSuchMethod;
        if ((try args.len()) != 1) return error.BadInvocation;
        return .{ .string = try ht.turn.arena.print("Hello, {s}", .{try args.string(0)}) };
    }
};

fn serve(server: *glowcap.driver.Server) !void {
    try server.publish("greeter", Greeter, .{});
    while (true) {
        var session = try server.accept();
        defer session.deinit();
        session.serve() catch |err| std.debug.print("session failed: {t}\n", .{err});
    }
}
