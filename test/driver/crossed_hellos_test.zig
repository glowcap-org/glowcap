//! Crossed-hellos collision tiebreak (ADR-0012): when two peers dial each other
//! at once, each ends up with both an outbound and an inbound session to the same
//! partner, and the registry must steer both sides onto the *same* surviving
//! session with no coordination beyond a local comparison. The rule is the byte
//! order of the two Public Identifiers: the side whose identifier is not lower
//! aborts its inbound. The strictly lower-keyed side aborts its outbound. These
//! scenarios run the registry's verdict from both seats. The condemnation the
//! verdict drives (the losing connection's typed abort) is pinned by the core
//! host scenarios and the wire-level three-party test.

const std = @import("std");
const glowcap = @import("glowcap");

const foundation = glowcap.foundation;
const CrossedHellos = glowcap.driver.core.CrossedHellos;

test "a crossed hello identifies the outbound attempt it compared" {
    const allocator = std.testing.allocator;
    var registry = CrossedHellos{};
    defer registry.deinit(allocator);
    const dst = target("tcp", "shared");
    try registry.reserveOutbound(allocator);
    registry.registerOutbound(dst, pid(2), .from(99));
    try registry.reserveOutbound(allocator);
    registry.registerOutbound(dst, pid(8), .from(8));
    const verdict = registry.checkInbound(dst, pid(5)) orelse return error.MissingVerdict;
    try std.testing.expect(!verdict.abort_inbound);
    try std.testing.expectEqual(@TypeOf(verdict.outbound).from(99), verdict.outbound);
}
const DialTarget = glowcap.driver.core.DialTarget;

fn target(transport: []const u8, designator: []const u8) DialTarget {
    return .{ .transport = transport, .designator = designator };
}

fn pid(first: u8) foundation.PeerId {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = first;
    return foundation.PeerId.fromBytes(bytes);
}

test "crossed hellos settle on the higher identifier's outbound and abort inbound on a tie" {
    const allocator = std.testing.allocator;
    const destination = target("tcp", "ocapn://partner.example");
    // A common prefix drives the comparison all the way to the final byte.
    var bytes: [32]u8 = @splat(3);
    const lower = foundation.PeerId.fromBytes(bytes);
    bytes[bytes.len - 1] = 9;
    const higher = foundation.PeerId.fromBytes(bytes);

    var first = CrossedHellos{};
    defer first.deinit(allocator);
    try first.reserveOutbound(allocator);
    first.registerOutbound(destination, lower, .from(1));

    var second = CrossedHellos{};
    defer second.deinit(allocator);
    try second.reserveOutbound(allocator);
    second.registerOutbound(destination, higher, .from(2));

    const first_verdict = first.checkInbound(destination, higher) orelse return error.ExpectedCollision;
    try std.testing.expect(!first_verdict.abort_inbound);
    const second_verdict = second.checkInbound(destination, lower) orelse return error.ExpectedCollision;
    try std.testing.expect(second_verdict.abort_inbound);
    const tie = second.checkInbound(destination, higher) orelse return error.ExpectedCollision;
    try std.testing.expect(tie.abort_inbound);

    // An earlier byte outweighs the opposing final byte.
    bytes[0] = 4;
    bytes[bytes.len - 1] = 0;
    const earlier = second.checkInbound(destination, foundation.PeerId.fromBytes(bytes)) orelse return error.ExpectedCollision;
    try std.testing.expect(!earlier.abort_inbound);
}

test "crossed hellos: an inbound from an un-dialed partner is no collision" {
    const allocator = std.testing.allocator;

    var registry = CrossedHellos{};
    defer registry.deinit(allocator);

    try registry.reserveOutbound(allocator);
    registry.registerOutbound(target("tcp", "ocapn://peer-a.example"), pid(5), .from(5));

    // No outbound to peer-b is in flight, so the inbound crosses nothing.
    try std.testing.expectEqual(
        @as(?CrossedHellos.Verdict, null),
        registry.checkInbound(target("tcp", "ocapn://peer-b.example"), pid(1)),
    );
}

test "crossed hellos: unregister drops the tracked outbound" {
    const allocator = std.testing.allocator;
    const designator = "ocapn://partner.example";

    var registry = CrossedHellos{};
    defer registry.deinit(allocator);

    try registry.reserveOutbound(allocator);
    registry.registerOutbound(target("tcp", designator), pid(2), .from(2));
    registry.unregister(.from(2));

    // Once the outbound is unregistered the inbound finds nothing to cross with.
    try std.testing.expectEqual(
        @as(?CrossedHellos.Verdict, null),
        registry.checkInbound(target("tcp", designator), pid(1)),
    );
}

test "crossed hellos: unregister removes exactly one row, not every dial to the partner" {
    const allocator = std.testing.allocator;
    const designator = "ocapn://partner.example";

    var registry = CrossedHellos{};
    defer registry.deinit(allocator);

    // Two concurrent dials to the same partner: tearing one down must leave
    // the sibling dial's row, and the sibling's row in particular, since each
    // row borrows its own session's bytes.
    try registry.reserveOutbound(allocator);
    registry.registerOutbound(target("tcp", designator), pid(2), .from(2));
    try registry.reserveOutbound(allocator);
    registry.registerOutbound(target("tcp", designator), pid(8), .from(8));
    registry.unregister(.from(2));

    // Only the dial keyed 8 remains, so an inbound keyed 5 loses to it.
    const verdict = registry.checkInbound(target("tcp", designator), pid(5)) orelse
        return error.SiblingRowDropped;
    try std.testing.expect(verdict.abort_inbound);
}

test "crossed hellos: equal designators on different transports do not collide" {
    const allocator = std.testing.allocator;
    const designator = "same-target";

    var registry = CrossedHellos{};
    defer registry.deinit(allocator);

    try registry.reserveOutbound(allocator);
    registry.registerOutbound(target("iroh", designator), pid(9), .from(9));
    try std.testing.expectEqual(
        @as(?CrossedHellos.Verdict, null),
        registry.checkInbound(target("webrtc", designator), pid(1)),
    );
    try std.testing.expect(registry.checkInbound(target("iroh", designator), pid(1)) != null);
}
