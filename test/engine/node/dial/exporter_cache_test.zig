//! The Node's exporter identity cache: one row per identity a completed dial
//! cached, each session's rows evicted together and no other session's, and
//! no row for a key-named exporter whose session has not proved the key.

const std = @import("std");
const glowcap = @import("glowcap");

const engine = glowcap.ocapn.engine;
const crypto = glowcap.crypto;

const Node = engine.Node;

fn dialTo(node: *Node, locator: []const u8, route_index: usize, exporter: engine.PeerHandle) !void {
    const ticket = (try node.stageDial(locator)).pending;
    try std.testing.expectEqual(ticket, node.nextAction().?.dial.pending);
    try std.testing.expect(try node.exporterDialed(ticket, route_index, exporter));
}

test "exporter cache evicts every identity one session holds and keeps another session's" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0x41)));
    defer node.deinit();

    const key = crypto.SecretKey.fromSeed(@as([crypto.seed_bytes]u8, @splat(0x42))).publicKey().toDesignator();
    const id_locator = try allocator.print("ocapn://{s}.id?via=ocapn%3A%2F%2F{s}.iroh", .{ key[0..], key[0..] });
    defer allocator.free(id_locator);
    const first_tcp = "ocapn://127.0.0.1%3A9061.tcp";
    const second_tcp = "ocapn://127.0.0.1%3A9062.tcp";

    // One session cached under a concrete identity and a proved key identity.
    const exporter = try node.registerPeer(.{});
    node.peer(exporter).?.bindVerifiedChannelKey(crypto.PeerKey.fromDesignator(&key).?);
    try dialTo(&node, first_tcp, 0, exporter);
    try dialTo(&node, id_locator, 0, exporter);
    const other = try node.registerPeer(.{});
    try dialTo(&node, second_tcp, 0, other);
    try std.testing.expectEqual(@as(usize, 3), node.redeems.dials.exporters.count());

    node.evictExporterCache(exporter);
    try std.testing.expectEqual(@as(usize, 1), node.redeems.dials.exporters.count());
    try std.testing.expect((try node.stageDial(first_tcp)) == .pending);
    const reused = try node.stageDial(second_tcp);
    try std.testing.expect(reused == .open and reused.open == other);
    // Evicting again finds an empty chain.
    node.evictExporterCache(exporter);

    node.removePeer(other);
    try std.testing.expectEqual(@as(usize, 0), node.redeems.dials.exporters.count());
    try std.testing.expect((try node.stageDial(second_tcp)) == .pending);
}

test "exporter cache evicts a long chain whole and keeps an interleaved session's chain" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0x43)));
    defer node.deinit();

    const first = try node.registerPeer(.{});
    const second = try node.registerPeer(.{});
    const first_routes = [_][]const u8{ "ocapn://127.0.0.1%3A9071.tcp", "ocapn://127.0.0.1%3A9072.tcp", "ocapn://127.0.0.1%3A9073.tcp", "ocapn://127.0.0.1%3A9074.tcp" };
    const second_routes = [_][]const u8{ "ocapn://127.0.0.1%3A9081.tcp", "ocapn://127.0.0.1%3A9082.tcp", "ocapn://127.0.0.1%3A9083.tcp" };
    // Adopt alternately, so each session's chain threads past the other's rows.
    for (first_routes, 0..) |route, index| {
        try dialTo(&node, route, 0, first);
        if (index < second_routes.len) try dialTo(&node, second_routes[index], 0, second);
    }
    try std.testing.expectEqual(@as(usize, 7), node.redeems.dials.exporters.count());

    node.evictExporterCache(first);
    try std.testing.expectEqual(@as(usize, 3), node.redeems.dials.exporters.count());
    for (second_routes) |route| {
        const reused = try node.stageDial(route);
        try std.testing.expect(reused == .open and reused.open == second);
    }
    for (first_routes) |route| try std.testing.expect((try node.stageDial(route)) == .pending);

    node.evictExporterCache(second);
    try std.testing.expectEqual(@as(usize, 0), node.redeems.dials.exporters.count());
}

test "a key-named exporter is cached only once its session proves the key" {
    const allocator = std.testing.allocator;
    var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0x45)));
    defer node.deinit();

    const key = crypto.SecretKey.fromSeed(@as([crypto.seed_bytes]u8, @splat(0x46))).publicKey().toDesignator();
    const locator = try allocator.print("ocapn://{s}.iroh", .{key[0..]});
    defer allocator.free(locator);

    // The hints that chose this route are outside the cached identity, so a
    // session that proved nothing must not answer a later dial for the key.
    const unproved = try node.registerPeer(.{});
    try dialTo(&node, locator, 0, unproved);
    try std.testing.expectEqual(@as(usize, 0), node.redeems.dials.exporters.count());

    const proved = try node.registerPeer(.{});
    node.peer(proved).?.bindVerifiedChannelKey(crypto.PeerKey.fromDesignator(&key).?);
    try dialTo(&node, locator, 0, proved);
    const reused = try node.stageDial(locator);
    try std.testing.expect(reused == .open and reused.open == proved);
}
