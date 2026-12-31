//! A sealed session under the Host's memory limit. What a record is shows
//! only once it is opened, so a held session keeps one opened record and
//! takes no later read.

const std = @import("std");
const glowcap = @import("glowcap");
const harness = @import("harness.zig");
const fixture = @import("memory_limit_fixture.zig");
const sealed_pair = @import("../../support/sealed_pair.zig");

const Host = glowcap.driver.core.Host;
const pressure = glowcap.foundation.pressure;
const frame_cap = harness.frame_cap;
const band = fixture.band;
const roomy = fixture.roomy;
const refusingFrom = fixture.refusingFrom;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

test "a sealed session held at the soft limit keeps one record and takes nothing behind it" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xb1);
    const seed_b: [32]u8 = @splat(0xb2);
    var limit = try pressure.Allocator.init(allocator, roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xb3, Host.Options.init(.unchecked, frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xb4), Host.Options.init(.unchecked, frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);
        const channel = pair.b.sealed.?;

        // Two calls, each its own sealed record.
        var records: [2]std.ArrayList(u8) = .{ .empty, .empty };
        defer for (&records) |*record| record.deinit(allocator);
        for (&records) |*record| {
            _ = try a.fetch(pair.a, "nothing");
            while (try pair.a.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try record.appendSlice(allocator, frame.bytes());
            }
            try std.testing.expect(record.items.len != 0);
        }

        // The first record opens, because a record cannot be opened twice,
        // and its call is held as plaintext. The Host keeps that one record.
        try b.setMemoryLimits(refusingFrom(limit.allocated()));
        try b.feedBytes(pair.b, records[0].items);
        try expectEqual(@as(usize, 0), pair.b.served.queuedOutboundBytes());
        const held = limit.allocated();

        // Everything behind it is refused with nothing kept, however often
        // it is fed, so a held session holds no more than that record.
        for (0..3) |_| {
            try expectError(error.OutOfMemory, b.feedBytes(pair.b, records[1].items));
            try expectEqual(held, limit.allocated());
            try std.testing.expect(!channel.staged.isActive());
        }
        try std.testing.expect(pair.b.sessionOpen());

        // An action drain that resumes held input while the Host still
        // refuses keeps the session and its record, and the drain ends.
        var drains: usize = 0;
        while (try b.nextAction()) |action| : (drains += 1) {
            try std.testing.expect(drains < 8);
            if (action == .flush) pair.b.resumeAtDrain();
        }
        try std.testing.expect(drains != 0);
        try std.testing.expect(pair.b.sessionOpen());
        try std.testing.expect(channel.pendingPlaintext() != null);
        try expectEqual(@as(usize, 0), pair.b.served.queuedOutboundBytes());
        try std.testing.expect(!b.hasRunnableWork());

        // Room is work to run, and the first drain after it reads the held
        // call. The second follows it, in order.
        try b.setMemoryLimits(roomy);
        try std.testing.expect(b.hasRunnableWork());
        while (try b.nextAction()) |action| {
            if (action == .flush) pair.b.resumeAtDrain();
        }
        try std.testing.expect(channel.pendingPlaintext() == null);
        const first_answer = pair.b.served.queuedOutboundBytes();
        try std.testing.expect(first_answer != 0);
        try b.feedBytes(pair.b, records[1].items);
        while (try b.nextAction()) |_| {}
        try std.testing.expect(pair.b.served.queuedOutboundBytes() > first_answer);
    }
    try expectEqual(0, limit.allocated());
}

test "a sealed session at its hard limit holds both records until it can serve them or ends" {
    for ([_]bool{ true, false }) |relieved| try heldRecords(relieved);
}

fn heldRecords(relieved: bool) !void {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xb5);
    const seed_b: [32]u8 = @splat(0xb6);
    var limit = try pressure.Allocator.init(allocator, roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xb7, Host.Options.init(.unchecked, frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xb8), Host.Options.init(.unchecked, frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

        // Two calls in one read, each its own sealed record.
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        for (0..2) |_| {
            _ = try a.fetch(pair.a, "nothing");
            while (try pair.a.takeOutbound()) |taken| {
                var frame = taken;
                defer frame.deinit();
                try read.appendSlice(allocator, frame.bytes());
            }
        }

        // The Host has no room at all for started work. What a record is
        // shows only once it is open, so the first is opened and the second
        // kept in the room above the hard limit. The call waits.
        const held = limit.allocated();
        try limit.setLimits(.{ .soft = held - 1, .hard = held, .limit = held + band });
        try b.feedBytes(pair.b, read.items);
        try std.testing.expect(pair.b.sessionOpen());
        try std.testing.expect(pair.b.sealed.?.pendingPlaintext() != null);
        try std.testing.expect(pair.b.sealed.?.staged.isActive());
        try expectEqual(@as(usize, 0), pair.b.served.queuedOutboundBytes());

        if (!relieved) {
            try b.setMemoryPatience(10);
            while (try b.nextAction()) |action| {
                if (action == .flush) pair.b.resumeAtDrain();
            }
            try expectEqual(10, b.progressMemory(0));
            try expectEqual(0, b.progressMemory(10));
            while (try b.nextAction()) |action| {
                if (action == .flush) pair.b.resumeAtDrain();
            }
            try expectEqual(1, b.memoryStanding().counts.sessions_ended);
            try expectEqual(0, pair.b.sealed.?.heldBytes());
            try expectEqual(-1, b.progressMemory(11));
            // Ending the receive side leaves the send keys for the abort.
            var abort = (try pair.b.takeOutbound()) orelse return error.MissingAbort;
            defer abort.deinit();
            // tolerant: the partner may refuse the abort. Its cause must survive.
            a.feedBytes(pair.a, abort.bytes()) catch {};
            const received = pair.a.served.last_abort orelse return error.MissingCause;
            try expectEqual(glowcap.ocapn.model.AbortKind.resource_exhausted, received.kind);
            return;
        }

        // With room, both calls are read and each is answered.
        try b.setMemoryLimits(roomy);
        var answered: usize = 0;
        while (try b.nextAction()) |action| {
            if (action == .flush) pair.b.resumeAtDrain();
        }
        while (try pair.b.takeOutbound()) |taken| {
            var frame = taken;
            frame.deinit();
            answered += 1;
        }
        // Each fetch is answered with two records.
        try expectEqual(@as(usize, 4), answered);
        try std.testing.expect(pair.b.sealed.?.pendingPlaintext() == null);
        const channel = pair.b.sealed.?;
        try std.testing.expect(!channel.staged.isActive());

        // Both records have been read. Their empty buffers can cover
        // the next shortage without ending a session.
        const spare = channel.heldBytes();
        try std.testing.expect(spare != 0);
        const before = limit.allocated();
        try b.setMemoryLimits(refusingFrom(before - spare + 1));
        pair.b.bufferRefused(.read_buffer);
        try expectEqual(-1, b.progressMemory(0));
        try std.testing.expect(!limit.refusesNew());
        try expectEqual(0, channel.heldBytes());
        try std.testing.expect(pair.b.sessionOpen());
    }
    try expectEqual(0, limit.allocated());
}

test "under memory pressure a sealed resume needs no parking allocation for bytes already staged" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xb9);
    const seed_b: [32]u8 = @splat(0xba);
    var limit = try pressure.Allocator.init(allocator, roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xbb, Host.Options.init(.unchecked, frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xbc), Host.Options.init(.unchecked, frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);
        _ = try a.fetch(pair.a, "nothing");
        var record = (try pair.a.takeOutbound()) orelse return error.MissingRecord;
        defer record.deinit();
        const bytes = record.bytes();
        const channel = pair.b.sealed.?;

        // Refuse the first byte, then give the channel enough room to
        // keep it. No complete record has arrived to clear the wait.
        _ = channel.trimInbound(b.allocator);
        const full = limit.allocated();
        try limit.setLimits(.{ .soft = 1, .hard = full, .limit = full });
        try expectError(error.OutOfMemory, b.feedBytes(pair.b, bytes[0..1]));
        try std.testing.expect(b.progressMemory(0) > 0);
        try b.setMemoryLimits(refusingFrom(limit.allocated()));
        try b.feedBytes(pair.b, bytes[0..1]);
        try expectEqual(-1, b.progressMemory(glowcap.driver.core.transport_close_ms));
        try std.testing.expect(limit.refusesNew());
        try std.testing.expectEqualSlices(u8, bytes[0..1], channel.staged.bytes());
        const held = limit.allocated();
        // Fill even the reserve above the hard limit. A resume can still
        // determine that it needs more bytes from the caller.
        try limit.setLimits(.{ .soft = held - 1, .hard = held, .limit = held });
        try pair.b.resumeFeed();
        try expectEqual(held, limit.allocated());
        try std.testing.expectEqualSlices(u8, bytes[0..1], channel.staged.bytes());

        try b.setMemoryLimits(roomy);
        try b.feedBytes(pair.b, bytes[1..]);
        try std.testing.expect(!channel.hasStagedInbound());
        try std.testing.expect(pair.b.served.queuedOutboundBytes() != 0);
    }
    try expectEqual(0, limit.allocated());
}
