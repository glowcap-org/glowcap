//! A plan that conflicts with the pending dial for its identity names that
//! dial and commits nothing. The dial stops serving the identity when it
//! succeeds, is cancelled, or exhausts its routes.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const crypto = glowcap.foundation.crypto;

const Node = engine.Node;
const harness = @import("../harness.zig");

const Ending = enum { success, cancel, exhaustion };

test "node: a conflicting plan names the dial it waits on" {
    const allocator = std.testing.allocator;
    const first_alt = try harness.peerUri(allocator, "127.0.0.1:9160");
    defer allocator.free(first_alt);
    const second_alt = try harness.peerUri(allocator, "127.0.0.1:9161");
    defer allocator.free(second_alt);
    const first_plan = try harness.peerUriWithAlternatives(allocator, "127.0.0.1:9159", first_alt);
    defer allocator.free(first_plan);
    const second_plan = try harness.peerUriWithAlternatives(allocator, "127.0.0.1:9159", second_alt);
    defer allocator.free(second_plan);
    const second = try model.uri.parsePeer(allocator, second_plan);
    defer model.freePeerLocator(allocator, second);

    for (std.enums.values(Ending)) |ending| {
        var node = Node.init(allocator, @as([crypto.seed_bytes]u8, @splat(0x51)));
        defer node.deinit();
        const ticket = (try node.stageDial(first_plan)).pending;
        try std.testing.expectEqual(ticket, node.nextAction().?.dial.pending);
        try std.testing.expect(node.dialServesIdentity(ticket));

        var prepared = try node.prepareDialLocator(second);
        defer prepared.deinit();
        try std.testing.expectEqual(ticket, prepared.view().conflict);
        try std.testing.expectError(error.ConflictingDialPlan, prepared.commit());
        try std.testing.expectEqual(@as(usize, 1), node.pendingDialCount());
        try std.testing.expect(node.nextAction() == null);
        try std.testing.expect(node.dialServesIdentity(ticket));

        switch (ending) {
            .success => try std.testing.expect(try node.exporterDialed(ticket, 0, try node.registerPeer(.{}))),
            .cancel => {
                var cancellations = node.requestDialCancellations();
                while (cancellations.next()) |_| {}
            },
            .exhaustion => {
                try std.testing.expect(try node.dialFailed(ticket, 0, .peer_unreachable, "first") == .retry);
                try std.testing.expectEqual(ticket, node.nextAction().?.dial.pending);
                try std.testing.expect(try node.dialFailed(ticket, 1, .peer_unreachable, "second") == .exhausted);
            },
        }
        try std.testing.expect(!node.dialServesIdentity(ticket));
        while (node.nextAction()) |_| {}
    }
}
