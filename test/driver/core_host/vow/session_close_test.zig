//! A session's close retires the vow rows it holds and no other session's:
//! resolver rows owing it a deferred answer, and rows it owns, pending and
//! settled. The forwarded wire answer closed from each end is in
//! `foreign_forward_test.zig`.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../../support/core_host.zig");

const model = glowcap.ocapn.model;
const actors = glowcap.actors;
const driver = glowcap.driver;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;

const harness = @import("../harness.zig");
const frame_cap = harness.frame_cap;
const ParkedDial = harness.ParkedDial;
const Pair = harness.Pair;
const CapturedRef = harness.CapturedRef;
const openPair = harness.openPair;
const pumpToQuiescence = harness.pumpToQuiescence;

/// Defers every `work` call onto a resolver row of its session.
const Deferring = struct {
    host: *Host,
    session: *HostSession,

    pub fn handle(self: *Deferring, turn: *actors.Turn, msg: actors.Delivery) !model.Argument {
        if (!msg.is("work")) return error.NoSuchMethod;
        _ = try self.host.deferTurn(self.session, turn);
        return .{ .void = {} };
    }
};

/// What one session leaves on the server: `deferred` resolver rows owing the
/// client an answer, `pending` sends into the client's own deferring worker,
/// and one settled fetch the server never released.
const Load = struct { deferred: usize, pending: usize };

fn load(allocator: std.mem.Allocator, hosts: []const *Host, pair: Pair, dials: *std.ArrayList(ParkedDial), counts: Load) !void {
    _ = try pair.b.served.publish(&pair.bh.vat, "worker", Deferring, .{ .host = pair.bh, .session = pair.b });
    _ = try pair.a.served.publish(&pair.ah.vat, "worker", Deferring, .{ .host = pair.ah, .session = pair.a });
    var server_worker = CapturedRef{};
    try pair.ah.vowOn(try pair.ah.fetch(pair.a, "worker"), .{ .ctx = &server_worker, .func = CapturedRef.record });
    var client_worker = CapturedRef{};
    try pair.bh.vowOn(try pair.bh.fetch(pair.b, "worker"), .{ .ctx = &client_worker, .func = CapturedRef.record });
    try pumpToQuiescence(allocator, hosts, &.{pair}, dials);
    for (0..counts.deferred) |_| {
        _ = try pair.ah.send(pair.a, try server_worker.require(), .{ .verb = "work" });
        try pumpToQuiescence(allocator, hosts, &.{pair}, dials);
    }
    for (0..counts.pending) |_| {
        _ = try pair.bh.send(pair.b, try client_worker.require(), .{ .verb = "work" });
        try pumpToQuiescence(allocator, hosts, &.{pair}, dials);
    }
    _ = try pair.bh.fetch(pair.b, "worker");
    try pumpToQuiescence(allocator, hosts, &.{pair}, dials);
}

test "a session's close retires its own resolver, pending, and settled vow rows and leaves another session's" {
    const allocator = std.testing.allocator;
    var server = test_host.init(allocator, @as([32]u8, @splat(0x3a)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var closing = test_host.init(allocator, @as([32]u8, @splat(0x3b)), Host.Options.init(.unchecked, frame_cap));
    defer closing.deinit();
    var staying = test_host.init(allocator, @as([32]u8, @splat(0x3c)), Host.Options.init(.unchecked, frame_cap));
    defer staying.deinit();
    const hosts = [_]*Host{ &server, &closing, &staying };
    var dials: std.ArrayList(ParkedDial) = .empty;
    defer harness.deinitParked(allocator, &dials);

    const closed = try openPair(allocator, &closing, &server, "127.0.0.1:7831", &dials);
    const kept = try openPair(allocator, &staying, &server, "127.0.0.1:7832", &dials);
    // More rows than one pass of 64 reads, in each kind.
    try load(allocator, &hosts, closed, &dials, .{ .deferred = 70, .pending = 66 });
    try load(allocator, &hosts, kept, &dials, .{ .deferred = 3, .pending = 2 });
    try std.testing.expectEqual(@as(usize, 73), server.resolver_index.count());
    try std.testing.expectEqual(@as(usize, 73 + 68), server.pendingVowCount());
    try std.testing.expectEqual(@as(usize, 73 + 70), server.vows.count());

    try server.releaseSession(closed.b);
    try std.testing.expectEqual(@as(usize, 3), server.resolver_index.count());
    try std.testing.expectEqual(@as(usize, 3 + 2), server.pendingVowCount());
    try std.testing.expectEqual(@as(usize, 3 + 3), server.vows.count());
    try std.testing.expectEqual(@as(usize, 3 + 2), kept.b.pendingOperations());

    try server.releaseSession(kept.b);
    try std.testing.expectEqual(@as(usize, 0), server.resolver_index.count());
    try std.testing.expectEqual(@as(usize, 0), server.pendingVowCount());
    try std.testing.expectEqual(@as(usize, 0), server.vows.count());
    try closing.releaseSession(closed.a);
    try staying.releaseSession(kept.a);
}
